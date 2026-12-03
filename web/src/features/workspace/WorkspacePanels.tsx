import { useEffect, useId, useRef, useState } from 'react';
import { countCodePoints, WorkspaceApiError } from './workspaceApi';
import {
  buildCreateWorkspacePayload,
  COMMON_IANA_TIMEZONES,
  formatWorkspaceShortId,
  isValidIanaTimezone,
  normalizeWorkspaceDescription,
  normalizeWorkspaceName,
  WORKSPACE_065_BLOCKED_CAPABILITIES,
  WORKSPACE_CREATOR_QUOTA_LIMIT,
  WORKSPACE_DESCRIPTION_MAX_CODE_POINTS,
  WORKSPACE_NAME_MAX_CODE_POINTS,
  type WorkspaceDetailDto,
} from './workspaceContract';
import { getWorkspaceDetailApi } from './workspaceDirectoryApi';
import './workspace.css';

export interface WorkspaceCreatePanelProps {
  isOpen: boolean;
  onClose?: () => void;
}

export interface WorkspaceDetailPanelProps {
  workspaceId: string;
  workspaceName: string;
  workspaceRole: 'ADMIN' | 'USER';
  contextId: string;
  onAuthError: (code: string) => void;
}

type DetailFetchState =
  | { kind: 'loading' }
  | { kind: 'error'; code: string; message: string }
  | { kind: 'ready'; detail: WorkspaceDetailDto };

/**
 * Định dạng mốc thời gian UTC sang chuỗi dễ đọc theo giờ địa phương kèm hậu tố UTC gốc khi cần.
 * Input
 * Param: isoUtc — chuỗi thời gian RFC3339 kết thúc bằng `Z`, hoặc null.
 * Output: chuỗi ngày giờ đã định dạng hoặc `Chưa có` nếu null.
 */
function formatTimestamp(isoUtc: string | null): string {
  if (!isoUtc) return 'Chưa có';
  const parsed = Date.parse(isoUtc);
  if (!Number.isFinite(parsed)) return isoUtc;
  return new Intl.DateTimeFormat('vi-VN', {
    dateStyle: 'medium',
    timeStyle: 'medium',
  }).format(new Date(parsed));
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
 * Bảng tạo workspace (FEAT-TN-065 / WB-13) với kiểm tra hợp lệ chuẩn schema phía client
 * và trạng thái `BLOCKED_DEPENDENCY` rõ ràng do `POST /api/v1/workspaces` đang chờ PR #26.
 * Input
 * Param: props — trạng thái mở panel và callback đóng tùy chọn.
 * Output: giao diện biểu mẫu tạo workspace hoặc `null` khi đang đóng.
 */
export function WorkspaceCreatePanel({ isOpen, onClose }: WorkspaceCreatePanelProps) {
  const [name, setName] = useState('');
  const [description, setDescription] = useState('');
  const [defaultTimezone, setDefaultTimezone] = useState('Asia/Bangkok');
  const [validationMessage, setValidationMessage] = useState<string>('');
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({});

  const nameId = useId();
  const descId = useId();
  const tzId = useId();
  const tzListId = useId();
  const blockedId = useId();

  if (!isOpen) return null;

  const blocked = WORKSPACE_065_BLOCKED_CAPABILITIES.create;
  const normalizedDescLength = countCodePoints(description);

  /**
   * Kiểm tra dữ liệu nháp tại chỗ theo đúng luật `CreateWorkspaceRequest` (không gửi request giả khi PR #26 chưa hợp nhất).
   * Side effects: cập nhật `fieldErrors` và thông báo kiểm tra hợp lệ trong UI.
   */
  function handleValidateDraft(): void {
    const errors: Record<string, string> = {};
    try {
      buildCreateWorkspacePayload({
        name,
        description,
        defaultTimezone,
      });
      setFieldErrors({});
      setValidationMessage('Dữ liệu nháp hợp lệ theo hợp đồng CreateWorkspaceRequest; đang chờ PR #26 để gửi tạo thật.');
    } catch (error) {
      if (error instanceof WorkspaceApiError) {
        for (const item of error.fieldErrors) {
          if (item.path === '/name') {
            errors.name = `Tên workspace cần ${1}–${WORKSPACE_NAME_MAX_CODE_POINTS} ký tự hợp lệ (không chỉ khoảng trắng hoặc ký tự điều khiển).`;
          } else if (item.path === '/description') {
            errors.description = `Mô tả tối đa ${WORKSPACE_DESCRIPTION_MAX_CODE_POINTS} ký tự dạng văn bản thuần.`;
          } else if (item.path === '/defaultTimezone') {
            errors.defaultTimezone = 'Cần chọn hoặc nhập đúng định danh múi giờ IANA hợp lệ (ví dụ Asia/Bangkok, UTC).';
          }
        }
      }
      setFieldErrors(errors);
      setValidationMessage('Biểu mẫu có trường chưa đạt chuẩn; hãy kiểm tra các mục được đánh dấu.');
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
          <span className="ws-badge ws-badge-blocked">{blocked.status} · {blocked.dependencyRef}</span>
          <h2 id={`${nameId}-heading`}>Tạo workspace mới</h2>
        </div>
        {onClose ? (
          <button
            type="button"
            className="ws-btn ws-btn-ghost"
            onClick={
              /** Đóng khung xem trước biểu mẫu tạo workspace mà không làm mất danh sách picker. */
              onClose
            }
          >
            Đóng
          </button>
        ) : null}
      </div>

      <div id={blockedId} className="ws-notice ws-notice-blocked" role="status">
        <strong>Chưa thể gửi tạo workspace thật ({blocked.endpoint}):</strong>{' '}
        <span>{blocked.reason}</span>
      </div>

      <p className="ws-hint">
        Hạn mức thiết kế tối đa {WORKSPACE_CREATOR_QUOTA_LIMIT} workspace do một tài khoản tạo. Các trường được kiểm tra
        trước theo schema 065; tên trùng với workspace khác vẫn được phép vì hệ thống phân biệt bằng UUID.
      </p>

      <div className="ws-form-grid">
        <div className="ws-field">
          <label htmlFor={nameId}>Tên workspace (1–100 ký tự)</label>
          <input
            id={nameId}
            className="ws-input"
            type="text"
            value={name}
            maxLength={120}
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
          onClick={
            /** Cho phép kiểm thử điều kiện đầu vào theo hợp đồng 065 trước khi API PR #26 sẵn sàng. */
            handleValidateDraft
          }
        >
          Kiểm tra dữ liệu nhập
        </button>
        <button
          type="button"
          className="ws-btn ws-btn-primary"
          disabled
          aria-describedby={blockedId}
        >
          Tạo workspace (chờ PR #26)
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

    void loadDetail();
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
              <dd>{formatTimestamp(fetchState.detail.createdAt)}</dd>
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
