import { useEffect, useId, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api';
import { WorkspaceApiError } from '../workspace/workspaceApi';
import {
  archiveDeviceApi,
  claimUsbCredentialApi,
  issueDeviceCredentialApi,
  pollProvisioningOperationApi,
  probeDeviceLifecycleCapabilitiesApi,
  resumeDeviceApi,
  suspendDeviceApi,
} from './deviceApi';
import type { CredentialBundleDto, CredentialOperationDto, DeviceLifecycleOperationDto } from './deviceContract';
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
  const detailGenerationRef = useRef(0);
  const [reloadNonce, setReloadNonce] = useState(0);
  const [lifecycleReason, setLifecycleReason] = useState('');
  const [lifecycleBusy, setLifecycleBusy] = useState(false);
  const [lifecycleCapabilities, setLifecycleCapabilities] = useState<{
    suspend: boolean;
    resume: boolean;
    archive: boolean;
  }>({ suspend: false, resume: false, archive: false });
  const [lifecycleOperation, setLifecycleOperation] = useState<DeviceLifecycleOperationDto | null>(null);
  const [resumeChildOp, setResumeChildOp] = useState<CredentialOperationDto | null>(null);
  const [resumeClaimedBundle, setResumeClaimedBundle] = useState<CredentialBundleDto | null>(null);
  const [lifecycleNotice, setLifecycleNotice] = useState<{ kind: 'info' | 'error'; message: string } | null>(null);
  const [confirmArchiveOpen, setConfirmArchiveOpen] = useState(false);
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

  /** Xóa trạng thái vòng đời khi phạm vi thiết bị hoặc quyền thay đổi để giữ biên nhận qua lần tải lại cùng thiết bị. */
  useEffect(() => {
    setLifecycleBusy(false);
    setLifecycleReason('');
    setLifecycleOperation(null);
    setResumeChildOp(null);
    setResumeClaimedBundle(null);
    setLifecycleNotice(null);
    setConfirmArchiveOpen(false);
    setLifecycleCapabilities({ suspend: false, resume: false, archive: false });
    /** Vô hiệu hóa tác vụ đang chờ khi đổi phạm vi hoặc khi panel bị gỡ. */
    return () => {
      generationRef.current += 1;
    };
  }, [ctx, deviceId, workspaceRole]);

  /** Tải ảnh chụp thiết bị qua GET và bỏ phản hồi của lần tải cũ khi có yêu cầu mới. */
  useEffect(() => {
    const activeGeneration = ++detailGenerationRef.current;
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
  }, [ctx, workspaceId, deviceId, workspaceRole, reloadNonce, externalRefreshNonce, onAuthError]);

  /**
   * Diễn giải lỗi vòng đời `FEAT-TN-039` (`412`, `428`, `409 DEVICE_BUSY`, `ENDPOINT_NOT_READY`) sang thông báo tiếng Việt an toàn.
   * Input
   * Param: error — ngoại lệ từ API suspend/resume/archive/credential.
   * Output: chuỗi thông báo phù hợp.
   */
  function formatLifecycleError(error: unknown): string {
    if (!(error instanceof WorkspaceApiError)) {
      return error instanceof Error ? error.message : 'Lỗi không xác định khi thao tác vòng đời thiết bị.';
    }
    switch (error.code) {
      case 'PRECONDITION_REQUIRED':
        return '428 PRECONDITION_REQUIRED: Thiếu header If-Match revision. Hãy làm mới chi tiết thiết bị trước khi gửi.';
      case 'VERSION_CONFLICT':
        return '412 VERSION_CONFLICT: Thiết bị vừa thay đổi revision trên server. Đã làm mới dữ liệu; vui lòng kiểm tra trước khi thao tác.';
      case 'DEVICE_BUSY':
        return '409 DEVICE_BUSY: Thiết bị còn lệnh đang xử lý, UNKNOWN chưa đối soát hoặc OTA đang chạy nên chưa thể Archive.';
      case 'INVALID_TRANSITION':
      case 'DEVICE_STATE_CONFLICT':
        return `409 ${error.code}: Trạng thái vòng đời hoặc credential hiện tại không hợp lệ cho thao tác này.`;
      case 'VALIDATION_ERROR':
        return '422 VALIDATION_ERROR: Lý do thao tác cần dài 1–500 ký tự hợp lệ.';
      case 'ENDPOINT_NOT_READY':
        return 'ENDPOINT_NOT_READY: Route vòng đời 039 đang đóng cổng chờ xác nhận broker proof trên backend.';
      default:
        return `${error.code} (HTTP ${error.status || 0})`;
    }
  }

  /**
   * Chủ động kiểm tra cổng FEAT-TN-039 trên backend khi Admin yêu cầu (GET -> 405 Allow: POST).
   * Side effects: cập nhật `lifecycleCapabilities` nếu server đã mở route.
   */
  async function handleProbeLifecycleCapabilities(): Promise<void> {
    if (!detail || workspaceRole !== 'ADMIN' || lifecycleBusy) return;
    const expectedGen = generationRef.current;
    setLifecycleBusy(true);
    try {
      const caps = await probeDeviceLifecycleCapabilitiesApi(ctx, detail.id);
      if (generationRef.current !== expectedGen) return;
      setLifecycleCapabilities(caps);
      if (!caps.suspend && !caps.resume && !caps.archive) {
        setLifecycleNotice({
          kind: 'info',
          message: 'Cổng vòng đời FEAT-TN-039 vẫn đang đóng trên backend (chưa có Allow: POST).',
        });
      }
    } catch (error) {
      if (generationRef.current !== expectedGen) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }
      setLifecycleNotice({ kind: 'error', message: formatLifecycleError(error) });
    } finally {
      if (generationRef.current === expectedGen) {
        setLifecycleBusy(false);
      }
    }
  }

  /**
   * Thực thi Suspend / Resume / Archive thiết bị (chỉ Admin workspace) với header `If-Match` và lý do 1–500 ký tự.
   * Input
   * Param: action — `'suspend'`, `'resume'` hoặc `'archive'`.
   */
  async function handleLifecycleMutation(action: 'suspend' | 'resume' | 'archive'): Promise<void> {
    if (!detail || workspaceRole !== 'ADMIN' || lifecycleBusy) return;
    const expectedGen = generationRef.current;
    setLifecycleBusy(true);
    setLifecycleNotice(null);
    setConfirmArchiveOpen(false);
    try {
      if (action === 'archive') {
        const archived = await archiveDeviceApi(ctx, detail.id, detail.revision, lifecycleReason);
        if (generationRef.current !== expectedGen) return;
        setLifecycleOperation(null);
        setLifecycleNotice({
          kind: 'info',
          message: `Đã lưu trữ mềm thiết bị "${archived.name}" (lifecycle=${archived.lifecycle}, rev=${archived.revision}). Lịch sử telemetry & audit vẫn giữ nguyên.`,
        });
        setReloadNonce((prev) => prev + 1);
        return;
      }

      const op = action === 'suspend'
        ? await suspendDeviceApi(ctx, detail.id, detail.revision, lifecycleReason)
        : await resumeDeviceApi(ctx, detail.id, detail.revision, lifecycleReason);
      if (generationRef.current !== expectedGen) return;
      setLifecycleOperation(op);
      setLifecycleNotice({
        kind: 'info',
        message: action === 'suspend'
          ? `Đã tạm ngừng ở tầng ứng dụng (operation ${op.operationId}): lifecycle=${op.lifecycle}, brokerStatus=${op.brokerStatus}.`
          : `Đã khởi tạo tiến trình khôi phục C2 (operation ${op.operationId}): trạng thái=${op.status}, deadline=${op.deadline ?? '10 phút'}.`,
      });
      setReloadNonce((prev) => prev + 1);
    } catch (error) {
      if (generationRef.current !== expectedGen) return;
      if (error instanceof WorkspaceApiError && [401, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)) {
        onAuthError(error.code);
        return;
      }
      if (error instanceof WorkspaceApiError && error.status === 412 && error.code === 'VERSION_CONFLICT') {
        setReloadNonce((prev) => prev + 1);
      }
      setLifecycleNotice({ kind: 'error', message: formatLifecycleError(error) });
    } finally {
      if (generationRef.current === expectedGen) {
        setLifecycleBusy(false);
      }
    }
  }

  /** Thăm dò tiến trình `DEVICE_LIFECYCLE` hoặc child `CREDENTIAL` qua `GET /api/v1/provisioning-operations/{id}`. */
  async function handlePollLifecycleOperation(operationId: string): Promise<void> {
    if (lifecycleBusy) return;
    const expectedGen = generationRef.current;
    setLifecycleBusy(true);
    try {
      const poll = await pollProvisioningOperationApi(ctx, operationId);
      if (generationRef.current !== expectedGen) return;
      if (poll.operation.kind === 'DEVICE_LIFECYCLE') {
        setLifecycleOperation(poll.operation);
      } else if (poll.operation.kind === 'CREDENTIAL') {
        setResumeChildOp(poll.operation);
      }
      setReloadNonce((prev) => prev + 1);
    } catch (error) {
      if (generationRef.current !== expectedGen) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }
      setLifecycleNotice({ kind: 'error', message: formatLifecycleError(error) });
    } finally {
      if (generationRef.current === expectedGen) {
        setLifecycleBusy(false);
      }
    }
  }

  /** Cấp credential C2 mới thuộc parent `RESUME` đang chờ (`POST /devices/{id}/credentials`). */
  async function handleIssueResumeCredential(): Promise<void> {
    if (!detail || workspaceRole !== 'ADMIN' || lifecycleBusy) return;
    const expectedGen = generationRef.current;
    const key = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? `resume-c2-${crypto.randomUUID()}`
      : `resume-c2-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 12)}`;
    setLifecycleBusy(true);
    setLifecycleNotice(null);
    try {
      const created = await issueDeviceCredentialApi(ctx, detail.id, key);
      if (generationRef.current !== expectedGen) return;
      if (created.kind === 'BUNDLE') {
        setResumeClaimedBundle(created.credential);
      } else if (created.operation.kind === 'CREDENTIAL') {
        setResumeChildOp(created.operation);
      }
      setReloadNonce((prev) => prev + 1);
    } catch (error) {
      if (generationRef.current !== expectedGen) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }
      setLifecycleNotice({ kind: 'error', message: formatLifecycleError(error) });
    } finally {
      if (generationRef.current === expectedGen) {
        setLifecycleBusy(false);
      }
    }
  }

  /** Tiêu thụ một lần gói credential C2 từ escrow (`POST /provisioning-operations/{id}/claim-credential`). */
  async function handleClaimResumeCredential(operationId: string): Promise<void> {
    if (lifecycleBusy) return;
    const expectedGen = generationRef.current;
    const key = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? `claim-c2-${crypto.randomUUID()}`
      : `claim-c2-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 12)}`;
    setLifecycleBusy(true);
    try {
      const res = await claimUsbCredentialApi(ctx, operationId, key);
      if (generationRef.current !== expectedGen) return;
      if (res.kind === 'BUNDLE') {
        setResumeClaimedBundle(res.credential);
      } else if (res.operation.kind === 'CREDENTIAL') {
        setResumeChildOp(res.operation);
      }
    } catch (error) {
      if (generationRef.current !== expectedGen) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }
      setLifecycleNotice({ kind: 'error', message: formatLifecycleError(error) });
    } finally {
      if (generationRef.current === expectedGen) {
        setLifecycleBusy(false);
      }
    }
  }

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

          {detail.credentialStatus === 'REVOCATION_PENDING' ? (
            <div className="dd-notice dd-notice-warn" role="status">
              <strong>Ứng dụng đã chặn · Đang chờ xác nhận thu hồi trên Broker MQTT:</strong> Thiết bị đã bị chặn nhận telemetry/lệnh/rule ở tầng ứng dụng, nhưng credential cũ chưa xác nhận ngắt hoàn toàn trên broker (chưa phải <code>REVOKED</code>).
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

          {workspaceRole === 'ADMIN' ? (
            <section className="dd-subcard" aria-label="Quản lý vòng đời thiết bị (FEAT-TN-039)">
              <div className="dd-subhead">
                <h3>Vòng đời thiết bị (Suspend · Resume C2 · Archive)</h3>
                <span className={`dd-badge ${
                  lifecycleCapabilities.suspend || lifecycleCapabilities.resume || lifecycleCapabilities.archive
                    ? 'dd-badge-ok'
                    : 'dd-badge-warn'
                }`}>
                  {lifecycleCapabilities.suspend || lifecycleCapabilities.resume || lifecycleCapabilities.archive
                    ? 'LIFECYCLE READY'
                    : 'BLOCKED_DEPENDENCY (Broker Proof)'}
                </span>
              </div>

              {!lifecycleCapabilities.suspend && !lifecycleCapabilities.resume && !lifecycleCapabilities.archive ? (
                <div className="dd-notice dd-notice-warn" role="status">
                  <div>
                    <strong>Cổng vòng đời FEAT-TN-039 đang đóng:</strong> Các route{' '}
                    <code>POST /devices/{detail.id}/suspend|resume|archive</code> chưa được kích hoạt vì đang chờ bằng chứng xác nhận broker trên backend.
                  </div>
                  <div className="dd-actions">
                    <button
                      type="button"
                      className="dd-btn dd-btn-secondary"
                      disabled={lifecycleBusy}
                      onClick={() => void handleProbeLifecycleCapabilities()}
                    >
                      Kiểm tra cổng 039
                    </button>
                  </div>
                </div>
              ) : (
                <div className="dd-sections">
                  <div className="dd-lookup-field">
                    <label htmlFor={`${headingId}-lifecycle-reason`}>
                      Lý do thao tác ({Array.from(lifecycleReason.trim()).length}/500 ký tự · gửi kèm If-Match rev {detail.revision})
                    </label>
                    <input
                      id={`${headingId}-lifecycle-reason`}
                      className="dd-input"
                      type="text"
                      value={lifecycleReason}
                      disabled={lifecycleBusy || detail.lifecycle === 'ARCHIVED'}
                      placeholder="Ví dụ: Thiết bị cần thu hồi credential và kiểm tra hiện trường"
                      onChange={(e) => setLifecycleReason(e.target.value)}
                    />
                  </div>

                  <div className="dd-actions">
                    <button
                      type="button"
                      className="dd-btn dd-btn-secondary"
                      disabled={
                        !lifecycleCapabilities.suspend
                        || lifecycleBusy
                        || (detail.lifecycle !== 'ACTIVE' && detail.lifecycle !== 'REGISTERED' && !(detail.lifecycle === 'SUSPENDED' && detail.credentialStatus === 'REVOCATION_PENDING'))
                      }
                      onClick={() => void handleLifecycleMutation('suspend')}
                    >
                      Tạm ngừng (Suspend)
                    </button>
                    <button
                      type="button"
                      className="dd-btn dd-btn-secondary"
                      disabled={
                        !lifecycleCapabilities.resume
                        || lifecycleBusy
                        || detail.lifecycle !== 'SUSPENDED'
                        || detail.credentialStatus !== 'REVOKED'
                      }
                      onClick={() => void handleLifecycleMutation('resume')}
                    >
                      Khôi phục C2 (Resume)
                    </button>
                    <button
                      type="button"
                      className="dd-btn dd-btn-secondary"
                      disabled={
                        !lifecycleCapabilities.archive
                        || lifecycleBusy
                        || (detail.lifecycle !== 'REGISTERED' && detail.lifecycle !== 'SUSPENDED')
                        || detail.credentialStatus === 'REVOCATION_PENDING'
                        || detail.credentialStatus === 'PROVISIONING'
                      }
                      onClick={() => setConfirmArchiveOpen(true)}
                    >
                      Lưu trữ (Archive)
                    </button>
                  </div>

                  {confirmArchiveOpen ? (
                    <div className="dd-notice dd-notice-warn" role="alert">
                      <p>
                        Xác nhận <strong>Archive</strong> vĩnh viễn thiết bị <strong>{detail.name}</strong> (giữ lịch sử telemetry/audit, không thể khôi phục về ACTIVE)?
                      </p>
                      <div className="dd-actions">
                        <button
                          type="button"
                          className="dd-btn"
                          onClick={() => void handleLifecycleMutation('archive')}
                        >
                          Xác nhận Archive
                        </button>
                        <button
                          type="button"
                          className="dd-btn dd-btn-ghost"
                          onClick={() => setConfirmArchiveOpen(false)}
                        >
                          Hủy
                        </button>
                      </div>
                    </div>
                  ) : null}

                  {lifecycleOperation ? (
                    <div className="dd-notice" role="status">
                      <div>
                        <strong>Operation {lifecycleOperation.type}:</strong>{' '}
                        <span className="dd-mono">{lifecycleOperation.operationId}</span> · Trạng thái:{' '}
                        <strong>{lifecycleOperation.status}</strong> · Broker:{' '}
                        <strong>{lifecycleOperation.brokerStatus}</strong>
                        {lifecycleOperation.deadline ? ` · Hạn: ${formatUtcOrFallback(lifecycleOperation.deadline, lifecycleOperation.deadline, displayTimezone)}` : ''}
                      </div>
                      <div className="dd-actions">
                        <button
                          type="button"
                          className="dd-btn dd-btn-secondary"
                          disabled={lifecycleBusy}
                          onClick={() => void handlePollLifecycleOperation(lifecycleOperation.operationId)}
                        >
                          Kiểm tra tiến trình operation
                        </button>
                        {lifecycleOperation.type === 'RESUME' && lifecycleOperation.status === 'PENDING' ? (
                          <>
                            <button
                              type="button"
                              className="dd-btn"
                              disabled={lifecycleBusy}
                              onClick={() => void handleIssueResumeCredential()}
                            >
                              Cấp credential C2 mới
                            </button>
                            {lifecycleOperation.credentialOperationId ? (
                              <button
                                type="button"
                                className="dd-btn dd-btn-secondary"
                                disabled={lifecycleBusy}
                                onClick={() => void handlePollLifecycleOperation(lifecycleOperation.credentialOperationId!)}
                              >
                                Kiểm tra child credential
                              </button>
                            ) : null}
                          </>
                        ) : null}
                      </div>
                    </div>
                  ) : null}

                  {resumeChildOp ? (
                    <div className="dd-notice" role="status">
                      <div>
                        <strong>Credential C2 child:</strong>{' '}
                        <span className="dd-mono">{resumeChildOp.operationId}</span> ·{' '}
                        {resumeChildOp.status} / {resumeChildOp.deliveryStatus}
                      </div>
                      {resumeChildOp.status === 'READY' && resumeChildOp.deliveryStatus === 'AVAILABLE' && resumeChildOp.secretAvailable ? (
                        <button
                          type="button"
                          className="dd-btn"
                          disabled={lifecycleBusy}
                          onClick={() => void handleClaimResumeCredential(resumeChildOp.operationId)}
                        >
                          Nhận gói credential C2 một lần (Claim)
                        </button>
                      ) : null}
                    </div>
                  ) : null}

                  {resumeClaimedBundle ? (
                    <div className="dd-notice dd-notice-warn" role="status">
                      Đã nhận credential C2 một lần cho clientId <span className="dd-mono">{resumeClaimedBundle.clientId}</span> (hết hạn{' '}
                      {formatUtcOrFallback(resumeClaimedBundle.expiresAt, resumeClaimedBundle.expiresAt, displayTimezone)}). Thiết bị chỉ chuyển{' '}
                      <code>ACTIVE</code> sau khi thực hiện kết nối &amp; xác thực HELLO thành công.
                    </div>
                  ) : null}
                </div>
              )}

              {lifecycleNotice ? (
                <div
                  className={`dd-notice ${lifecycleNotice.kind === 'error' ? 'dd-notice-error' : ''}`}
                  role={lifecycleNotice.kind === 'error' ? 'alert' : 'status'}
                >
                  {lifecycleNotice.message}
                </div>
              ) : null}
            </section>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}
