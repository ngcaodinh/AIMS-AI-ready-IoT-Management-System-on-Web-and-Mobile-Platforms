import { useEffect, useId, useMemo, useRef, useState, type FormEvent } from 'react';
import { getMe, type Profile, type ProfilePreferences, type SessionMetadata } from '../auth/api';
import { WorkspaceApiError } from '../workspace/workspaceApi';
import { COMMON_IANA_TIMEZONES } from '../workspace/workspaceContract';
import { listAuditLogsApi, patchProfilePreferencesApi } from './preferencesApi';
import {
  AUDIT_DEFAULT_LIMIT,
  AUDIT_MAX_LIMIT,
  buildPatchProfilePreferencesPayload,
  WB12_BLOCKED_CAPABILITIES,
  type AuditLogDto,
} from './preferencesContract';
import { formatUtcInstant, formatUtcLabel } from './timezoneFormatter';
import './preferences.css';

export interface ProfilePreferencesPanelProps {
  profile: Profile;
  preferences: ProfilePreferences;
  /** Cho phép chỉnh múi giờ; khả năng đọc audit không cấp quyền lưu tùy chọn. */
  canEditPreferences: boolean;
  session: SessionMetadata;
  workspaceId?: string;
  workspaceName?: string;
  workspaceRole?: 'ADMIN' | 'USER';
  offline?: boolean;
  onPreferencesUpdated: (preferences: ProfilePreferences, sourceContextId: string) => boolean;
  onAuthError: (code: string) => void;
  onClose?: () => void;
}

type AuditFetchState =
  | { kind: 'idle' }
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; code: string; message: string }
  | { kind: 'ready'; items: AuditLogDto[]; nextCursor: string | null; coverage: string | null };

/**
 * Diễn giải nhãn phạm vi chứng minh của header `X-Audit-Coverage` theo hợp đồng Batch 2A / Batch 3.
 * Input
 * Param: coverage — chuỗi `X-Audit-Coverage` do server trả về (hoặc `null`).
 * Output: mô tả ngắn tiếng Việt giúp Quản trị viên biết các nguồn dữ liệu đã xác minh.
 */
function formatAuditCoverageLabel(coverage: string | null): string {
  if (coverage === 'verified-batch3-rule-http-v1') {
    return 'X-Audit-Coverage: verified-batch3-rule-http-v1 (Batch 3 + Rule HTTP writers đã xác minh; legacy/global nằm ngoài phạm vi)';
  }
  if (coverage === 'verified-batch3-http-v1') {
    return 'X-Audit-Coverage: verified-batch3-http-v1 (Batch 3 HTTP writers đã xác minh; legacy/global nằm ngoài phạm vi)';
  }
  return coverage
    ? `X-Audit-Coverage: ${coverage}`
    : 'Phạm vi audit đã xác minh (không gồm legacy chưa đối soát và log global ngoài workspace)';
}

// Hai instant mẫu cách nhau 1 giờ đúng vào ranh giới lặp giờ DST mùa thu ở America/New_York để kiểm chứng offset phân biệt (RC-PREF-008).
const SAMPLE_OBSERVED_UTC = '2026-11-01T05:30:00Z';
const SAMPLE_DUE_UTC = '2026-11-01T06:30:00Z';

/**
 * Chuyển lỗi API cập nhật `PATCH /me/preferences` thành thông báo tiếng Việt rõ ràng và hướng phục hồi an toàn.
 * Input
 * Param: error — ngoại lệ thu được từ `patchProfilePreferencesApi`.
 * Output: đối tượng `{ code, message, blocked, lostResponse }` để UI xử lý nhánh CAS 412, validation 422, blocked 404/405 hoặc đối chiếu GET sau mất response.
 */
function mapPreferenceError(error: unknown): {
  code: string;
  message: string;
  blocked: boolean;
  lostResponse: boolean;
} {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'ENDPOINT_UNAVAILABLE') {
      return {
        code: error.code,
        message: WB12_BLOCKED_CAPABILITIES.patchPreferences.reason,
        blocked: true,
        lostResponse: false,
      };
    }
    if (error.code === 'TIMEZONE_INVALID' || error.code === 'VALIDATION_ERROR') {
      return {
        code: error.code,
        message: 'Múi giờ IANA không hợp lệ. Vui lòng chọn tên chuẩn phân biệt hoa/thường (ví dụ: Asia/Ho_Chi_Minh, Asia/Bangkok, UTC); không dùng offset (+07:00) hoặc viết tắt (ICT).',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.status === 412 || error.code === 'VERSION_CONFLICT') {
      return {
        code: 'VERSION_CONFLICT',
        message: 'Hồ sơ vừa được cập nhật từ phiên/thiết bị khác (412). Hệ thống đã tải lại bản mới nhất mà vẫn giữ lựa chọn nháp của bạn để đối chiếu.',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.status === 428 || error.code === 'PRECONDITION_REQUIRED') {
      return {
        code: 'PRECONDITION_REQUIRED',
        message: 'Thiếu tiêu đề If-Match revision (428). Hãy làm mới hồ sơ và thử áp dụng lại.',
        blocked: false,
        lostResponse: false,
      };
    }
    if (error.code === 'SERVICE_UNAVAILABLE' || error.status >= 500 || error.code === 'NETWORK_ERROR') {
      return {
        code: error.code,
        message: 'Mất kết nối hoặc dịch vụ tạm gián đoạn sau khi gửi yêu cầu. Đang đối chiếu lại với GET /api/v1/me (không tự gửi lại PATCH).',
        blocked: false,
        lostResponse: true,
      };
    }
    return {
      code: error.code,
      message: `Không thể cập nhật múi giờ hồ sơ (${error.code}).`,
      blocked: false,
      lostResponse: false,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Không thể kết nối máy chủ. Đang đối chiếu trạng thái từ GET /api/v1/me.',
    blocked: false,
    lostResponse: true,
  };
}

/**
 * Chuyển lỗi `GET /api/v1/audit-logs` thành thông báo tiếng Việt an toàn, tách bạch 403 USER với `BLOCKED_DEPENDENCY` khi route chưa mở.
 * Input
 * Param: error — ngoại lệ thu được từ `listAuditLogsApi`.
 * Output: `{ code, message, blocked }` để render panel kiểm toán chính xác.
 */
function mapAuditError(error: unknown): { code: string; message: string; blocked: boolean } {
  if (error instanceof WorkspaceApiError) {
    if (error.code === 'ENDPOINT_UNAVAILABLE') {
      return {
        code: error.code,
        message: WB12_BLOCKED_CAPABILITIES.auditLogs.reason,
        blocked: true,
      };
    }
    if (error.status === 403 || error.code === 'FORBIDDEN') {
      return {
        code: 'FORBIDDEN',
        message: 'Chỉ Quản trị viên (ADMIN) đang hoạt động mới có quyền xem nhật ký kiểm toán của workspace.',
        blocked: false,
      };
    }
    if (error.code === 'CURSOR_INVALID') {
      return {
        code: 'CURSOR_INVALID',
        message: 'Con trỏ phân trang audit đã hết hạn hoặc bộ lọc đã đổi. Hãy tải lại từ trang đầu.',
        blocked: false,
      };
    }
    if (error.code === 'QUERY_TOO_LARGE' || error.code === 'VALIDATION_ERROR') {
      const firstPath = error.fieldErrors[0]?.path ?? '';
      let message = 'Khoảng thời gian lọc không hợp lệ (cần UTC hợp lệ, from < to và tối đa 30 ngày).';
      if (firstPath === '/actorId' || firstPath === '/resourceId' || firstPath === '/correlationId') {
        message = `Định dạng UUID ở trường ${firstPath.slice(1)} chưa hợp lệ.`;
      } else if (firstPath === '/limit') {
        message = 'Số bản ghi mỗi trang (limit) phải nằm trong khoảng 1–100.';
      } else if (firstPath === '/action' || firstPath === '/resourceType') {
        message = `Giá trị lọc ${firstPath.slice(1)} chưa hợp lệ theo chuẩn AuditLog.`;
      }
      return {
        code: error.code,
        message,
        blocked: false,
      };
    }
    return {
      code: error.code,
      message: `Không thể tải nhật ký kiểm toán (${error.code}).`,
      blocked: false,
    };
  }
  return {
    code: 'NETWORK_ERROR',
    message: 'Mất kết nối tới dịch vụ nhật ký kiểm toán.',
    blocked: false,
  };
}

/**
 * Màn hình Hồ sơ, Múi giờ & Nhật ký kiểm toán (WB-12 / FEAT-TN-041 & FEAT-TN-040).
 * Cho phép chỉnh `displayTimezone` toàn cục với `If-Match` CAS ngay cả khi chưa chọn workspace,
 * cập nhật nhãn thời gian hiển thị từ UTC gốc mà không thay đổi Schedule/DB instants,
 * và cung cấp giao diện Audit Log chỉ dành cho Quản trị viên trong phạm vi workspace.
 * Input
 * Param: props — hồ sơ, tùy chọn cá nhân, cờ cho phép lưu, metadata phiên và ngữ cảnh workspace tùy chọn.
 * Output: giao diện WB-12 với tùy chọn múi giờ và khung Audit độc lập dành cho Admin.
 */
export function ProfilePreferencesPanel({
  profile,
  preferences,
  canEditPreferences,
  session,
  workspaceId,
  workspaceName,
  workspaceRole,
  offline = false,
  onPreferencesUpdated,
  onAuthError,
  onClose,
}: ProfilePreferencesPanelProps) {
  const [draftTimezone, setDraftTimezone] = useState(preferences.displayTimezone);
  const [isSaving, setIsSaving] = useState(false);
  const [isRefreshingMe, setIsRefreshingMe] = useState(false);
  const [saveNotice, setSaveNotice] = useState<{ kind: 'success' | 'info' | 'blocked' | 'error'; message: string } | null>(null);
  const [fieldError, setFieldError] = useState('');

  // Bộ lọc nhật ký kiểm toán (Admin only khi đã chọn workspace).
  const [auditActorId, setAuditActorId] = useState('');
  const [auditAction, setAuditAction] = useState('');
  const [auditResourceType, setAuditResourceType] = useState('');
  const [auditResourceId, setAuditResourceId] = useState('');
  const [auditCorrelationId, setAuditCorrelationId] = useState('');
  const [auditFrom, setAuditFrom] = useState('');
  const [auditTo, setAuditTo] = useState('');
  const [auditLimit, setAuditLimit] = useState(AUDIT_DEFAULT_LIMIT);
  const [auditState, setAuditState] = useState<AuditFetchState>({ kind: 'idle' });
  const [auditReloadNonce, setAuditReloadNonce] = useState(0);
  const [isLoadingMoreAudit, setIsLoadingMoreAudit] = useState(false);

  const headingId = useId();
  const tzInputId = useId();
  const tzListId = useId();
  const tzHintId = useId();

  const contextGenerationRef = useRef(0);
  const activeAbortRef = useRef<AbortController | null>(null);
  const lastContextKeyRef = useRef('');
  const dirtyRef = useRef(false);

  const contextKey = `${profile.id}:${session.contextId}`;

  /** Xóa draft và hủy request cũ ngay khi đổi tài khoản hoặc contextId (chống rò draft/response account cũ RC-PREF-004). */
  useEffect(() => {
    contextGenerationRef.current += 1;
    activeAbortRef.current?.abort();
    activeAbortRef.current = null;
    if (lastContextKeyRef.current !== contextKey) {
      lastContextKeyRef.current = contextKey;
      dirtyRef.current = false;
      setDraftTimezone(preferences.displayTimezone);
      setFieldError('');
      setSaveNotice(null);
      setIsSaving(false);
      setIsRefreshingMe(false);
    } else if (!dirtyRef.current) {
      setDraftTimezone(preferences.displayTimezone);
    }
    return () => {
      activeAbortRef.current?.abort();
      activeAbortRef.current = null;
    };
  }, [contextKey, preferences.displayTimezone]);

  const auditScopeKey = `${session.contextId}:${workspaceId ?? ''}:${workspaceRole ?? ''}`;
  const lastAuditScopeKeyRef = useRef(auditScopeKey);
  const auditGenerationRef = useRef(0);

  /** Tự động tải trang đầu nhật ký kiểm toán khi Quản trị viên mở WB-12 trong một workspace hợp lệ. */
  useEffect(() => {
    auditGenerationRef.current += 1;
    const activeGen = auditGenerationRef.current;

    const scopeChanged = lastAuditScopeKeyRef.current !== auditScopeKey;
    if (scopeChanged) {
      lastAuditScopeKeyRef.current = auditScopeKey;
      // Xóa bộ lọc audit cũ khi đổi workspace, vai trò hoặc context phiên để chống rò rỉ filter chéo tenant.
      setAuditActorId('');
      setAuditAction('');
      setAuditResourceType('');
      setAuditResourceId('');
      setAuditCorrelationId('');
      setAuditFrom('');
      setAuditTo('');
      setAuditLimit(AUDIT_DEFAULT_LIMIT);
    }

    if (!workspaceId || workspaceRole !== 'ADMIN') {
      setAuditState({ kind: 'idle' });
      return;
    }

    const controller = new AbortController();
    setAuditState({ kind: 'loading' });

    /** Tải trang đầu của `GET /api/v1/audit-logs` đúng scope workspace và kiểm soát lỗi auth/blocked. */
    async function loadInitialAudit(): Promise<void> {
      if (!workspaceId) return;
      try {
        const page = await listAuditLogsApi({
          workspaceId,
          session,
          filters: scopeChanged
            ? { limit: AUDIT_DEFAULT_LIMIT }
            : {
                ...(auditFrom.trim() ? { from: auditFrom.trim() } : {}),
                ...(auditTo.trim() ? { to: auditTo.trim() } : {}),
                ...(auditActorId.trim() ? { actorId: auditActorId.trim() } : {}),
                ...(auditAction.trim() ? { action: auditAction.trim() } : {}),
                ...(auditResourceType.trim() ? { resourceType: auditResourceType.trim() } : {}),
                ...(auditResourceId.trim() ? { resourceId: auditResourceId.trim() } : {}),
                ...(auditCorrelationId.trim() ? { correlationId: auditCorrelationId.trim() } : {}),
                limit: auditLimit,
              },
          signal: controller.signal,
        });
        if (controller.signal.aborted || activeGen !== auditGenerationRef.current) return;
        setAuditState({
          kind: 'ready',
          items: page.items,
          nextCursor: page.nextCursor,
          coverage: page.coverage ?? null,
        });
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') return;
        if (activeGen !== auditGenerationRef.current) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)
        ) {
          onAuthError(error.code);
          return;
        }
        const mapped = mapAuditError(error);
        setAuditState(
          mapped.blocked
            ? { kind: 'blocked', message: mapped.message }
            : { kind: 'error', code: mapped.code, message: mapped.message },
        );
      }
    }

    void loadInitialAudit();
    return () => {
      controller.abort();
    };
  }, [auditScopeKey, auditReloadNonce, session, workspaceId, workspaceRole, onAuthError]);

  const sampleObserved = useMemo(
    /** Tính nhãn hiển thị cho instant UTC mẫu 1 theo `displayTimezone` đang lưu trên server. */
    () => formatUtcInstant(SAMPLE_OBSERVED_UTC, preferences.displayTimezone),
    [preferences.displayTimezone],
  );
  const sampleDue = useMemo(
    /** Tính nhãn hiển thị cho instant UTC mẫu 2 (lệch 1h trong ranh giới lặp giờ DST) theo `displayTimezone`. */
    () => formatUtcInstant(SAMPLE_DUE_UTC, preferences.displayTimezone),
    [preferences.displayTimezone],
  );
  const draftPreview = useMemo(
    /** Xem trước ngay instant mẫu theo draft múi giờ nếu người dùng nhập IANA hợp lệ. */
    () => {
      try {
        const parsed = buildPatchProfilePreferencesPayload({ displayTimezone: draftTimezone });
        return formatUtcInstant(SAMPLE_OBSERVED_UTC, parsed.displayTimezone);
      } catch {
        return null;
      }
    },
    [draftTimezone],
  );

  /**
   * Đọc lại `GET /api/v1/me` để đồng bộ `displayTimezone` và `preferencesRevision` mới nhất từ máy chủ.
   * Input
   * Param: preserveDraft — giữ nguyên giá trị người dùng đang chọn trong form (dùng cho 412/lost response).
   * Output: `ProfilePreferences` mới nhất nếu cùng session, hoặc `null` nếu bị hủy/đổi phiên.
   */
  async function syncServerPreferences(preserveDraft: boolean): Promise<ProfilePreferences | null> {
    const gen = contextGenerationRef.current;
    const requestContextId = session.contextId;
    setIsRefreshingMe(true);
    try {
      const meResult = await getMe(requestContextId);
      if (gen !== contextGenerationRef.current || requestContextId !== session.contextId) {
        return null;
      }
      if (meResult.kind === 'limited') {
        onAuthError('PASSWORD_CHANGE_REQUIRED');
        return null;
      }
      if (meResult.contextId !== requestContextId || meResult.me.id !== profile.id) {
        onAuthError('AUTH_CONTEXT_MISMATCH');
        return null;
      }
      onPreferencesUpdated(meResult.preferences, requestContextId);
      if (!preserveDraft) {
        dirtyRef.current = false;
        setDraftTimezone(meResult.preferences.displayTimezone);
      }
      return meResult.preferences;
    } catch (error) {
      if (gen !== contextGenerationRef.current) return null;
      const code = error instanceof Error ? error.message : 'NETWORK_ERROR';
      if (['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'PASSWORD_CHANGE_REQUIRED'].includes(code)) {
        onAuthError(code);
      } else {
        setSaveNotice({
          kind: 'error',
          message: `Chưa thể đọc lại hồ sơ từ GET /api/v1/me (${code}). Không tự ghi đè cấu hình.`,
        });
      }
      return null;
    } finally {
      if (gen === contextGenerationRef.current) {
        setIsRefreshingMe(false);
      }
    }
  }

  /**
   * Gửi `PATCH /api/v1/me/preferences` với `If-Match` revision hiện tại; xử lý 412, mất response và lỗi IANA an toàn.
   * Input
   * Param: event — sự kiện submit biểu mẫu cập nhật múi giờ cá nhân.
   * Side effects: chỉ ghi khi được phép và có revision; cập nhật coordinator nếu thành công, đối chiếu GET /me khi 412 hoặc mất response.
   */
  async function handleSaveTimezone(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (!canEditPreferences || isSaving || offline) return;

    let validated;
    try {
      validated = buildPatchProfilePreferencesPayload({ displayTimezone: draftTimezone });
      setFieldError('');
    } catch (error) {
      setFieldError(mapPreferenceError(error).message);
      return;
    }

    const gen = contextGenerationRef.current;
    const requestContextId = session.contextId;
    const controller = new AbortController();
    activeAbortRef.current?.abort();
    activeAbortRef.current = controller;

    setIsSaving(true);
    setSaveNotice(null);

    try {
      const updated = await patchProfilePreferencesApi({
        session,
        ifMatchRevision: preferences.preferencesRevision,
        displayTimezone: validated.displayTimezone,
        signal: controller.signal,
      });
      if (gen !== contextGenerationRef.current || requestContextId !== session.contextId || controller.signal.aborted) {
        return;
      }
      const applied = onPreferencesUpdated(updated, requestContextId);
      if (!applied) return;
      dirtyRef.current = false;
      setDraftTimezone(updated.displayTimezone);
      setSaveNotice({
        kind: 'success',
        message: `Đã lưu múi giờ hiển thị ${updated.displayTimezone} (revision ${updated.preferencesRevision}). Mọi nhãn thời gian UTC trên giao diện đã cập nhật; dữ liệu UTC gốc và lịch rule đã publish giữ nguyên.`,
      });
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (gen !== contextGenerationRef.current || requestContextId !== session.contextId) return;

      if (
        error instanceof WorkspaceApiError
        && [401, 403, 409].includes(error.status)
        && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(error.code)
      ) {
        onAuthError(error.code);
        return;
      }

      const mapped = mapPreferenceError(error);
      if (mapped.blocked) {
        setSaveNotice({ kind: 'blocked', message: mapped.message });
        return;
      }
      if (mapped.code === 'TIMEZONE_INVALID' || mapped.code === 'VALIDATION_ERROR') {
        setFieldError(mapped.message);
        return;
      }
      if (mapped.code === 'VERSION_CONFLICT' || mapped.code === 'PRECONDITION_REQUIRED') {
        setSaveNotice({ kind: 'error', message: mapped.message });
        await syncServerPreferences(true);
        return;
      }
      if (mapped.lostResponse) {
        // Đối chiếu server bằng GET /me sau mất response (RC-PREF-010); không tự resend PATCH.
        const latest = await syncServerPreferences(true);
        if (latest && latest.displayTimezone === validated.displayTimezone) {
          dirtyRef.current = false;
          setDraftTimezone(latest.displayTimezone);
          setSaveNotice({
            kind: 'info',
            message: `Phản hồi PATCH trước bị gián đoạn; đối chiếu GET /me cho thấy máy chủ đang ở ${latest.displayTimezone} (rev ${latest.preferencesRevision}).`,
          });
        } else {
          setSaveNotice({
            kind: 'error',
            message: 'Phản hồi PATCH bị gián đoạn và trạng thái máy chủ chưa khớp lựa chọn nháp của bạn. Hãy kiểm tra bản máy chủ rồi bấm Lưu lại nếu muốn áp dụng.',
          });
        }
        return;
      }
      setSaveNotice({ kind: 'error', message: mapped.message });
    } finally {
      if (activeAbortRef.current === controller) {
        activeAbortRef.current = null;
      }
      if (gen === contextGenerationRef.current) {
        setIsSaving(false);
      }
    }
  }

  /**
   * Tải trang tiếp theo của nhật ký kiểm toán bằng `nextCursor` đã ký từ server.
   * Side effects: nối thêm item vào `auditState` nếu vẫn giữ nguyên scope/generation hiện tại.
   */
  async function handleLoadMoreAudit(): Promise<void> {
    if (!workspaceId || workspaceRole !== 'ADMIN' || auditState.kind !== 'ready' || !auditState.nextCursor || isLoadingMoreAudit) {
      return;
    }
    const activeGen = auditGenerationRef.current;
    const cursor = auditState.nextCursor;
    setIsLoadingMoreAudit(true);
    try {
      const page = await listAuditLogsApi({
        workspaceId,
        session,
        filters: {
          ...(auditFrom.trim() ? { from: auditFrom.trim() } : {}),
          ...(auditTo.trim() ? { to: auditTo.trim() } : {}),
          ...(auditActorId.trim() ? { actorId: auditActorId.trim() } : {}),
          ...(auditAction.trim() ? { action: auditAction.trim() } : {}),
          ...(auditResourceType.trim() ? { resourceType: auditResourceType.trim() } : {}),
          ...(auditResourceId.trim() ? { resourceId: auditResourceId.trim() } : {}),
          ...(auditCorrelationId.trim() ? { correlationId: auditCorrelationId.trim() } : {}),
          cursor,
          limit: auditLimit,
        },
      });
      if (activeGen !== auditGenerationRef.current) return;
      setAuditState((prev) => {
        if (prev.kind !== 'ready') return prev;
        const merged = new Map(prev.items.map(
          /** Khử trùng theo `id` để phân trang keyset an toàn khi có bản ghi mới chèn đầu trang. */
          (row) => [row.id, row] as const,
        ));
        for (const item of page.items) merged.set(item.id, item);
        return {
          kind: 'ready',
          items: [...merged.values()],
          nextCursor: page.nextCursor,
          coverage: page.coverage ?? prev.coverage,
        };
      });
    } catch (error) {
      if (activeGen !== auditGenerationRef.current) return;
      const mapped = mapAuditError(error);
      setAuditState({ kind: 'error', code: mapped.code, message: mapped.message });
    } finally {
      if (activeGen === auditGenerationRef.current) {
        setIsLoadingMoreAudit(false);
      }
    }
  }

  /** Áp dụng bộ lọc mới cho nhật ký kiểm toán (đặt lại về trang đầu). */
  function handleApplyAuditFilters(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    setAuditReloadNonce((prev) => prev + 1);
  }

  /** Xóa toàn bộ bộ lọc đang nhập và tải lại trang đầu nhật ký kiểm toán mặc định. */
  function handleResetAuditFilters(): void {
    setAuditFrom('');
    setAuditTo('');
    setAuditActorId('');
    setAuditAction('');
    setAuditResourceType('');
    setAuditResourceId('');
    setAuditCorrelationId('');
    setAuditLimit(AUDIT_DEFAULT_LIMIT);
    setAuditReloadNonce((prev) => prev + 1);
  }

  const isDirty = draftTimezone !== preferences.displayTimezone;

  return (
    <div className="pref-stack">
      <section className="pref-panel" aria-labelledby={headingId}>
        <div className="pref-head">
          <div>
            <span className="pref-badge pref-badge-info">HỒ SƠ CÁ NHÂN</span>
            <h2 id={headingId}>Hồ sơ &amp; Múi giờ hiển thị cá nhân</h2>
          </div>
          <div className="pref-head-actions">
            <button
              type="button"
              className="pref-btn pref-btn-ghost"
              disabled={isRefreshingMe || isSaving || offline}
              onClick={
                /** Tải lại `GET /api/v1/me` thủ công nhưng vẫn giữ lựa chọn nháp nếu người dùng đang sửa. */
                () => void syncServerPreferences(isDirty)
              }
            >
              {isRefreshingMe ? 'Đang đồng bộ…' : 'Đồng bộ lại'}
            </button>
            {onClose ? (
              <button
                type="button"
                className="pref-btn pref-btn-ghost"
                onClick={
                  /** Đóng khung chỉnh múi giờ trên picker mà không mất danh sách workspace. */
                  onClose
                }
              >
                Đóng
              </button>
            ) : null}
          </div>
        </div>

        <dl className="pref-meta-grid">
          <div>
            <dt>Tài khoản</dt>
            <dd>{profile.email}</dd>
          </div>
          <div>
            <dt>Múi giờ đang lưu trên máy chủ</dt>
            <dd className="pref-mono">
              {preferences.displayTimezone}
              {sampleObserved.isTemporaryUtcFallback ? ' (UTC tạm thời trên trình duyệt)' : ''}
            </dd>
          </div>
          <div>
            <dt>Preferences Revision (If-Match)</dt>
            <dd className="pref-mono">rev {preferences.preferencesRevision}</dd>
          </div>
          <div>
            <dt>Phạm vi</dt>
            <dd>Toàn cục theo tài khoản (không phụ thuộc workspace)</dd>
          </div>
        </dl>

        <div className="pref-notice pref-notice-info" role="note">
          <strong>Nguyên tắc bất biến UTC &amp; lịch trình:</strong> Thay đổi <code>displayTimezone</code> chỉ đổi cách hiển thị nhãn thời gian trên Web/App.
          Giá trị <code>observedAt</code> / <code>dueAt</code> UTC trong cơ sở dữ liệu và múi giờ của các <code>RuleVersion</code> schedule đã publish tuyệt đối không thay đổi.
        </div>

        {saveNotice ? (
          <div
            className={`pref-notice pref-notice-${saveNotice.kind}`}
            role={saveNotice.kind === 'error' ? 'alert' : 'status'}
          >
            {saveNotice.kind === 'blocked' ? (
              <span className="pref-badge pref-badge-blocked">BLOCKED_DEPENDENCY</span>
            ) : null}{' '}
            <span>{saveNotice.message}</span>
          </div>
        ) : null}

        <form className="pref-form" onSubmit={(e) => void handleSaveTimezone(e)} noValidate>
          <div className="pref-field">
            <label htmlFor={tzInputId}>
              Múi giờ hiển thị IANA (<code>If-Match: &ldquo;{preferences.preferencesRevision}&rdquo;</code>)
            </label>
            <div className="pref-input-row">
              <input
                id={tzInputId}
                className="pref-input pref-mono"
                type="text"
                list={tzListId}
                value={draftTimezone}
                placeholder="Asia/Ho_Chi_Minh hoặc UTC"
                aria-invalid={Boolean(fieldError)}
                aria-describedby={fieldError ? `${tzInputId}-err ${tzHintId}` : tzHintId}
                disabled={!canEditPreferences || isSaving}
                onChange={
                  /** Lưu draft trong RAM và xóa lỗi field cũ khi người dùng sửa tiếp. */
                  (event) => {
                    dirtyRef.current = event.target.value !== preferences.displayTimezone;
                    setDraftTimezone(event.target.value);
                    if (fieldError) setFieldError('');
                  }
                }
              />
              <button
                type="submit"
                className="pref-btn pref-btn-primary"
                disabled={!canEditPreferences || isSaving || offline}
              >
                {isSaving ? 'Đang lưu…' : 'Lưu múi giờ'}
              </button>
              {isDirty ? (
                <button
                  type="button"
                  className="pref-btn pref-btn-secondary"
                  disabled={!canEditPreferences || isSaving}
                  onClick={
                    /** Khôi phục ô nhập về đúng giá trị server đang lưu. */
                    () => {
                      dirtyRef.current = false;
                      setDraftTimezone(preferences.displayTimezone);
                      setFieldError('');
                    }
                  }
                >
                  Hoàn tác nháp
                </button>
              ) : null}
            </div>
            <datalist id={tzListId}>
              {COMMON_IANA_TIMEZONES.map(
                /** Gợi ý các múi giờ IANA chuẩn thường dùng. */
                (zone) => <option key={zone} value={zone} />,
              )}
            </datalist>
            <p id={tzHintId} className="pref-hint">
              Phân biệt hoa/thường theo chuẩn IANA (ví dụ <code>Asia/Ho_Chi_Minh</code>, <code>UTC</code>, <code>America/New_York</code>).
              {!canEditPreferences ? ' Chỉ đọc: máy chủ chưa xác nhận hỗ trợ lưu múi giờ.' : ''}
              {offline ? ' Đang ngoại tuyến: không xếp hàng yêu cầu cập nhật hồ sơ.' : ''}
            </p>
            {fieldError ? (
              <p id={`${tzInputId}-err`} className="pref-field-error" role="alert">{fieldError}</p>
            ) : null}
          </div>
        </form>

        <div className="pref-preview-box" aria-label="Đối chiếu nhãn hiển thị và instant UTC gốc">
          <h3>Đối chiếu UTC gốc → nhãn hiển thị (bao gồm phân biệt lặp giờ DST)</h3>
          <dl className="pref-preview-grid">
            <div>
              <dt>Instant UTC mẫu 1 (<code>{SAMPLE_OBSERVED_UTC}</code>)</dt>
              <dd>{sampleObserved.label}</dd>
            </div>
            <div>
              <dt>Instant UTC mẫu 2 (<code>{SAMPLE_DUE_UTC}</code>)</dt>
              <dd>{sampleDue.label}</dd>
            </div>
            {draftPreview && isDirty ? (
              <div className="pref-field-full">
                <dt>Xem trước theo nháp (<code>{draftTimezone}</code> — chưa lưu server)</dt>
                <dd>{draftPreview.label}</dd>
              </div>
            ) : null}
          </dl>
        </div>
      </section>

      {workspaceId ? (
        <section className="pref-panel" aria-labelledby={`${headingId}-audit`}>
          <div className="pref-head">
            <div>
              <span className="pref-badge pref-badge-info">NHẬT KÝ KIỂM TOÁN</span>
              <h2 id={`${headingId}-audit`}>Nhật ký kiểm toán workspace ({workspaceName ?? workspaceId})</h2>
            </div>
            {workspaceRole === 'ADMIN' ? (
              <button
                type="button"
                className="pref-btn pref-btn-ghost"
                disabled={auditState.kind === 'loading' || offline}
                onClick={
                  /** Tải lại trang đầu nhật ký kiểm toán theo bộ lọc hiện tại. */
                  () => setAuditReloadNonce((prev) => prev + 1)
                }
              >
                Làm mới audit
              </button>
            ) : null}
          </div>

          {workspaceRole !== 'ADMIN' ? (
            <div className="pref-notice pref-notice-info" role="status">
              Vai trò thành viên (<strong>USER</strong>) không có quyền xem nhật ký kiểm toán toàn workspace (<code>GET /api/v1/audit-logs</code>).
              Bạn có thể xem lịch sử thao tác cá nhân trong màn hình Thiết bị hoặc Hộp thư/Sự kiện.
            </div>
          ) : (
            <>
              <form className="pref-audit-filters" onSubmit={handleApplyAuditFilters}>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-from`}>Từ UTC (RFC3339)</label>
                  <input
                    id={`${headingId}-from`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditFrom}
                    placeholder="2026-12-01T00:00:00Z"
                    onChange={(e) => setAuditFrom(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-to`}>Đến UTC (RFC3339)</label>
                  <input
                    id={`${headingId}-to`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditTo}
                    placeholder="2026-12-04T00:00:00Z"
                    onChange={(e) => setAuditTo(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-actor`}>Actor UUID (actorId)</label>
                  <input
                    id={`${headingId}-actor`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditActorId}
                    placeholder="xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"
                    onChange={(e) => setAuditActorId(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-action`}>Hành động (action)</label>
                  <input
                    id={`${headingId}-action`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditAction}
                    placeholder="RULE_DRAFT_CHANGED"
                    onChange={(e) => setAuditAction(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-resType`}>Loại tài nguyên</label>
                  <input
                    id={`${headingId}-resType`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditResourceType}
                    placeholder="RULE hoặc DEVICE"
                    onChange={(e) => setAuditResourceType(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-resId`}>Resource UUID (resourceId)</label>
                  <input
                    id={`${headingId}-resId`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditResourceId}
                    placeholder="xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"
                    onChange={(e) => setAuditResourceId(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-corr`}>Correlation UUID</label>
                  <input
                    id={`${headingId}-corr`}
                    className="pref-input pref-mono"
                    type="text"
                    value={auditCorrelationId}
                    placeholder="xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"
                    onChange={(e) => setAuditCorrelationId(e.target.value)}
                  />
                </div>
                <div className="pref-field">
                  <label htmlFor={`${headingId}-limit`}>Số dòng / trang (1–{AUDIT_MAX_LIMIT})</label>
                  <input
                    id={`${headingId}-limit`}
                    className="pref-input"
                    type="number"
                    min={1}
                    max={AUDIT_MAX_LIMIT}
                    value={auditLimit}
                    onChange={(e) => setAuditLimit(Math.max(1, Math.min(AUDIT_MAX_LIMIT, Number(e.target.value) || AUDIT_DEFAULT_LIMIT)))}
                  />
                </div>
                <div className="pref-filter-submit">
                  <button type="submit" className="pref-btn pref-btn-secondary" disabled={auditState.kind === 'loading' || offline}>
                    Lọc nhật ký
                  </button>
                  <button
                    type="button"
                    className="pref-btn pref-btn-ghost"
                    disabled={auditState.kind === 'loading' || offline}
                    onClick={handleResetAuditFilters}
                  >
                    Xóa bộ lọc
                  </button>
                </div>
              </form>

              {auditState.kind === 'loading' ? (
                <p className="pref-hint" role="status">Đang tải nhật ký kiểm toán từ máy chủ…</p>
              ) : null}

              {auditState.kind === 'blocked' ? (
                <div className="pref-notice pref-notice-blocked" role="status">
                  <span className="pref-badge pref-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
                  <strong>{WB12_BLOCKED_CAPABILITIES.auditLogs.endpoint}:</strong>{' '}
                  <span>{auditState.message}</span>
                </div>
              ) : null}

              {auditState.kind === 'error' ? (
                <div className="pref-notice pref-notice-error" role="alert">
                  <span>{auditState.message}</span>
                </div>
              ) : null}

              {auditState.kind === 'ready' ? (
                <>
                  <div className="pref-notice pref-notice-info" role="status">
                    {formatAuditCoverageLabel(auditState.coverage)}
                  </div>
                  {auditState.items.length === 0 ? (
                    <p className="pref-hint" role="status">Không có bản ghi kiểm toán nào khớp bộ lọc trong phạm vi lưu giữ.</p>
                  ) : (
                    <div className="pref-table-wrap">
                      <table className="pref-table">
                        <thead>
                          <tr>
                            <th>Thời gian ({preferences.displayTimezone})</th>
                            <th>Hành động / Pha</th>
                            <th>Tài nguyên &amp; Liên kết</th>
                            <th>Actor &amp; Provenance</th>
                            <th>Kết quả / Revision / Diff</th>
                          </tr>
                        </thead>
                        <tbody>
                          {auditState.items.map((row) => (
                            <tr key={row.id}>
                              <td>
                                <div>{formatUtcLabel(row.createdAt, preferences.displayTimezone)}</div>
                                <div className="pref-mono pref-sub">created: {row.createdAt}</div>
                                <div className="pref-mono pref-sub">occurred: {row.occurredAt}</div>
                              </td>
                              <td>
                                <strong className="pref-mono">{row.action}</strong>
                                <div className="pref-sub">{row.phase} · {row.entryPoint}</div>
                                <div className="pref-mono pref-sub">corr: {row.correlationId}</div>
                              </td>
                              <td className="pref-mono">
                                <div>{row.resourceType}:{row.resourceId}</div>
                                {row.links.length > 0 ? (
                                  <div className="pref-sub">
                                    links: {row.links.map((link) => `${link.resourceType}:${link.resourceId.slice(0, 8)}`).join(', ')}
                                  </div>
                                ) : null}
                              </td>
                              <td className="pref-mono">
                                <div>
                                  {row.actorType}
                                  {row.actorId ? `:${row.actorId}` : ''}
                                </div>
                                {row.initiatedBy ? <div className="pref-sub">initiatedBy: {row.initiatedBy}</div> : null}
                                {row.ruleOwnerId ? <div className="pref-sub">ruleOwner: {row.ruleOwnerId}</div> : null}
                              </td>
                              <td>
                                <span>{row.result}</span>
                                {row.reasonCode ? <span className="pref-mono pref-sub"> ({row.reasonCode})</span> : null}
                                {row.revisionBefore !== null || row.revisionAfter !== null ? (
                                  <div className="pref-mono pref-sub">
                                    rev {row.revisionBefore ?? '—'} → {row.revisionAfter ?? '—'}
                                  </div>
                                ) : null}
                                {row.changes.length > 0 ? (
                                  <div className="pref-mono pref-sub">
                                    {row.changes
                                      .map((c) => {
                                        if (c.before !== undefined || c.after !== undefined) {
                                          return `${c.field}: ${String(c.before ?? '—')} → ${String(c.after ?? '—')}`;
                                        }
                                        return c.field;
                                      })
                                      .join('; ')}
                                  </div>
                                ) : null}
                              </td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                      {auditState.nextCursor ? (
                        <div className="pref-actions">
                          <button
                            type="button"
                            className="pref-btn pref-btn-secondary"
                            disabled={isLoadingMoreAudit || offline}
                            onClick={
                              /** Tải tiếp trang nhật ký kiểm toán bằng con trỏ đã ký từ backend. */
                              () => void handleLoadMoreAudit()
                            }
                          >
                            {isLoadingMoreAudit ? 'Đang tải thêm…' : 'Tải thêm nhật ký'}
                          </button>
                        </div>
                      ) : null}
                    </div>
                  )}
                </>
              ) : null}
            </>
          )}
        </section>
      ) : null}
    </div>
  );
}
