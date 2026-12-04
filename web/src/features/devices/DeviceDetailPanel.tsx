import { useEffect, useId, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api';
import { WorkspaceApiError } from '../workspace/workspaceApi';
import { getDeviceDetailApi } from './deviceDetailApi';
import { formatUtcLabel } from '../preferences/timezoneFormatter';
import {
  applyDeviceDetailError,
  applyDeviceDetailSuccess,
  beginDeviceDetailLoad,
  createDeviceDetailClientState,
  DEVICE_010_BLOCKED_CAPABILITIES,
  evaluateDeviceControlEligibility,
  getDetailCommandSafeValueDisplay,
  getDetailStreamDefaultDisplay,
  getDetailStreamEnumDisplays,
  type DeviceControlBlockReason,
  type DeviceDetailClientState,
} from './deviceDetailContract';
import './deviceDetail.css';

export interface DeviceDetailPanelProps {
  workspaceId: string;
  deviceId: string;
  session: SessionMetadata;
  currentUserId: string;
  workspaceRole: 'ADMIN' | 'USER';
  displayTimezone?: string;
  isRealtimeSynced?: boolean;
  clockEligible?: boolean;
  externalRefreshNonce?: number;
  onAuthError: (code: string) => void;
  onBack?: () => void;
}

const BLOCK_REASON_LABELS: Record<DeviceControlBlockReason, string> = {
  NO_PERMISSION: 'Tài khoản hiện tại không có quyền điều khiển thiết bị này.',
  NOT_SYNCED: 'Chưa hoàn tất đồng bộ realtime sau khi mở chi tiết.',
  LIFECYCLE_NOT_ACTIVE: 'Thiết bị chưa ở trạng thái vòng đời ACTIVE.',
  CONNECTIVITY_UNKNOWN: 'Trạng thái kết nối là UNKNOWN (không được coi là ONLINE).',
  DEVICE_OFFLINE: 'Thiết bị đang ngoại tuyến (OFFLINE).',
  CREDENTIAL_NOT_ACTIVE: 'Credential thiết bị chưa ở trạng thái ACTIVE.',
  OTA_MAINTENANCE: 'Thiết bị đang bảo trì OTA — khóa mọi lệnh điều khiển.',
  CLOCK_NOT_ELIGIBLE: 'Đồng hồ thiết bị chưa đủ điều kiện tin cậy.',
  NO_CAPABILITIES: 'Template đã pin không khai báo lệnh điều khiển nào.',
};

/**
 * Định dạng mốc thời gian UTC theo `displayTimezone` hồ sơ mà vẫn giữ nguyên instant UTC gốc.
 * Input
 * Param: isoUtc — chuỗi RFC3339 kết thúc bằng `Z` hoặc null.
 * Param: fallback — văn bản hiển thị khi chưa có mốc thời gian.
 * Param: displayTimezone — múi giờ IANA hiển thị từ `/me`.
 * Output: chuỗi thời gian định dạng tiếng Việt kèm nhãn múi giờ hoặc `fallback`.
 */
function formatUtcOrFallback(isoUtc: string | null, fallback: string, displayTimezone = 'UTC'): string {
  return formatUtcLabel(isoUtc, displayTimezone, fallback);
}

/**
 * Màn hình chi tiết thiết bị theo quyền (FEAT-TN-010 / WB-06), triển khai độc lập để tích hợp tuần tự
 * vào `DevicesPage` sau khi PR #18 hoàn tất. Dùng `GET /api/v1/devices/{id}` thật với rào generation chống rò chéo workspace.
 * Input
 * Param: props — `workspaceId`, `deviceId`, `session`, quyền user hiện hành và trạng thái đồng bộ realtime.
 * Output: giao diện chi tiết thiết bị với metadata, template snapshot bất biến, guard điều khiển và khối phụ thuộc rõ ràng.
 */
export function DeviceDetailPanel({
  workspaceId,
  deviceId,
  session,
  currentUserId,
  workspaceRole,
  displayTimezone = 'UTC',
  isRealtimeSynced = false,
  clockEligible = false,
  externalRefreshNonce = 0,
  onAuthError,
  onBack,
}: DeviceDetailPanelProps) {
  const generationRef = useRef(0);
  const [reloadNonce, setReloadNonce] = useState(0);
  const [state, setState] = useState<DeviceDetailClientState>(
    /** Khởi tạo state rỗng trước lượt tải đầu tiên của đúng workspace/device. */
    () => createDeviceDetailClientState(workspaceId, deviceId, 0),
  );
  const headingId = useId();

  const ctx = useMemo(
    /** Gom ngữ cảnh workspace và session RAM ổn định theo giá trị thực. */
    () => ({ workspaceId, session }),
    [workspaceId, session],
  );

  /** Tải `GET /api/v1/devices/{id}` và xóa ngay dữ liệu cũ khi đổi workspace hoặc đổi deviceId. */
  useEffect(() => {
    generationRef.current += 1;
    const activeGeneration = generationRef.current;
    const controller = new AbortController();

    setState(beginDeviceDetailLoad(createDeviceDetailClientState(workspaceId, deviceId, activeGeneration)));

    /** Thực thi GET detail theo hợp đồng `device-detail.v1.json` và áp rào generation. */
    async function loadDeviceDetail(): Promise<void> {
      try {
        const detail = await getDeviceDetailApi(ctx, deviceId, controller.signal);
        if (controller.signal.aborted) return;
        setState((prev) => applyDeviceDetailSuccess(prev, activeGeneration, workspaceId, detail).state);
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
        ) {
          onAuthError(error.code);
          return;
        }
        setState((prev) => applyDeviceDetailError(prev, activeGeneration, workspaceId, error).state);
      }
    }

    void loadDeviceDetail();
    /** Hủy lời gọi đang bay ngay khi chuyển workspace, đổi deviceId hoặc unmount. */
    return () => {
      controller.abort();
    };
  }, [ctx, workspaceId, deviceId, reloadNonce, externalRefreshNonce, onAuthError]);

  const detail = state.detail;
  const controlEligibility = useMemo(() => {
    if (!detail) return null;
    const hasControlPermission = workspaceRole === 'ADMIN' || detail.ownerId === currentUserId;
    return evaluateDeviceControlEligibility(detail, {
      isSynced: isRealtimeSynced,
      hasControlPermission,
      clockEligible,
    });
  }, [detail, workspaceRole, currentUserId, isRealtimeSynced, clockEligible]);

  const telemetryBlocked = DEVICE_010_BLOCKED_CAPABILITIES.latestTelemetry;
  const commandBlocked = DEVICE_010_BLOCKED_CAPABILITIES.commandDispatch;

  return (
    <section className="dd-panel" aria-labelledby={headingId}>
      <header className="dd-head">
        <div>
          <span className="dd-eyebrow">WB-06 · FEAT-TN-010</span>
          <h2 id={headingId}>{detail ? detail.name : 'Chi tiết thiết bị'}</h2>
          <p className="dd-hint">
            ID: <span className="dd-mono">{deviceId}</span>
          </p>
        </div>
        <div className="dd-actions">
          {onBack ? (
            <button
              type="button"
              className="dd-btn dd-btn-ghost"
              onClick={
                /** Quay lại màn hình danh sách thiết bị trước đó. */
                onBack
              }
            >
              Quay lại
            </button>
          ) : null}
          <button
            type="button"
            className="dd-btn dd-btn-secondary"
            disabled={state.status === 'loading'}
            onClick={
              /** Làm mới snapshot `GET /api/v1/devices/{id}` trực tiếp từ máy chủ. */
              () => setReloadNonce((prev) => prev + 1)
            }
          >
            {state.status === 'loading' ? 'Đang tải…' : 'Làm mới chi tiết'}
          </button>
        </div>
      </header>

      {state.status === 'loading' ? (
        <div className="dd-skeleton" role="status" aria-busy="true">
          <span />
          <span />
          <p className="dd-hint">Đang xác minh quyền và tải chi tiết thiết bị…</p>
        </div>
      ) : null}

      {state.status === 'error' ? (
        <div className="dd-notice dd-notice-error" role="alert">
          <p>{state.errorMessage}</p>
        </div>
      ) : null}

      {state.status === 'ready' && detail ? (
        <div className="dd-sections">
          {detail.maintenance === 'OTA' ? (
            <div className="dd-notice dd-notice-warn" role="status">
              <strong>Bảo trì OTA đang hoạt động:</strong> Thiết bị đang ở chế độ OTA; thao tác điều khiển được khóa an toàn.
            </div>
          ) : null}

          <div className="dd-badge-row" aria-label="Trạng thái vận hành thiết bị">
            <span className={`dd-badge ${detail.lifecycle === 'ACTIVE' ? 'dd-badge-ok' : 'dd-badge-warn'}`}>
              Lifecycle: {detail.lifecycle}
            </span>
            <span className={`dd-badge ${detail.connectivity === 'ONLINE' ? 'dd-badge-ok' : 'dd-badge-neutral'}`}>
              Kết nối: {detail.connectivity}
            </span>
            <span className={`dd-badge ${detail.credentialStatus === 'ACTIVE' ? 'dd-badge-ok' : 'dd-badge-warn'}`}>
              Credential: {detail.credentialStatus}
            </span>
            <span className={`dd-badge ${detail.maintenance === 'OTA' ? 'dd-badge-error' : 'dd-badge-neutral'}`}>
              Bảo trì: {detail.maintenance}
            </span>
          </div>

          <section className="dd-subcard" aria-label="Thông tin định danh và firmware">
            <h3>Thông tin thiết bị</h3>
            <dl className="dd-meta-grid">
              <div>
                <dt>Serial</dt>
                <dd className="dd-mono">{detail.serial}</dd>
              </div>
              <div>
                <dt>Model</dt>
                <dd className="dd-mono">{detail.model}</dd>
              </div>
              <div>
                <dt>Phòng / vị trí</dt>
                <dd>{detail.room ?? 'Chưa gán'}</dd>
              </div>
              <div>
                <dt>Nhãn (tags)</dt>
                <dd>{detail.tags.length > 0 ? detail.tags.join(', ') : 'Không có'}</dd>
              </div>
              <div>
                <dt>Lần thấy cuối (lastSeen)</dt>
                <dd>{formatUtcOrFallback(detail.lastSeen, 'Chưa ghi nhận', displayTimezone)}</dd>
              </div>
              <div>
                <dt>Thời điểm đọc server (snapshotAt)</dt>
                <dd>{formatUtcOrFallback(detail.snapshotAt, 'Chưa có', displayTimezone)}</dd>
              </div>
              <div>
                <dt>Firmware version</dt>
                <dd className="dd-mono">{detail.firmwareVersion ?? 'Chưa báo cáo'}</dd>
              </div>
              <div>
                <dt>Firmware digest</dt>
                <dd className="dd-mono">{detail.firmwareDigest ?? 'Chưa báo cáo'}</dd>
              </div>
              <div>
                <dt>Hardware revision</dt>
                <dd className="dd-mono">{detail.hardwareRevision ?? 'Chưa báo cáo'}</dd>
              </div>
              <div>
                <dt>Revision cấu hình / Owner ID</dt>
                <dd className="dd-mono">rev {detail.revision} · {detail.ownerId}</dd>
              </div>
            </dl>
          </section>

          <section className="dd-subcard" aria-label="Schema template đã pin">
            <div className="dd-subhead">
              <h3>Template snapshot đã pin (v{detail.templateSnapshot.schemaVersion})</h3>
              <span className="dd-mono dd-hint">{detail.templateSnapshot.id}</span>
            </div>
            <div className="dd-table-wrap">
              <table className="dd-table">
                <thead>
                  <tr>
                    <th>Stream</th>
                    <th>Kiểu</th>
                    <th>Kênh / Chiều</th>
                    <th>Đơn vị / Miền</th>
                    <th>Mặc định</th>
                  </tr>
                </thead>
                <tbody>
                  {detail.templateSnapshot.streams.map((stream) => {
                    const defaultDisplay = getDetailStreamDefaultDisplay(stream);
                    const enumDisplays = getDetailStreamEnumDisplays(stream);
                    let domainSummary = '—';
                    if (stream.type === 'NUMBER' && (stream.min !== undefined || stream.max !== undefined)) {
                      domainSummary = `${stream.min ?? '-∞'} .. ${stream.max ?? '+∞'}${stream.unit ? ` ${stream.unit}` : ''}`;
                    } else if (stream.unit) {
                      domainSummary = stream.unit;
                    } else if (enumDisplays.length > 0) {
                      domainSummary = `[${enumDisplays.join(', ')}]`;
                    }
                    return (
                      <tr key={stream.key}>
                        <td className="dd-mono">{stream.key}</td>
                        <td>{stream.type}</td>
                        <td>{stream.channelKind} · {stream.direction}</td>
                        <td className="dd-mono">{domainSummary}</td>
                        <td className="dd-mono">{defaultDisplay ?? '—'}</td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </section>

          <section className="dd-subcard" aria-label="Telemetry mới nhất">
            <div className="dd-subhead">
              <h3>Telemetry mới nhất</h3>
              <span className="dd-badge dd-badge-warn">{telemetryBlocked.status}</span>
            </div>
            <div className="dd-notice dd-notice-warn" role="status">
              <strong>{telemetryBlocked.endpoint}:</strong> {telemetryBlocked.reason}
            </div>
          </section>

          <section className="dd-subcard" aria-label="Điều khiển và trạng thái khả dụng">
            <div className="dd-subhead">
              <h3>Khả năng điều khiển (Capabilities)</h3>
              <span className="dd-badge dd-badge-warn">{commandBlocked.status}</span>
            </div>
            <div className="dd-notice dd-notice-warn" role="status">
              <strong>{commandBlocked.endpoint}:</strong> {commandBlocked.reason}
            </div>
            {controlEligibility && !controlEligibility.eligible ? (
              <ul className="dd-reasons" aria-label="Lý do khóa nút điều khiển">
                {controlEligibility.reasons.map(
                  /** Giải thích từng điều kiện an toàn đang chặn thao tác điều khiển. */
                  (reason) => <li key={reason}>{BLOCK_REASON_LABELS[reason]}</li>,
                )}
              </ul>
            ) : null}
            {detail.capabilities.length === 0 ? (
              <p className="dd-hint">Thiết bị không có capability điều khiển nào.</p>
            ) : (
              <ul className="dd-cap-list">
                {detail.capabilities.map((cap) => (
                  <li key={`${cap.type}-${cap.stream}`} className="dd-cap-item">
                    <div>
                      <strong className="dd-mono">{cap.stream}</strong>
                      <span className="dd-hint">
                        {cap.type} · safeValue: <span className="dd-mono">{getDetailCommandSafeValueDisplay(cap)}</span>
                      </span>
                    </div>
                    <button type="button" className="dd-btn dd-btn-secondary" disabled>
                      Gửi lệnh (bị khóa)
                    </button>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </div>
      ) : null}
    </section>
  );
}
