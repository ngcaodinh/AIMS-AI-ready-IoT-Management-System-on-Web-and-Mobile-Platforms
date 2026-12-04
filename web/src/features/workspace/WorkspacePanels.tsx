import { useEffect, useId, useLayoutEffect, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api';
import { countCodePoints, WorkspaceApiError } from './workspaceApi';
import {
  buildCreateWorkspacePayload,
  COMMON_IANA_TIMEZONES,
  formatWorkspaceShortId,
  generateWorkspaceIdempotencyKey,
  isValidIanaTimezone,
  normalizeWorkspaceDescription,
  normalizeWorkspaceName,
  WORKSPACE_065_BLOCKED_CAPABILITIES,
  WORKSPACE_CREATOR_QUOTA_LIMIT,
  WORKSPACE_DESCRIPTION_MAX_CODE_POINTS,
  WORKSPACE_NAME_MAX_CODE_POINTS,
  type WorkspaceDetailDto,
} from './workspaceContract';
import { createWorkspaceApi, getWorkspaceDetailApi } from './workspaceDirectoryApi';
import { formatUtcLabel } from '../preferences/timezoneFormatter';
import './workspace.css';

export interface WorkspaceCreatePanelProps {
  isOpen: boolean;
  session?: SessionMetadata;
  submitDisabled?: boolean;
  onWorkspaceCreated: (created: WorkspaceDetailDto, contextId: string) => Promise<boolean>;
  onAuthError?: (code: string) => void;
  onClose?: () => void;
}

export interface WorkspaceDetailPanelProps {
  workspaceId: string;
  workspaceName: string;
  workspaceRole: 'ADMIN' | 'USER';
  contextId: string;
  displayTimezone?: string;
  onAuthError: (code: string) => void;
}

type DetailFetchState =
  | { kind: 'loading' }
  | { kind: 'error'; code: string; message: string }
  | { kind: 'ready'; detail: WorkspaceDetailDto };

/**
 * Định dạng mốc thời gian UTC sang nhãn theo `displayTimezone` của hồ sơ mà không sửa chuỗi UTC gốc.
 * Input
 * Param: isoUtc — chuỗi thời gian RFC3339 kết thúc bằng `Z`, hoặc null.
 * Param: displayTimezone — múi giờ hiển thị IANA đang chọn ở hồ sơ cá nhân.
 * Output: chuỗi ngày giờ đã định dạng hoặc `Chưa có` nếu null.
 */
function formatTimestamp(isoUtc: string | null, displayTimezone = 'UTC'): string {
  return formatUtcLabel(isoUtc, displayTimezone, 'Chưa có');
}

/**
 * Chuyển mã lỗi API `GET /workspaces/{id}` thành thông báo tiếng Việt an toàn, không lộ tồn tại tài nguyên chéo workspace.
 * Input
 * Param: error — ngoại lệ thu được khi tải chi tiết workspace.
 * Output: cặp `{ code, message }` an toàn cho hiển thị UI.
 */
function mapWorkspaceDetailError(error: unknown): { code: string; message: string } {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'RESOURCE_NOT_FOUND' || error.status === 404) {
      return {
        code: error.code,
        message: 'Workspace không còn khả dụng hoặc quyền thành viên của bạn đã thay đổi.',
      };
    }
    if (error.code === 'FORBIDDEN' || error.status === 403) {
      return {
        code: error.code,
        message: 'Không thể đọc chi tiết workspace theo chính sách phiên hiện tại.',
      };
    }
    if (error.code === 'SERVICE_UNAVAILABLE' || error.status >= 500) {
      return {
        code: error.code,
        message: 'Dịch vụ workspace đang tạm gián đoạn. Vui lòng thử tải lại.',
      };
    }
    return {
      code: error.code,
      message: `Chưa thể tải chi tiết workspace (${error.code}).`,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Không thể kết nối tới dịch vụ workspace. Kiểm tra mạng rồi thử lại.',
  };
}

/**
 * Chuyển lỗi `WorkspaceApiError` của trường nhập thành map lỗi gắn trực tiếp cạnh control 065.
 * Input
 * Param: error — lỗi validation từ client hoặc backend `422 VALIDATION_ERROR`.
 * Output: bảng ánh xạ lỗi theo khóa `name`, `description`, `defaultTimezone`.
 */
function mapCreateFieldErrors(error: WorkspaceApiError): Record<string, string> {
  const errors: Record<string, string> = {};
  for (const item of error.fieldErrors) {
    if (item.path === '/name') {
      errors.name = `Tên workspace cần 1–${WORKSPACE_NAME_MAX_CODE_POINTS} ký tự hợp lệ (không chỉ khoảng trắng hoặc ký tự điều khiển).`;
    } else if (item.path === '/description') {
      errors.description = `Mô tả tối đa ${WORKSPACE_DESCRIPTION_MAX_CODE_POINTS} ký tự dạng văn bản thuần.`;
    } else if (item.path === '/defaultTimezone') {
      errors.defaultTimezone = 'Cần chọn hoặc nhập đúng định danh múi giờ IANA hợp lệ (ví dụ Asia/Bangkok, UTC).';
    }
  }
  return errors;
}

/**
 * Chuyển lỗi API `POST /api/v1/workspaces` (065 / PR #26) thành thông báo tiếng Việt an toàn,
 * phân biệt rõ quota 409, xung đột Idempotency-Key, route chưa gắn trước PR #26 và lỗi mạng/503 cần retry tay.
 * Input
 * Param: error — ngoại lệ từ `createWorkspaceApi`.
 * Output: `{ code, message, keepIdempotencyKey }` để điều khiển giữ hay cấp mới khóa Idempotency-Key.
 */
function mapWorkspaceCreateError(
  error: unknown,
): { code: string; message: string; keepIdempotencyKey: boolean } {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'WORKSPACE_LIMIT_EXCEEDED') {
      return {
        code: error.code,
        message: `Bạn đã đạt tối đa ${WORKSPACE_CREATOR_QUOTA_LIMIT} workspace tự tạo. Hãy chọn workspace hiện có hoặc liên hệ quản trị viên.`,
        keepIdempotencyKey: false,
      };
    }
    if (error.code === 'IDEMPOTENCY_CONFLICT') {
      return {
        code: error.code,
        message: 'Khóa Idempotency-Key đã gắn với nội dung khác. Nhấn Tạo workspace để gửi lại với khóa mới.',
        keepIdempotencyKey: false,
      };
    }
    if (error.code === 'ENDPOINT_UNAVAILABLE') {
      return {
        code: error.code,
        message: 'Máy chủ hiện tại chưa mở POST /api/v1/workspaces (đang chờ PR #26 hợp nhất vào dev); không tạo dữ liệu giả lập.',
        keepIdempotencyKey: false,
      };
    }
    if (error.code === 'RESOURCE_NOT_FOUND' || error.status === 404) {
      return {
        code: error.code,
        message: 'Không thể hoàn tất tạo hoặc phát lại workspace do quyền thành viên không còn hiệu lực.',
        keepIdempotencyKey: false,
      };
    }
    if (error.code === 'FORBIDDEN' || error.status === 403) {
      return {
        code: error.code,
        message: 'Tài khoản hoặc phiên hiện tại không được phép tạo workspace mới.',
        keepIdempotencyKey: false,
      };
    }
    if (error.status === 201 || error.code === 'SERVICE_UNAVAILABLE'
      || error.status >= 500 || error.code === 'NETWORK_ERROR') {
      return {
        code: error.code,
        message: 'Kết nối hoặc dịch vụ tạm gián đoạn. Giữ nguyên Idempotency-Key trong bộ nhớ để thử lại an toàn bằng tay.',
        keepIdempotencyKey: true,
      };
    }
    if (error.code === 'VALIDATION_ERROR') {
      return {
        code: error.code,
        message: 'Dữ liệu nhập chưa hợp lệ theo hợp đồng CreateWorkspaceRequest; hãy kiểm tra các trường được đánh dấu.',
        keepIdempotencyKey: false,
      };
    }
    return {
      code: error.code,
      message: `Không thể tạo workspace (${error.code}).`,
      keepIdempotencyKey: false,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Không thể kết nối tới dịch vụ workspace. Giữ nguyên Idempotency-Key để thử lại bằng tay.',
    keepIdempotencyKey: true,
  };
}

/**
 * Bảng tạo workspace (FEAT-TN-065 / WB-13) gọi thật `POST /api/v1/workspaces` với `Idempotency-Key`
 * bền theo ý định trong RAM (không tự retry on mount, không fallback mock).
 * Input
 * Param: props — trạng thái mở panel, metadata phiên (`contextId`, `csrfToken`), callback chọn workspace vừa tạo và xử lý lỗi auth.
 * Output: giao diện biểu mẫu tạo workspace hoặc `null` khi đang đóng.
 */
export function WorkspaceCreatePanel({
  isOpen,
  session,
  submitDisabled,
  onWorkspaceCreated,
  onAuthError,
  onClose,
}: WorkspaceCreatePanelProps) {
  const [name, setName] = useState('');
  const [description, setDescription] = useState('');
  const [defaultTimezone, setDefaultTimezone] = useState('Asia/Bangkok');
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [validationMessage, setValidationMessage] = useState<string>('');
  const [submitError, setSubmitError] = useState<{ code: string; message: string } | null>(null);
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({});

  // Giữ Idempotency-Key theo đúng cặp (contextId + payload canonical) trong RAM để retry 503/network phát lại cùng kết quả.
  const pendingIntentRef = useRef<{ key: string; canonicalJson: string; contextId: string } | null>(null);
  const abortRef = useRef<AbortController | null>(null);
  const lastContextIdRef = useRef('');

  const nameId = useId();
  const descId = useId();
  const tzId = useId();
  const tzListId = useId();
  const statusHintId = useId();

  const activeContextId = session?.contextId ?? '';

  /** Đồng bộ quyền gửi ngay khi rời picker, giữ ý định qua lần đối soát lại cùng phiên. */
  useLayoutEffect(() => {
    setIsSubmitting(false);
    if (activeContextId && activeContextId !== lastContextIdRef.current) {
      lastContextIdRef.current = activeContextId;
      pendingIntentRef.current = null;
      setName('');
      setDescription('');
      setDefaultTimezone('Asia/Bangkok');
      setFieldErrors({});
      setSubmitError(null);
      setValidationMessage('');
    }
    /** Ngừng đợi request khi picker mất quyền hoặc bị tháo, vì POST có thể đã được commit. */
    return () => {
      abortRef.current?.abort();
      abortRef.current = null;
    };
  }, [activeContextId]);

  if (!isOpen) return null;

  const normalizedDescLength = countCodePoints(description);

  /**
   * Kiểm tra dữ liệu nháp tại chỗ theo đúng luật `CreateWorkspaceRequest` trước khi người dùng bấm tạo thật.
   * Side effects: cập nhật `fieldErrors`, xóa thông báo lỗi submit cũ nếu nhập lại hợp lệ.
   */
  function handleValidateDraft(): void {
    setSubmitError(null);
    try {
      buildCreateWorkspacePayload({
        name,
        description,
        defaultTimezone,
      });
      setFieldErrors({});
      setValidationMessage('Dữ liệu nháp đạt chuẩn hợp đồng CreateWorkspaceRequest.');
    } catch (error) {
      if (error instanceof WorkspaceApiError) {
        setFieldErrors(mapCreateFieldErrors(error));
      }
      setValidationMessage('Biểu mẫu có trường chưa đạt chuẩn; hãy kiểm tra các mục được đánh dấu.');
    }
  }

  /**
   * Gửi lệnh tạo workspace thật tới `POST /api/v1/workspaces`, tái dùng `Idempotency-Key` nếu retry cùng payload sau 503/lỗi mạng
   * và chỉ chuyển sang workspace mới sau khi điều phối đối soát `GET /workspaces/{id}` thành công.
   * Side effects: phát HTTP POST, khóa nút gửi trong lúc xử lý, xóa/xoay vòng `pendingIntentRef` theo kết quả.
   */
  async function handleSubmitCreate(): Promise<void> {
    if (abortRef.current || submitDisabled) return;
    if (!session?.contextId || !session?.csrfToken) {
      setSubmitError({
        code: 'AUTH_CONTEXT_MISMATCH',
        message: 'Phiên xác thực chưa sẵn sàng để tạo workspace. Hãy tải lại hoặc đối soát phiên.',
      });
      return;
    }

    let payload;
    try {
      payload = buildCreateWorkspacePayload({
        name,
        description,
        defaultTimezone,
      });
      setFieldErrors({});
    } catch (error) {
      if (error instanceof WorkspaceApiError) {
        setFieldErrors(mapCreateFieldErrors(error));
      }
      setValidationMessage('Biểu mẫu có trường chưa đạt chuẩn; hãy kiểm tra các mục được đánh dấu.');
      return;
    }

    const canonicalJson = JSON.stringify(payload);
    const currentIntent = pendingIntentRef.current;
    const idempotencyKey = currentIntent
      && currentIntent.canonicalJson === canonicalJson
      && currentIntent.contextId === session.contextId
      ? currentIntent.key
      : generateWorkspaceIdempotencyKey();

    const intent = { key: idempotencyKey, canonicalJson, contextId: session.contextId };
    pendingIntentRef.current = intent;

    // Ref khóa đồng bộ lần gửi kế tiếp, kể cả trước khi React render lại nút.
    const controller = new AbortController();
    abortRef.current = controller;

    setIsSubmitting(true);
    setSubmitError(null);
    setValidationMessage('');

    try {
      const created = await createWorkspaceApi({
        contextId: session.contextId,
        csrfToken: session.csrfToken,
        idempotencyKey,
        input: payload,
        signal: controller.signal,
      });
      if (abortRef.current !== controller) return;
      const selected = await onWorkspaceCreated(created, session.contextId);
      // Chỉ bỏ receipt khi đã mở workspace và ý định này vẫn là lần gửi mới nhất.
      if (selected && pendingIntentRef.current === intent) {
        pendingIntentRef.current = null;
        setName('');
        setDescription('');
        setDefaultTimezone('Asia/Bangkok');
      }
    } catch (error) {
      if (abortRef.current !== controller) return;

      if (
        error instanceof WorkspaceApiError
        && (error.code === 'SESSION_EXPIRED'
          || error.code === 'SESSION_REVOKED'
          || error.code === 'PASSWORD_CHANGE_REQUIRED'
          || error.code === 'CSRF_INVALID'
          || error.code === 'AUTH_CONTEXT_MISMATCH')
      ) {
        onAuthError?.(error.code);
        return;
      }

      if (error instanceof WorkspaceApiError && error.code === 'VALIDATION_ERROR') {
        setFieldErrors(mapCreateFieldErrors(error));
      }

      const mapped = mapWorkspaceCreateError(error);
      if (!mapped.keepIdempotencyKey) {
        pendingIntentRef.current = null;
      }
      setSubmitError({ code: mapped.code, message: mapped.message });
    } finally {
      // Callback cũ không được mở khóa lần gửi mới sau khi quay lại picker.
      if (abortRef.current === controller) {
        abortRef.current = null;
        setIsSubmitting(false);
      }
    }
  }

  const nameInvalid = Boolean(fieldErrors.name) || (name.length > 0 && normalizeWorkspaceName(name) === null);
  const descCheck = normalizeWorkspaceDescription(description);
  const descInvalid = Boolean(fieldErrors.description) || !descCheck.ok;
  const tzInvalid = Boolean(fieldErrors.defaultTimezone) || (defaultTimezone.length > 0 && !isValidIanaTimezone(defaultTimezone));

  return (
    <section className="ws-panel ws-create-panel" aria-labelledby={`${nameId}-heading`}>
      <div className="ws-panel-head">
        <div>
          <span className="ws-badge ws-badge-info">POST /api/v1/workspaces · PR #26</span>
          <h2 id={`${nameId}-heading`}>Tạo workspace mới</h2>
        </div>
        {onClose ? (
          <button
            type="button"
            className="ws-btn ws-btn-ghost"
            disabled={isSubmitting}
            onClick={
              /** Đóng khung biểu mẫu tạo workspace mà không làm mất danh sách picker. */
              onClose
            }
          >
            Đóng
          </button>
        ) : null}
      </div>

      <p id={statusHintId} className="ws-hint">
        Hạn mức thiết kế tối đa {WORKSPACE_CREATOR_QUOTA_LIMIT} workspace do một tài khoản tạo. Mỗi lần bấm tạo dùng
        Idempotency-Key riêng trong bộ nhớ và gửi `X-CSRF-Token` của phiên hiện tại.
      </p>

      {submitError ? (
        <div className="ws-notice ws-notice-error" role="alert">
          <strong>Không thể tạo workspace ({submitError.code}):</strong>{' '}
          <span>{submitError.message}</span>
        </div>
      ) : null}

      <div className="ws-form-grid">
        <div className="ws-field">
          <label htmlFor={nameId}>Tên workspace (1–100 ký tự)</label>
          <input
            id={nameId}
            className="ws-input"
            type="text"
            value={name}
            placeholder="Ví dụ: Phòng Lab IoT"
            aria-invalid={nameInvalid}
            aria-describedby={fieldErrors.name ? `${nameId}-err` : undefined}
            onChange={
              /** Lưu tên thô trong state để kiểm tra chuẩn NFC + trim khi xác thực. */
              (event) => setName(event.target.value)
            }
          />
          {fieldErrors.name ? (
            <p id={`${nameId}-err`} className="ws-field-error">{fieldErrors.name}</p>
          ) : null}
        </div>

        <div className="ws-field">
          <label htmlFor={tzId}>Múi giờ mặc định (IANA)</label>
          <input
            id={tzId}
            className="ws-input"
            type="text"
            list={tzListId}
            value={defaultTimezone}
            placeholder="Asia/Bangkok"
            aria-invalid={tzInvalid}
            aria-describedby={fieldErrors.defaultTimezone ? `${tzId}-err` : `${tzId}-hint`}
            onChange={
              /** Cập nhật múi giờ IANA do người dùng chọn hoặc nhập, không tự fallback sang đồng hồ OS. */
              (event) => setDefaultTimezone(event.target.value)
            }
          />
          <datalist id={tzListId}>
            {COMMON_IANA_TIMEZONES.map(
              /** Gợi ý danh sách IANA chuẩn thường dùng. */
              (tz) => <option key={tz} value={tz} />,
            )}
          </datalist>
          <p id={`${tzId}-hint`} className="ws-hint">
            Chỉ làm múi giờ mặc định cho rule mới tạo sau này; không đổi lịch trình đang có.
          </p>
          {fieldErrors.defaultTimezone ? (
            <p id={`${tzId}-err`} className="ws-field-error">{fieldErrors.defaultTimezone}</p>
          ) : null}
        </div>

        <div className="ws-field ws-field-full">
          <label htmlFor={descId}>
            Mô tả (tùy chọn, {normalizedDescLength}/{WORKSPACE_DESCRIPTION_MAX_CODE_POINTS} ký tự)
          </label>
          <textarea
            id={descId}
            className="ws-textarea"
            rows={2}
            value={description}
            placeholder="Văn bản thuần mô tả phạm vi thiết bị hoặc nhóm sử dụng"
            aria-invalid={descInvalid}
            aria-describedby={fieldErrors.description ? `${descId}-err` : undefined}
            onChange={
              /** Giữ mô tả dạng văn bản thuần, không diễn giải HTML hoặc markdown. */
              (event) => setDescription(event.target.value)
            }
          />
          {fieldErrors.description ? (
            <p id={`${descId}-err`} className="ws-field-error">{fieldErrors.description}</p>
          ) : null}
        </div>
      </div>

      {validationMessage ? (
        <p className="ws-validation-status" role="status">{validationMessage}</p>
      ) : null}

      <div className="ws-actions">
        <button
          type="button"
          className="ws-btn ws-btn-secondary"
          disabled={isSubmitting}
          onClick={
            /** Cho phép kiểm thử điều kiện đầu vào theo hợp đồng 065 trước khi gửi request. */
            handleValidateDraft
          }
        >
          Kiểm tra dữ liệu nhập
        </button>
        <button
          type="button"
          className="ws-btn ws-btn-primary"
          disabled={isSubmitting || submitDisabled || !session}
          aria-describedby={statusHintId}
          onClick={
            /** Phát POST /api/v1/workspaces thật với Idempotency-Key và X-CSRF-Token. */
            () => void handleSubmitCreate()
          }
        >
          {isSubmitting ? 'Đang tạo workspace…' : 'Tạo workspace'}
        </button>
      </div>
    </section>
  );
}

/**
 * Hiển thị chi tiết workspace đang chọn từ API thật `GET /api/v1/workspaces/{id}` (FEAT-TN-065 / WB-13 & WB-14),
 * tách bạch `authzVersion` của Workspace với `membershipAuthzVersion` của Membership, kèm trạng thái `BLOCKED_DEPENDENCY` cho PATCH.
 * Input
 * Param: props — ID, tên, vai trò workspace hiện hành, `contextId` phiên và callback xử lý lỗi 401/409.
 * Output: khối chi tiết workspace đồng bộ theo generation mới nhất hoặc trạng thái tải/lỗi an toàn.
 */
export function WorkspaceDetailPanel({
  workspaceId,
  workspaceName,
  workspaceRole,
  contextId,
  displayTimezone = 'UTC',
  onAuthError,
}: WorkspaceDetailPanelProps) {
  const [fetchState, setFetchState] = useState<DetailFetchState>({ kind: 'loading' });
  const [reloadNonce, setReloadNonce] = useState(0);
  const [draftName, setDraftName] = useState(workspaceName);
  const [draftDescription, setDraftDescription] = useState('');
  const [draftTimezone, setDraftTimezone] = useState('Asia/Bangkok');

  const generationRef = useRef(0);
  const headingId = useId();
  const patchBlocked = WORKSPACE_065_BLOCKED_CAPABILITIES.patch;

  /** Tải chi tiết workspace hiện hành và hủy bỏ response trễ nếu người dùng chuyển workspace hoặc đăng xuất. */
  useEffect(() => {
    generationRef.current += 1;
    const activeGeneration = generationRef.current;
    const controller = new AbortController();
    setFetchState({ kind: 'loading' });

    /** Gọi `GET /api/v1/workspaces/{id}` để xác nhận metadata và các revision thật từ backend. */
    async function loadDetail(): Promise<void> {
      try {
        const detail = await getWorkspaceDetailApi({
          contextId,
          workspaceId,
          verifyWorkspaceHeader: true,
          signal: controller.signal,
        });
        if (activeGeneration !== generationRef.current || controller.signal.aborted) return;
        setFetchState({ kind: 'ready', detail });
        setDraftName(detail.name);
        setDraftDescription(detail.description ?? '');
        setDraftTimezone(detail.defaultTimezone);
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') return;
        if (activeGeneration !== generationRef.current || controller.signal.aborted) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
        ) {
          onAuthError(error.code);
          return;
        }
        const mapped = mapWorkspaceDetailError(error);
        setFetchState({ kind: 'error', code: mapped.code, message: mapped.message });
      }
    }

    queueMicrotask(
      /** Chờ cleanup đồng bộ của StrictMode trước khi gửi GET để lần effect đã hủy không phát request. */
      () => {
        if (!controller.signal.aborted) void loadDetail();
      },
    );
    /** Hủy lời gọi mạng ngay khi đổi workspace, đổi context phiên hoặc unmount. */
    return () => {
      controller.abort();
    };
  }, [contextId, workspaceId, reloadNonce, onAuthError]);

  return (
    <section className="ws-panel ws-detail-panel" aria-labelledby={headingId}>
      <div className="ws-panel-head">
        <div>
          <span className="ws-badge ws-badge-info">
            {workspaceRole === 'ADMIN' ? 'Quản trị viên · ADMIN' : 'Thành viên · USER'}
          </span>
          <h2 id={headingId}>Chi tiết &amp; cấu hình workspace (065)</h2>
        </div>
        <button
          type="button"
          className="ws-btn ws-btn-ghost"
          disabled={fetchState.kind === 'loading'}
          onClick={
            /** Tải lại chi tiết mới nhất từ máy chủ để đối soát revision và membership hiện hành. */
            () => setReloadNonce((prev) => prev + 1)
          }
        >
          Làm mới chi tiết
        </button>
      </div>

      {fetchState.kind === 'loading' ? (
        <div className="ws-skeleton" role="status" aria-busy="true">
          <span />
          <span />
          <p className="ws-hint">Đang tải thông tin cấu hình workspace từ máy chủ…</p>
        </div>
      ) : null}

      {fetchState.kind === 'error' ? (
        <div className="ws-notice ws-notice-error" role="alert">
          <p>{fetchState.message}</p>
        </div>
      ) : null}

      {fetchState.kind === 'ready' ? (
        <>
          <dl className="ws-meta-grid">
            <div>
              <dt>Mã workspace (UUID)</dt>
              <dd className="ws-mono">
                {fetchState.detail.id}{' '}
                <span className="ws-short-id">(#{formatWorkspaceShortId(fetchState.detail.id)})</span>
              </dd>
            </div>
            <div>
              <dt>Trạng thái vòng đời</dt>
              <dd>
                {fetchState.detail.status} · Membership {fetchState.detail.membershipStatus}
              </dd>
            </div>
            <div>
              <dt>Múi giờ mặc định (IANA)</dt>
              <dd className="ws-mono">{fetchState.detail.defaultTimezone}</dd>
            </div>
            <div>
              <dt>Revision cấu hình / Authz Workspace</dt>
              <dd className="ws-mono">
                rev {fetchState.detail.revision} · wsAuthz v{fetchState.detail.authzVersion}
              </dd>
            </div>
            <div>
              <dt>Revision / Authz Membership của bạn</dt>
              <dd className="ws-mono">
                mRev {fetchState.detail.membershipRevision} · mAuthz v{fetchState.detail.membershipAuthzVersion}
              </dd>
            </div>
            <div>
              <dt>Ngày tạo</dt>
              <dd>{formatTimestamp(fetchState.detail.createdAt, displayTimezone)}</dd>
            </div>
            <div className="ws-field-full">
              <dt>Mô tả</dt>
              <dd>{fetchState.detail.description ?? 'Chưa có mô tả.'}</dd>
            </div>
          </dl>

          {fetchState.detail.role === 'ADMIN' ? (
            <div className="ws-config-box">
              <div className="ws-panel-head">
                <h3>Cấu hình Admin (If-Match &ldquo;{fetchState.detail.revision}&rdquo;)</h3>
                <span className="ws-badge ws-badge-blocked">{patchBlocked.status}</span>
              </div>
              <div className="ws-notice ws-notice-blocked" role="status">
                <strong>Chưa thể lưu chỉnh sửa ({patchBlocked.endpoint}):</strong>{' '}
                <span>{patchBlocked.reason}</span>
              </div>
              <div className="ws-form-grid">
                <div className="ws-field">
                  <label htmlFor={`${headingId}-edit-name`}>Tên workspace</label>
                  <input
                    id={`${headingId}-edit-name`}
                    className="ws-input"
                    type="text"
                    value={draftName}
                    onChange={
                      /** Giữ nháp tên trong RAM để đối chiếu trước khi API PATCH khả dụng. */
                      (event) => setDraftName(event.target.value)
                    }
                  />
                </div>
                <div className="ws-field">
                  <label htmlFor={`${headingId}-edit-tz`}>Múi giờ mặc định (IANA)</label>
                  <input
                    id={`${headingId}-edit-tz`}
                    className="ws-input"
                    type="text"
                    value={draftTimezone}
                    onChange={
                      /** Cập nhật giá trị múi giờ nháp; không tự ghi đè rule/lịch đã lưu. */
                      (event) => setDraftTimezone(event.target.value)
                    }
                  />
                </div>
                <div className="ws-field ws-field-full">
                  <label htmlFor={`${headingId}-edit-desc`}>Mô tả (plain text)</label>
                  <textarea
                    id={`${headingId}-edit-desc`}
                    className="ws-textarea"
                    rows={2}
                    value={draftDescription}
                    onChange={
                      /** Cập nhật nháp mô tả plain text trong bộ nhớ giao diện. */
                      (event) => setDraftDescription(event.target.value)
                    }
                  />
                </div>
              </div>
              <p className="ws-hint">
                Lưu ý: đổi múi giờ mặc định chỉ áp dụng cho rule tạo mới sau thời điểm cập nhật; các lịch trình đã tồn tại giữ nguyên múi giờ cũ.
              </p>
              <div className="ws-actions">
                <button type="button" className="ws-btn ws-btn-primary" disabled>
                  Lưu cấu hình (chờ API PATCH)
                </button>
              </div>
            </div>
          ) : (
            <p className="ws-hint">
              Bạn đang truy cập với vai trò thành viên (USER); quyền chỉnh sửa cấu hình chỉ dành cho Quản trị viên tại workspace này.
            </p>
          )}
        </>
      ) : null}
    </section>
  );
}
