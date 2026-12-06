import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import type { SessionMetadata } from '../auth/api';
import { formatUtcLabel } from '../preferences/timezoneFormatter';
import { WorkspaceApiError } from '../workspace/workspaceApi';
import {
  getWorkspacePushPreferenceApi,
  listPushDeliveriesApi,
  patchWorkspacePushPreferenceApi,
} from './pushApi';
import {
  formatSafeDiagnosticCode,
  PUSH_DELIVERY_STATUSES,
  PUSH_DIAGNOSTIC_DEFAULT_LIMIT,
  PUSH_DIAGNOSTIC_MAX_LIMIT,
  PUSH_SEVERITIES,
  WB15_BLOCKED_CAPABILITIES,
  type PushDeliveryDiagnosticDto,
  type PushDeliveryStatus,
  type PushMinSeverity,
  type WorkspacePushPreferenceDto,
} from './pushContract';
import './push.css';

export interface PushSettingsDiagnosticsPanelProps {
  workspaceId: string;
  workspaceName: string;
  workspaceRole: 'ADMIN' | 'USER';
  session: SessionMetadata;
  displayTimezone: string;
  offline?: boolean;
  onAuthError: (code: string) => void;
}

type PrefLoadState =
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; code: string; message: string }
  | { kind: 'ready'; preference: WorkspacePushPreferenceDto };

type DiagnosticsLoadState =
  | { kind: 'idle' }
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; code: string; message: string }
  | {
    kind: 'ready';
    items: PushDeliveryDiagnosticDto[];
    nextCursor: string | null;
    frozenStatus?: PushDeliveryStatus;
    frozenFrom: string;
    frozenTo: string;
    frozenLimit: number;
  };

// Khoảng mặc định 24 giờ cho trang đầu chẩn đoán delivery khi người dùng không nhập from/to thủ công (FEAT-TN-048 mục 8.5).
const DIAGNOSTIC_DEFAULT_WINDOW_MS = 24 * 60 * 60 * 1000;

/**
 * Tạo cặp mốc `[from, to)` UTC RFC3339 cho cửa sổ 24 giờ gần nhất, đóng băng tại trang đầu khi tải danh sách chẩn đoán.
 * Output: `{ from, to }` dạng chuỗi UTC RFC3339.
 */
function buildDefaultDiagnosticWindow(): { from: string; to: string } {
  const nowMs = Date.now();
  return {
    from: new Date(nowMs - DIAGNOSTIC_DEFAULT_WINDOW_MS).toISOString(),
    to: new Date(nowMs).toISOString(),
  };
}

/**
 * Chuyển lỗi API `GET/PATCH /me/workspace-notification-preferences` thành thông báo tiếng Việt an toàn.
 * Input
 * Param: error — ngoại lệ từ API preference.
 * Output: `{ code, message, blocked, lostResponse }` phục vụ xử lý 412/lost-response/blocked.
 */
function mapPreferenceApiError(error: unknown): {
  code: string;
  message: string;
  blocked: boolean;
  lostResponse: boolean;
} {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'ENDPOINT_UNAVAILABLE') {
      return {
        code: error.code,
        message: WB15_BLOCKED_CAPABILITIES.preference.reason,
        blocked: true,
        lostResponse: false,
      };
    }
    if (error.status === 412 || error.code === 'VERSION_CONFLICT') {
      return {
        code: 'VERSION_CONFLICT',
        message: 'Cài đặt push của workspace vừa thay đổi từ phiên/thiết bị khác (412). Hệ thống đã tải lại bản mới nhất nhưng vẫn giữ lựa chọn nháp của bạn.',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.status === 428 || error.code === 'PRECONDITION_REQUIRED') {
      return {
        code: 'PRECONDITION_REQUIRED',
        message: 'Thiếu header If-Match revision (428). Hãy tải lại cài đặt hiện hành trước khi lưu.',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.code === 'VALIDATION_ERROR') {
      return {
        code: error.code,
        message: 'Giá trị minSeverity hoặc pushEnabled không hợp lệ theo hợp đồng (chỉ nhận INFO, WARNING, CRITICAL).',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.code === 'AUDIT_UNAVAILABLE') {
      return {
        code: error.code,
        message: '503 AUDIT_UNAVAILABLE: Hệ thống kiểm toán tạm gián đoạn; giao dịch cập nhật push preference đã được rollback an toàn.',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.code === 'SERVICE_UNAVAILABLE' || error.status >= 500 || error.code === 'NETWORK_ERROR') {
      return {
        code: error.code,
        message: 'Mất phản hồi sau khi gửi PATCH. Đang đối chiếu lại với GET /me/workspace-notification-preferences (không tự gửi lại).',
        blocked: false,
        lostResponse: true,
      };
    }
    return {
      code: error.code,
      message: `Không thể xử lý cài đặt push workspace (${error.code}).`,
      blocked: false,
      lostResponse: false,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Không thể kết nối máy chủ để đồng bộ cài đặt push.',
    blocked: false,
    lostResponse: true,
  };
}

/**
 * Chuyển lỗi API `GET /api/v1/push-deliveries` thành thông báo tiếng Việt an toàn, tách bạch 403/CURSOR_INVALID/BLOCKED_DEPENDENCY.
 * Input
 * Param: error — ngoại lệ từ API chẩn đoán delivery.
 * Output: `{ code, message, blocked }`.
 */
function mapDiagnosticsApiError(error: unknown): { code: string; message: string; blocked: boolean } {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'ENDPOINT_UNAVAILABLE') {
      return {
        code: error.code,
        message: WB15_BLOCKED_CAPABILITIES.diagnostics.reason,
        blocked: true,
      };
    }
    if (error.status === 403 || error.code === 'FORBIDDEN') {
      return {
        code: 'FORBIDDEN',
        message: 'Chỉ Quản trị viên (ADMIN) đang hoạt động mới được xem chẩn đoán delivery push của workspace.',
        blocked: false,
      };
    }
    if (error.code === 'CURSOR_INVALID') {
      return {
        code: 'CURSOR_INVALID',
        message: 'Con trỏ phân trang không còn hợp lệ hoặc bộ lọc đã đổi. Hãy tải lại từ trang đầu.',
        blocked: false,
      };
    }
    if (error.code === 'QUERY_TOO_LARGE' || error.code === 'VALIDATION_ERROR') {
      return {
        code: error.code,
        message: 'Bộ lọc thời gian hoặc trạng thái không hợp lệ (cần UTC RFC3339, from < to, tối đa 30 ngày).',
        blocked: false,
      };
    }
    return {
      code: error.code,
      message: `Không thể tải danh sách chẩn đoán delivery (${error.code}).`,
      blocked: false,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Mất kết nối tới dịch vụ chẩn đoán delivery push.',
    blocked: false,
  };
}

/**
 * Màn hình Cài đặt & Chẩn đoán Push theo Workspace (WB-15 / FEAT-TN-048).
 * Quản lý `pushEnabled` + `minSeverity` riêng cho `(workspaceId, userId)` với `If-Match` CAS,
 * tách bạch hoàn toàn trạng thái preference server với quyền thông báo OS trên Android và Inbox/readAt/ACK,
 * đồng thời hiển thị bảng chẩn đoán `GET /api/v1/push-deliveries` đã redaction chỉ cho Quản trị viên.
 * Input
 * Param: props — `workspaceId`, `workspaceName`, `workspaceRole`, `session`, `displayTimezone` hồ sơ và handler auth.
 * Output: giao diện WB-15 an toàn, không chứa Web Push/push-test đoán ID máy và không lộ token/nội dung inbox.
 */
export function PushSettingsDiagnosticsPanel({
  workspaceId,
  workspaceName,
  workspaceRole,
  session,
  displayTimezone,
  offline = false,
  onAuthError,
}: PushSettingsDiagnosticsPanelProps) {
  const [prefState, setPrefState] = useState<PrefLoadState>({ kind: 'loading' });
  const [draftEnabled, setDraftEnabled] = useState(false);
  const [draftSeverity, setDraftSeverity] = useState<PushMinSeverity>('INFO');
  const [isSavingPref, setIsSavingPref] = useState(false);
  const [prefNotice, setPrefNotice] = useState<{ kind: 'success' | 'info' | 'blocked' | 'error'; message: string } | null>(null);
  const [prefReloadNonce, setPrefReloadNonce] = useState(0);

  // Bộ lọc và state chẩn đoán push dành riêng cho ADMIN.
  const [diagStatus, setDiagStatus] = useState<'' | PushDeliveryStatus>('');
  const [diagFrom, setDiagFrom] = useState('');
  const [diagTo, setDiagTo] = useState('');
  const [diagLimit, setDiagLimit] = useState(PUSH_DIAGNOSTIC_DEFAULT_LIMIT);
  const [appliedDiagFilters, setAppliedDiagFilters] = useState<{
    status?: PushDeliveryStatus;
    from?: string;
    to?: string;
    limit: number;
  }>({ limit: PUSH_DIAGNOSTIC_DEFAULT_LIMIT });
  const [diagState, setDiagState] = useState<DiagnosticsLoadState>({ kind: 'idle' });
  const [diagReloadNonce, setDiagReloadNonce] = useState(0);
  const [isLoadingMoreDiag, setIsLoadingMoreDiag] = useState(false);

  const headingId = useId();
  const enabledId = useId();
  const severityId = useId();

  const prefGenerationRef = useRef(0);
  const diagGenerationRef = useRef(0);
  const patchAbortRef = useRef<AbortController | null>(null);
  const lastScopeKeyRef = useRef('');
  const lastDiagScopeKeyRef = useRef('');
  const dirtyPrefRef = useRef(false);
  const onAuthErrorRef = useRef(onAuthError);
  onAuthErrorRef.current = onAuthError;

  const scopeKey = `${session.contextId}:${workspaceId}`;

  /**
   * Kiểm tra lỗi ranh giới phiên/CSRF 401/409 để đẩy về AuthCoordinator khóa phiên ngay lập tức.
   * Input
   * Param: error — ngoại lệ phát sinh từ API push/diagnostic.
   * Output: true nếu cần đăng xuất/đối soát lại phiên.
   */
  function isPushAuthBoundaryError(error: unknown): error is WorkspaceApiError {
    return error instanceof WorkspaceApiError
      && [401, 409].includes(error.status)
      && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(error.code);
  }

  /** Xóa state workspace cũ ngay lập tức khi chuyển A→B hoặc đổi contextId để chống trộn dữ liệu (UI-PUSHPREF-001, RC-PUSHPREF-015). */
  useEffect(() => {
    prefGenerationRef.current += 1;
    const activeGen = prefGenerationRef.current;
    patchAbortRef.current?.abort();
    patchAbortRef.current = null;

    if (lastScopeKeyRef.current !== scopeKey) {
      lastScopeKeyRef.current = scopeKey;
      dirtyPrefRef.current = false;
      setDraftEnabled(false);
      setDraftSeverity('INFO');
      setPrefNotice(null);
      setIsSavingPref(false);
    }

    const controller = new AbortController();
    setPrefState({ kind: 'loading' });

    /** Tải preference của chính chủ cho đúng `workspaceId` hiện hành. */
    async function loadPreference(): Promise<void> {
      try {
        const dto = await getWorkspacePushPreferenceApi({
          workspaceId,
          session,
          signal: controller.signal,
        });
        if (controller.signal.aborted || activeGen !== prefGenerationRef.current) return;
        setPrefState({ kind: 'ready', preference: dto });
        if (!dirtyPrefRef.current) {
          setDraftEnabled(dto.pushEnabled);
          setDraftSeverity(dto.minSeverity);
        }
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') return;
        if (activeGen !== prefGenerationRef.current) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 403, 409].includes(error.status)
          && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(error.code)
        ) {
          onAuthErrorRef.current(error.code);
          return;
        }
        const mapped = mapPreferenceApiError(error);
        setPrefState(
          mapped.blocked
            ? { kind: 'blocked', message: mapped.message }
            : { kind: 'error', code: mapped.code, message: mapped.message },
        );
      }
    }

    void loadPreference();
    return () => {
      controller.abort();
      patchAbortRef.current?.abort();
      patchAbortRef.current = null;
    };
  }, [scopeKey, prefReloadNonce, workspaceId, session]);

  /** Tải trang đầu `GET /api/v1/push-deliveries` chỉ khi role hiện tại là ADMIN, đóng băng toàn bộ bộ lọc cho các trang cursor tiếp theo. */
  useEffect(() => {
    diagGenerationRef.current += 1;
    const activeGen = diagGenerationRef.current;

    const diagScopeKey = `${scopeKey}:${workspaceRole}`;
    if (lastDiagScopeKeyRef.current !== diagScopeKey) {
      lastDiagScopeKeyRef.current = diagScopeKey;
      setDiagStatus('');
      setDiagFrom('');
      setDiagTo('');
      setDiagLimit(PUSH_DIAGNOSTIC_DEFAULT_LIMIT);
      setIsLoadingMoreDiag(false);
      if (
        appliedDiagFilters.status
        || appliedDiagFilters.from
        || appliedDiagFilters.to
        || appliedDiagFilters.limit !== PUSH_DIAGNOSTIC_DEFAULT_LIMIT
      ) {
        setAppliedDiagFilters({ limit: PUSH_DIAGNOSTIC_DEFAULT_LIMIT });
        return;
      }
    }

    if (workspaceRole !== 'ADMIN') {
      setDiagState({ kind: 'idle' });
      return;
    }

    const controller = new AbortController();
    setDiagState({ kind: 'loading' });
    const defaults = buildDefaultDiagnosticWindow();
    const frozenStatus = appliedDiagFilters.status;
    const frozenFrom = appliedDiagFilters.from || defaults.from;
    const frozenTo = appliedDiagFilters.to || defaults.to;
    const frozenLimit = appliedDiagFilters.limit;

    /** Tải danh sách delivery đã redaction cho Admin đúng phạm vi workspace hiện hành. */
    async function loadDiagnostics(): Promise<void> {
      try {
        const page = await listPushDeliveriesApi({
          workspaceId,
          session,
          filters: {
            ...(frozenStatus ? { status: frozenStatus } : {}),
            from: frozenFrom,
            to: frozenTo,
            limit: frozenLimit,
          },
          signal: controller.signal,
        });
        if (controller.signal.aborted || activeGen !== diagGenerationRef.current) return;
        setDiagState({
          kind: 'ready',
          items: page.items,
          nextCursor: page.nextCursor,
          frozenStatus,
          frozenFrom,
          frozenTo,
          frozenLimit,
        });
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') return;
        if (activeGen !== diagGenerationRef.current) return;
        if (isPushAuthBoundaryError(error)) {
          onAuthErrorRef.current(error.code);
          return;
        }
        const mapped = mapDiagnosticsApiError(error);
        setDiagState(
          mapped.blocked
            ? { kind: 'blocked', message: mapped.message }
            : { kind: 'error', code: mapped.code, message: mapped.message },
        );
      }
    }

    void loadDiagnostics();
    return () => {
      controller.abort();
    };
  }, [scopeKey, workspaceRole, diagReloadNonce, appliedDiagFilters, workspaceId, session]);

  /**
   * Lưu `pushEnabled` và `minSeverity` qua `PATCH /api/v1/me/workspace-notification-preferences` với `If-Match`.
   * Giữ nguyên lựa chọn nháp khi 412, đối chiếu GET khi mất response và không tự gửi lại ngoài ý muốn.
   * Input
   * Param: event — sự kiện submit từ biểu mẫu cài đặt push workspace.
   * Side effects: cập nhật `prefState` và hiển thị kết quả/xung đột rõ ràng.
   */
  async function handleSavePreference(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (prefState.kind !== 'ready' || isSavingPref || offline) return;

    const activeGen = prefGenerationRef.current;
    const targetWorkspaceId = workspaceId;
    const submittedEnabled = draftEnabled;
    const submittedSeverity = draftSeverity;
    const controller = new AbortController();
    patchAbortRef.current?.abort();
    patchAbortRef.current = controller;

    setIsSavingPref(true);
    setPrefNotice(null);

    try {
      const updated = await patchWorkspacePushPreferenceApi({
        workspaceId: targetWorkspaceId,
        session,
        ifMatchRevision: prefState.preference.revision,
        payload: {
          pushEnabled: submittedEnabled,
          minSeverity: submittedSeverity,
        },
        signal: controller.signal,
      });
      if (controller.signal.aborted || activeGen !== prefGenerationRef.current) return;
      dirtyPrefRef.current = false;
      setPrefState({ kind: 'ready', preference: updated });
      setDraftEnabled(updated.pushEnabled);
      setDraftSeverity(updated.minSeverity);
      setPrefNotice({
        kind: 'success',
        message: `Đã lưu cài đặt push cho workspace ${workspaceName} (revision ${updated.revision}). Các workspace khác không bị ảnh hưởng.`,
      });
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (activeGen !== prefGenerationRef.current) return;

      if (
        error instanceof WorkspaceApiError
        && [401, 403, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }

      const mapped = mapPreferenceApiError(error);
      if (mapped.blocked) {
        setPrefNotice({ kind: 'blocked', message: mapped.message });
        return;
      }
      if (mapped.code === 'VERSION_CONFLICT' || mapped.code === 'PRECONDITION_REQUIRED' || mapped.lostResponse) {
        // Giữ nguyên lựa chọn nháp của người dùng rồi GET lại bản server hiện tại để đối chiếu (không tự resend PATCH).
        try {
          const latest = await getWorkspacePushPreferenceApi({
            workspaceId: targetWorkspaceId,
            session,
          });
          if (activeGen !== prefGenerationRef.current) return;
          setPrefState({ kind: 'ready', preference: latest });
          if (mapped.lostResponse && latest.pushEnabled === submittedEnabled && latest.minSeverity === submittedSeverity) {
            dirtyPrefRef.current = false;
            setPrefNotice({
              kind: 'info',
              message: `Phản hồi PATCH trước bị gián đoạn; đối chiếu GET cho thấy máy chủ đang lưu pushEnabled=${String(latest.pushEnabled)}, minSeverity=${latest.minSeverity} (rev ${latest.revision}).`,
            });
          } else {
            setPrefNotice({ kind: 'error', message: mapped.message });
          }
        } catch {
          if (activeGen !== prefGenerationRef.current) return;
          setPrefNotice({ kind: 'error', message: mapped.message });
        }
        return;
      }

      setPrefNotice({ kind: 'error', message: mapped.message });
    } finally {
      if (patchAbortRef.current === controller) {
        patchAbortRef.current = null;
      }
      if (activeGen === prefGenerationRef.current) {
        setIsSavingPref(false);
      }
    }
  }

  /**
   * Tải trang chẩn đoán delivery tiếp theo dùng `frozenStatus`/`frozenFrom`/`frozenTo`/`frozenLimit` đã đóng băng ở trang đầu.
   * Side effects: nối thêm item đã kiểm tra redaction vào `diagState`.
   */
  async function handleLoadMoreDiagnostics(): Promise<void> {
    if (workspaceRole !== 'ADMIN' || diagState.kind !== 'ready' || !diagState.nextCursor || isLoadingMoreDiag) {
      return;
    }
    const activeGen = diagGenerationRef.current;
    const { nextCursor, frozenStatus, frozenFrom, frozenTo, frozenLimit } = diagState;
    setIsLoadingMoreDiag(true);
    try {
      const page = await listPushDeliveriesApi({
        workspaceId,
        session,
        filters: {
          ...(frozenStatus ? { status: frozenStatus } : {}),
          from: frozenFrom,
          to: frozenTo,
          cursor: nextCursor,
          limit: frozenLimit,
        },
      });
      if (activeGen !== diagGenerationRef.current) return;
      setDiagState((prev) => {
        if (prev.kind !== 'ready') return prev;
        const merged = new Map(prev.items.map(
          /** Khử trùng theo `deliveryId` để không lặp hàng giữa các trang keyset. */
          (row) => [row.deliveryId, row] as const,
        ));
        for (const item of page.items) merged.set(item.deliveryId, item);
        return { ...prev, items: [...merged.values()], nextCursor: page.nextCursor };
      });
    } catch (error) {
      if (activeGen !== diagGenerationRef.current) return;
      if (isPushAuthBoundaryError(error)) {
        onAuthError(error.code);
        return;
      }
      const mapped = mapDiagnosticsApiError(error);
      setDiagState({ kind: 'error', code: mapped.code, message: mapped.message });
    } finally {
      if (activeGen === diagGenerationRef.current) {
        setIsLoadingMoreDiag(false);
      }
    }
  }

  /**
   * Áp dụng bộ lọc mới cho bảng chẩn đoán Admin và đặt lại từ trang đầu.
   * Input
   * Param: event — sự kiện submit từ biểu mẫu lọc chẩn đoán delivery.
   */
  function handleApplyDiagnosticFilters(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    setAppliedDiagFilters({
      ...(diagStatus ? { status: diagStatus } : {}),
      ...(diagFrom.trim() ? { from: diagFrom.trim() } : {}),
      ...(diagTo.trim() ? { to: diagTo.trim() } : {}),
      limit: Math.max(1, Math.min(PUSH_DIAGNOSTIC_MAX_LIMIT, diagLimit || PUSH_DIAGNOSTIC_DEFAULT_LIMIT)),
    });
    setDiagReloadNonce((prev) => prev + 1);
  }

  /** Xóa các bộ lọc chẩn đoán và tải lại cửa sổ 24h mặc định. */
  function handleClearDiagnosticFilters(): void {
    setDiagStatus('');
    setDiagFrom('');
    setDiagTo('');
    setDiagLimit(PUSH_DIAGNOSTIC_DEFAULT_LIMIT);
    setAppliedDiagFilters({ limit: PUSH_DIAGNOSTIC_DEFAULT_LIMIT });
    setDiagReloadNonce((prev) => prev + 1);
  }

  const isDirty = prefState.kind === 'ready'
    && (draftEnabled !== prefState.preference.pushEnabled || draftSeverity !== prefState.preference.minSeverity);

  return (
    <div className="push-stack">
      <section className="push-panel" aria-labelledby={headingId}>
        <div className="push-head">
          <div>
            <span className="push-badge push-badge-info">THÔNG BÁO PUSH</span>
            <h2 id={headingId}>Cài đặt nhận push theo workspace: {workspaceName}</h2>
          </div>
          <button
            type="button"
            className="push-btn push-btn-ghost"
            disabled={prefState.kind === 'loading' || isSavingPref || offline}
            onClick={
              /** Tải lại preference của workspace hiện tại từ server. */
              () => setPrefReloadNonce((prev) => prev + 1)
            }
          >
            Làm mới cài đặt
          </button>
        </div>

        <div className="push-notice push-notice-info" role="note">
          <strong>Quyền thông báo hệ điều hành kiểm tra trên ứng dụng Android:</strong> Giao diện Web chỉ điều chỉnh tùy chọn máy chủ cho riêng workspace này
          (không triển khai Web Push và không tự suy ra quyền OS Android từ <code>pushEnabled</code> hoặc trạng thái <code>ACCEPTED</code>).
          Tắt push hoặc nâng ngưỡng <code>minSeverity</code> không xóa mục hộp thư (Inbox), không đổi <code>readAt</code>, không chặn Event ACK hay webhook.
        </div>

        {prefState.kind === 'loading' ? (
          <p className="push-hint" role="status">Đang tải cài đặt push của workspace…</p>
        ) : null}

        {prefState.kind === 'blocked' ? (
          <div className="push-notice push-notice-blocked" role="status">
            <span className="push-badge push-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
            <strong>{WB15_BLOCKED_CAPABILITIES.preference.endpoint}:</strong>{' '}
            <span>{prefState.message}</span>
          </div>
        ) : null}

        {prefState.kind === 'error' ? (
          <div className="push-notice push-notice-error" role="alert">
            <span>{prefState.message}</span>
          </div>
        ) : null}

        {prefNotice ? (
          <div
            className={`push-notice push-notice-${prefNotice.kind}`}
            role={prefNotice.kind === 'error' ? 'alert' : 'status'}
          >
            {prefNotice.kind === 'blocked' ? (
              <span className="push-badge push-badge-blocked">BLOCKED_DEPENDENCY</span>
            ) : null}{' '}
            <span>{prefNotice.message}</span>
          </div>
        ) : null}

        {prefState.kind === 'ready' ? (
          <>
            <dl className="push-meta-grid">
              <div>
                <dt>Trạng thái máy chủ (pushEnabled)</dt>
                <dd>{prefState.preference.pushEnabled ? 'Đang BẬT cho workspace này' : 'Đang TẮT cho workspace này'}</dd>
              </div>
              <div>
                <dt>Mức tối thiểu (minSeverity)</dt>
                <dd className="push-mono">{prefState.preference.minSeverity}</dd>
              </div>
              <div>
                <dt>Revision CAS (If-Match)</dt>
                <dd className="push-mono">
                  rev {prefState.preference.revision}
                  {prefState.preference.revision === 0 ? ' (mặc định chưa lưu)' : ''}
                </dd>
              </div>
              <div>
                <dt>Thời điểm hiệu lực máy chủ ({displayTimezone})</dt>
                <dd>
                  {prefState.preference.effectiveAt
                    ? (
                      <>
                        <div>{formatUtcLabel(prefState.preference.effectiveAt, displayTimezone)}</div>
                        <div className="push-mono push-sub">{prefState.preference.effectiveAt}</div>
                      </>
                    )
                    : 'Chưa từng ghi nhận cập nhật'}
                </dd>
              </div>
            </dl>

            <form className="push-form" onSubmit={(e) => void handleSavePreference(e)} noValidate>
              <div className="push-toggle-row">
                <input
                  id={enabledId}
                  type="checkbox"
                  checked={draftEnabled}
                  disabled={isSavingPref}
                  onChange={
                    /** Đánh dấu nháp dirty và cập nhật công tắc bật/tắt push riêng cho workspace hiện tại. */
                    (event) => {
                      dirtyPrefRef.current = true;
                      setDraftEnabled(event.target.checked);
                    }
                  }
                />
                <label htmlFor={enabledId}>
                  <strong>Nhận thông báo đẩy (push) cho workspace này</strong>
                  <span className="push-sub">
                    Trạng thái hiện tại trong biểu mẫu: {draftEnabled ? 'BẬT' : 'TẮT'} (chỉ áp dụng cho workspace hiện hành, không thay đổi workspace khác)
                  </span>
                </label>
              </div>

              <div className="push-field">
                <label htmlFor={severityId}>Mức độ sự kiện tối thiểu để gửi push (minSeverity)</label>
                <select
                  id={severityId}
                  className="push-select"
                  value={draftSeverity}
                  disabled={isSavingPref}
                  onChange={
                    /** Cập nhật ngưỡng severity theo enum hợp lệ INFO/WARNING/CRITICAL. */
                    (event) => {
                      dirtyPrefRef.current = true;
                      setDraftSeverity(event.target.value as PushMinSeverity);
                    }
                  }
                >
                  {PUSH_SEVERITIES.map((sev) => (
                    <option key={sev} value={sev}>
                      {sev}
                    </option>
                  ))}
                </select>
                <p className="push-hint">
                  Các sự kiện có mức thấp hơn <code>{draftSeverity}</code> vẫn được ghi vào hộp thư (Inbox) đầy đủ nhưng không gửi push ra ngoài.
                  {offline ? ' Đang ngoại tuyến: nút lưu bị khóa và không xếp hàng thay đổi.' : ''}
                </p>
              </div>

              <div className="push-actions">
                <button
                  type="submit"
                  className="push-btn push-btn-primary"
                  disabled={isSavingPref || offline}
                >
                  {isSavingPref
                    ? 'Đang lưu…'
                    : `Lưu cài đặt push (If-Match "${prefState.preference.revision}")`}
                </button>
                {isDirty ? (
                  <button
                    type="button"
                    className="push-btn push-btn-secondary"
                    disabled={isSavingPref}
                    onClick={
                      /** Hoàn tác nháp về đúng trạng thái hiện hành trên máy chủ. */
                      () => {
                        dirtyPrefRef.current = false;
                        setDraftEnabled(prefState.preference.pushEnabled);
                        setDraftSeverity(prefState.preference.minSeverity);
                      }
                    }
                  >
                    Hoàn tác nháp
                  </button>
                ) : null}
              </div>
            </form>
          </>
        ) : null}
      </section>

      <section className="push-panel" aria-labelledby={`${headingId}-diag`}>
        <div className="push-head">
          <div>
            <span className="push-badge push-badge-info">CHẨN ĐOÁN GỬI THÔNG BÁO</span>
            <h2 id={`${headingId}-diag`}>Chẩn đoán giao thông báo đẩy (Push Delivery)</h2>
          </div>
          {workspaceRole === 'ADMIN' ? (
            <button
              type="button"
              className="push-btn push-btn-ghost"
              disabled={diagState.kind === 'loading' || offline}
              onClick={
                /** Tải lại danh sách chẩn đoán từ trang đầu theo bộ lọc hiện tại. */
                () => setDiagReloadNonce((prev) => prev + 1)
              }
            >
              Làm mới chẩn đoán
            </button>
          ) : null}
        </div>

        {workspaceRole !== 'ADMIN' ? (
          <div className="push-notice push-notice-info" role="status">
            Chẩn đoán <code>GET /api/v1/push-deliveries</code> chỉ dành cho Quản trị viên (<strong>ADMIN</strong>) của workspace.
            Người dùng thường xem trạng thái thông báo và <code>readAt</code> của chính mình trong màn hình <strong>Hộp thư &amp; Sự kiện (WB-11)</strong>.
          </div>
        ) : (
          <>
            <div className="push-notice push-notice-info" role="note">
              <strong>Chính sách redaction &amp; giới hạn quan sát:</strong> Chỉ hiển thị metadata vận hành đã lọc (không token, không proof, không recipientId/email, không nội dung tin nhắn, không raw body provider).
              Trạng thái <code>ACCEPTED</code> chỉ xác nhận FCM đã tiếp nhận request, <strong>không</strong> đồng nghĩa OS đã hiển thị banner hoặc người dùng đã đọc (<code>readAt</code>).
              Kiểm thử <code>POST /api/v1/me/push-test</code> chỉ thực thi từ ứng dụng Android (AppBearer); trạng thái kết quả cá nhân hiển thị ở tab <strong>Hộp thư &amp; Sự kiện (WB-11)</strong>.
            </div>

            <form className="push-filters" onSubmit={handleApplyDiagnosticFilters}>
              <div className="push-field">
                <label htmlFor={`${headingId}-status`}>Trạng thái (status)</label>
                <select
                  id={`${headingId}-status`}
                  className="push-select"
                  value={diagStatus}
                  onChange={
                    /** Chọn trạng thái PushDelivery cần lọc (tách biệt với reasonCode). */
                    (e) => setDiagStatus(e.target.value as '' | PushDeliveryStatus)
                  }
                >
                  <option value="">Tất cả trạng thái</option>
                  {PUSH_DELIVERY_STATUSES.map(
                    /** Render từng trạng thái enum hợp lệ trong danh sách lọc. */
                    (st) => (
                      <option key={st} value={st}>{st}</option>
                    ),
                  )}
                </select>
              </div>
              <div className="push-field">
                <label htmlFor={`${headingId}-from`}>Từ UTC (RFC3339, mặc định 24h)</label>
                <input
                  id={`${headingId}-from`}
                  className="push-input push-mono"
                  type="text"
                  value={diagFrom}
                  placeholder="Để trống = 24h gần nhất"
                  onChange={
                    /** Cập nhật mốc bắt đầu UTC trong bộ lọc chẩn đoán. */
                    (e) => setDiagFrom(e.target.value)
                  }
                />
              </div>
              <div className="push-field">
                <label htmlFor={`${headingId}-to`}>Đến UTC (RFC3339)</label>
                <input
                  id={`${headingId}-to`}
                  className="push-input push-mono"
                  type="text"
                  value={diagTo}
                  placeholder="Để trống = hiện tại"
                  onChange={
                    /** Cập nhật mốc kết thúc UTC trong bộ lọc chẩn đoán. */
                    (e) => setDiagTo(e.target.value)
                  }
                />
              </div>
              <div className="push-field">
                <label htmlFor={`${headingId}-limit`}>Giới hạn trang (1–{PUSH_DIAGNOSTIC_MAX_LIMIT})</label>
                <input
                  id={`${headingId}-limit`}
                  className="push-input"
                  type="number"
                  min={1}
                  max={PUSH_DIAGNOSTIC_MAX_LIMIT}
                  value={diagLimit}
                  onChange={
                    /** Giới hạn số dòng chẩn đoán mỗi trang trong khoảng 1–100. */
                    (e) => setDiagLimit(Math.max(1, Math.min(PUSH_DIAGNOSTIC_MAX_LIMIT, Number(e.target.value) || PUSH_DIAGNOSTIC_DEFAULT_LIMIT)))
                  }
                />
              </div>
              <div className="push-filter-submit">
                <button type="submit" className="push-btn push-btn-secondary" disabled={diagState.kind === 'loading' || offline}>
                  Áp dụng bộ lọc
                </button>
                <button
                  type="button"
                  className="push-btn push-btn-ghost"
                  disabled={diagState.kind === 'loading' || offline}
                  onClick={handleClearDiagnosticFilters}
                >
                  Xóa bộ lọc
                </button>
              </div>
            </form>

            {diagState.kind === 'loading' ? (
              <p className="push-hint" role="status">Đang tải metadata chẩn đoán push…</p>
            ) : null}

            {diagState.kind === 'blocked' ? (
              <div className="push-notice push-notice-blocked" role="status">
                <span className="push-badge push-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
                <strong>{WB15_BLOCKED_CAPABILITIES.diagnostics.endpoint}:</strong>{' '}
                <span>{diagState.message}</span>
              </div>
            ) : null}

            {diagState.kind === 'error' ? (
              <div className="push-notice push-notice-error" role="alert">
                <span>{diagState.message}</span>
              </div>
            ) : null}

            {diagState.kind === 'ready' ? (
              diagState.items.length === 0 ? (
                <p className="push-hint" role="status">Không có bản ghi delivery push nào trong khoảng lọc này.</p>
              ) : (
                <div className="push-table-wrap">
                  <table className="push-table">
                    <thead>
                      <tr>
                        <th>Delivery ID</th>
                        <th>Trạng thái / Lý do</th>
                        <th>Lần thử (≤4)</th>
                        <th>Tạo / Hạn TTL ({displayTimezone})</th>
                        <th>Attempts (đã redaction)</th>
                      </tr>
                    </thead>
                    <tbody>
                      {diagState.items.map(
                        /** Render từng dòng PushDelivery đã redaction theo workspace hiện hành. */
                        (item) => (
                          <tr key={item.deliveryId}>
                          <td className="push-mono">{item.deliveryId}</td>
                          <td>
                            <strong>{item.status}</strong>
                            {item.status === 'ACCEPTED' ? (
                              <div className="push-sub">FCM đã tiếp nhận (chưa chứng minh đã hiển thị hoặc đã đọc)</div>
                            ) : null}
                            {item.reasonCode ? (
                              <div className="push-sub">
                                <span className="push-mono">{item.reasonCode}</span>: {formatSafeDiagnosticCode(item.reasonCode)}
                              </div>
                            ) : null}
                          </td>
                          <td className="push-mono">
                            {item.attemptCount}/4
                            {item.nextAttemptAt ? (
                              <div className="push-sub">
                                Thử tiếp: {formatUtcLabel(item.nextAttemptAt, displayTimezone)}
                              </div>
                            ) : null}
                          </td>
                          <td>
                            <div>Tạo: {formatUtcLabel(item.createdAt, displayTimezone)}</div>
                            <div className="push-sub">Hết hạn: {formatUtcLabel(item.expiresAt, displayTimezone)}</div>
                          </td>
                          <td>
                            {item.attempts.length === 0 ? (
                              <span className="push-sub">Chưa phát network call</span>
                            ) : (
                              <ul className="push-attempt-list">
                                {item.attempts.map(
                                  /** Render từng attempt (tối đa 4) với mã lỗi đã được làm sạch qua `formatSafeDiagnosticCode`. */
                                  (attempt) => (
                                    <li key={attempt.attemptNo}>
                                    <span className="push-mono">#{attempt.attemptNo}</span>{' '}
                                    {attempt.httpStatus !== null ? `HTTP ${attempt.httpStatus}` : 'no-HTTP'}
                                    {attempt.errorCode ? ` · ${formatSafeDiagnosticCode(attempt.errorCode)}` : ''}
                                    {attempt.latencyMs !== null ? ` · ${attempt.latencyMs}ms` : ''}
                                    {!attempt.resultKnown ? ' · kết quả chưa xác định' : ''}
                                  </li>
                                  ),
                                )}
                              </ul>
                            )}
                          </td>
                        </tr>
                      ),
                      )}
                    </tbody>
                  </table>
                  {diagState.nextCursor ? (
                    <div className="push-actions">
                      <button
                        type="button"
                        className="push-btn push-btn-secondary"
                        disabled={isLoadingMoreDiag || offline}
                        onClick={
                          /** Tải thêm các bản ghi delivery trong cùng cửa sổ thời gian đã đóng băng. */
                          () => void handleLoadMoreDiagnostics()
                        }
                      >
                        {isLoadingMoreDiag ? 'Đang tải thêm…' : 'Tải thêm delivery'}
                      </button>
                    </div>
                  ) : null}
                </div>
              )
            ) : null}
          </>
        )}
      </section>
    </div>
  );
}
