import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import type { SessionMetadata } from '../auth/api';
import {
  createCoalescedPostAckSync,
  createWorkspaceRealtimeController,
  type WorkspaceRealtimeController,
  type WorkspaceRealtimeStatus,
} from '../workspace/realtimeClient';
import { isContractUuid } from '../workspace/workspaceApi';
import { DeviceDetailPanel } from './DeviceDetailPanel';
import './deviceDetail.css';

export interface DeviceDetailWorkbenchProps {
  workspaceId: string;
  workspaceName: string;
  workspaceRole: 'ADMIN' | 'USER';
  session: SessionMetadata;
  currentUserId: string;
  displayTimezone?: string;
  onAuthError: (code: string) => void;
}

/**
 * Đọc tham số `deviceId` từ URL hiện tại nếu đúng định dạng UUID để hỗ trợ mở thẳng màn WB-06.
 * Output: chuỗi UUID hợp lệ hoặc chuỗi rỗng nếu không có / sai định dạng.
 */
function readInitialDeviceIdFromLocation(): string {
  if (typeof window === 'undefined') return '';
  const candidate = new URLSearchParams(window.location.search).get('deviceId')?.trim() ?? '';
  return isContractUuid(candidate) ? candidate.toLowerCase() : '';
}

/**
 * Khung tra cứu và mở chi tiết thiết bị độc lập (FEAT-TN-010 / WB-06) cho cả `ADMIN` và `USER`,
 * sử dụng `GET /api/v1/devices/{id}` trực tiếp theo UUID trong lúc API danh sách WB-05 chưa có trên backend.
 * Input
 * Param: props — ngữ cảnh workspace hiện hành, phiên xác thực, userId và callback khóa auth khi 401/409.
 * Output: biểu mẫu chọn UUID thiết bị và `DeviceDetailPanel` đã gắn fence đúng workspace.
 */
export function DeviceDetailWorkbench({
  workspaceId,
  workspaceName,
  workspaceRole,
  session,
  currentUserId,
  displayTimezone = 'UTC',
  onAuthError,
}: DeviceDetailWorkbenchProps) {
  const [deviceIdInput, setDeviceIdInput] = useState<string>(readInitialDeviceIdFromLocation);
  const [activeDeviceId, setActiveDeviceId] = useState<string>(readInitialDeviceIdFromLocation);
  const [inputError, setInputError] = useState<string>('');
  const [wsStatus, setWsStatus] = useState<WorkspaceRealtimeStatus>('disconnected');
  const [realtimeSynced, setRealtimeSynced] = useState<boolean>(false);
  const [refreshNonce, setRefreshNonce] = useState<number>(0);
  const [realtimeNotice, setRealtimeNotice] = useState<string>('');

  const headingId = useId();
  const inputId = useId();
  const hintId = useId();
  const scopeGenRef = useRef<number>(0);
  const controllerRef = useRef<WorkspaceRealtimeController | null>(null);

  const activeContextId = session.contextId;
  const activeCsrfToken = session.csrfToken;

  /** Xóa thiết bị đang xem và lỗi cũ ngay khi đổi workspace hoặc đổi phiên xác thực để chống rò dữ liệu chéo scope. */
  useEffect(() => {
    scopeGenRef.current += 1;
    setActiveDeviceId('');
    setInputError('');
    setWsStatus('disconnected');
    setRealtimeSynced(false);
    setRealtimeNotice('');
  }, [workspaceId, activeContextId, activeCsrfToken]);

  /** Thiết lập kênh WS `DEVICE` subscribe/ACK khi mở chi tiết thiết bị theo WB-06. */
  useEffect(() => {
    if (!activeDeviceId) {
      setWsStatus('disconnected');
      setRealtimeSynced(false);
      controllerRef.current = null;
      return;
    }
    const expectedGen = scopeGenRef.current;
    setRealtimeSynced(false);
    setRealtimeNotice('');

    const syncRunner = createCoalescedPostAckSync(
      async () => {
        if (scopeGenRef.current === expectedGen) {
          setRefreshNonce((prev) => prev + 1);
        }
      },
      (phase) => {
        if (scopeGenRef.current === expectedGen) {
          setRealtimeSynced(phase === 'ready');
        }
      },
    );

    const controller = createWorkspaceRealtimeController({
      workspaceId,
      session,
      resources: [{ resourceType: 'DEVICE', resourceId: activeDeviceId }],
      onStatusChange: (status) => {
        if (scopeGenRef.current !== expectedGen) return;
        setWsStatus(status);
        if (status !== 'authenticated') {
          setRealtimeSynced(false);
        }
      },
      onSubscribed: () => {
        if (scopeGenRef.current !== expectedGen) return;
        setRealtimeNotice('');
        syncRunner.requestSync();
      },
      onSubscriptionError: (frame) => {
        if (scopeGenRef.current !== expectedGen) return;
        setRealtimeSynced(false);
        setRealtimeNotice(`Đăng ký WS cho thiết bị bị từ chối (${frame.code}).`);
      },
      onPolicyClose: ({ reason }) => {
        if (scopeGenRef.current !== expectedGen) return;
        syncRunner.dispose();
        setRealtimeSynced(false);
        setRefreshNonce((prev) => prev + 1);
        setRealtimeNotice(`Kết nối WS đóng theo chính sách 1008 (${reason}).`);
      },
      onEvent: (event) => {
        if (scopeGenRef.current !== expectedGen) return;
        syncRunner.notifyInvalidation();
        if (
          (event.kind === 'presence' || event.kind === 'device_updated')
          && event.event.resourceId === activeDeviceId
        ) {
          setRefreshNonce((prev) => prev + 1);
        }
      },
    });
    controllerRef.current = controller;

    return () => {
      syncRunner.dispose();
      controller.close();
      if (controllerRef.current === controller) {
        controllerRef.current = null;
      }
    };
  }, [workspaceId, session, activeDeviceId]);

  /**
   * Kiểm tra UUID thiết bị hợp lệ phía client trước khi gắn `DeviceDetailPanel` gọi `GET /api/v1/devices/{id}`.
   * Input
   * Param: event — sự kiện submit từ form tra cứu UUID.
   * Side effects: cập nhật `activeDeviceId` để kích hoạt tải chi tiết, hoặc hiển thị lỗi nhập nếu sai UUID.
   */
  function handleOpenDetail(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    const normalized = deviceIdInput.trim().toLowerCase();
    if (!isContractUuid(normalized)) {
      setInputError('Cần nhập đúng UUID 36 ký tự của thiết bị trong workspace hiện hành.');
      setActiveDeviceId('');
      return;
    }
    setInputError('');
    setActiveDeviceId(normalized);
  }

  return (
    <div className="dd-workbench">
      <section className="dd-panel" aria-labelledby={headingId}>
        <div className="dd-head">
          <div>
            <span className="dd-eyebrow">THIẾT BỊ · FEAT-TN-010 (WB-06)</span>
            <h2 id={headingId}>Mở chi tiết thiết bị theo UUID</h2>
            <p className="dd-subtitle">
              Workspace: <strong>{workspaceName}</strong> · Vai trò: <strong>{workspaceRole}</strong>.
              Backend chưa có danh sách <code>GET /api/v1/devices</code> (WB-05), nên WB-06 truy vấn trực tiếp
              <code>GET /api/v1/devices/&#123;id&#125;</code> theo UUID. WS: <strong>{realtimeSynced ? 'ready' : wsStatus}</strong>.
            </p>
            {realtimeNotice ? (
              <p className="dd-field-error" role="status">{realtimeNotice}</p>
            ) : null}
          </div>
          {activeDeviceId && wsStatus === 'disconnected' ? (
            <button
              type="button"
              className="dd-btn"
              onClick={() => controllerRef.current?.reconnectNow()}
            >
              Kết nối lại WS
            </button>
          ) : null}
        </div>

        <form className="dd-lookup-form" onSubmit={handleOpenDetail} noValidate>
          <div className="dd-lookup-field">
            <label htmlFor={inputId}>UUID thiết bị</label>
            <div className="dd-lookup-row">
              <input
                id={inputId}
                className="dd-input dd-mono"
                type="text"
                value={deviceIdInput}
                placeholder="xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"
                aria-invalid={Boolean(inputError)}
                aria-describedby={inputError ? `${inputId}-err ${hintId}` : hintId}
                onChange={
                  /** Cập nhật UUID thiết bị người dùng nhập và xóa thông báo lỗi cũ. */
                  (event) => {
                    setDeviceIdInput(event.target.value);
                    if (inputError) setInputError('');
                  }
                }
              />
              <button type="submit" className="dd-btn">
                Mở chi tiết thiết bị
              </button>
              {activeDeviceId ? (
                <button
                  type="button"
                  className="dd-btn"
                  onClick={
                    /** Đóng khung chi tiết đang mở để xóa cache hiển thị của thiết bị trước đó. */
                    () => setActiveDeviceId('')
                  }
                >
                  Đóng chi tiết
                </button>
              ) : null}
            </div>
            <p id={hintId} className="dd-subtitle">
              Tài khoản USER chỉ xem được thiết bị mình sở hữu; thiết bị ngoại phạm vi hoặc của người khác sẽ trả 404 an toàn.
            </p>
            {inputError ? (
              <p id={`${inputId}-err`} className="dd-field-error" role="alert">{inputError}</p>
            ) : null}
          </div>
        </form>
      </section>

      {activeDeviceId ? (
        <DeviceDetailPanel
          workspaceId={workspaceId}
          deviceId={activeDeviceId}
          session={session}
          currentUserId={currentUserId}
          workspaceRole={workspaceRole}
          isRealtimeSynced={realtimeSynced}
          externalRefreshNonce={refreshNonce}
          displayTimezone={displayTimezone}
          onAuthError={onAuthError}
          onBack={
            /** Đóng bảng chi tiết thiết bị khi người dùng nhấn Quay lại. */
            () => setActiveDeviceId('')
          }
        />
      ) : null}
    </div>
  );
}
