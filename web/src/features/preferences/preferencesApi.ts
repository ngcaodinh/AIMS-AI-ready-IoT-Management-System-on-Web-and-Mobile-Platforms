import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  isPositiveInt,
  MAX_REST_BODY_BYTES,
  parseErrorEnvelope,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildPatchProfilePreferencesPayload,
  parseAuditLogsPageDto,
  parseProfilePreferencesDto,
  validateAuditLogQueryFilters,
  type AuditLogQueryFilters,
  type AuditLogsPageDto,
  type ProfilePreferencesDto,
} from './preferencesContract.ts';

/** Tham số gọi `PATCH /api/v1/me/preferences` toàn cục (không mang `X-Workspace-Id`). */
export interface PatchProfilePreferencesRequest {
  session: SessionMetadata;
  ifMatchRevision: number;
  displayTimezone: string;
  signal?: AbortSignal;
}

/** Tham số gọi `GET /api/v1/audit-logs` dành cho Admin workspace. */
export interface ListAuditLogsRequest {
  workspaceId: string;
  session: SessionMetadata;
  filters?: AuditLogQueryFilters;
  signal?: AbortSignal;
}

// Thời hạn chờ tối đa (ms) cho lời gọi global `/me/preferences` để giữ UI phản hồi nhanh và không treo khi mất mạng.
const PROFILE_PREF_TIMEOUT_MS = 15_000;

/**
 * Cập nhật múi giờ hiển thị toàn cục qua `PATCH /api/v1/me/preferences` với `If-Match` CAS.
 * Route này thuộc phạm vi account toàn cục nên tuyệt đối không gửi `X-Workspace-Id` (dùng được cả khi user chưa có workspace).
 * Input
 * Param: request — metadata phiên (`contextId`, `csrfToken`), `ifMatchRevision` hiện tại và `displayTimezone` mới.
 * Output: `ProfilePreferencesDto` mới sau khi server commit.
 * Errors: ném `WorkspaceApiError` cho 412/428/422/401/403/409/503, `NETWORK_ERROR`, hoặc `ENDPOINT_UNAVAILABLE` khi route chưa mở trên backend.
 */
export async function patchProfilePreferencesApi(
  request: PatchProfilePreferencesRequest,
): Promise<ProfilePreferencesDto> {
  if (!isContractUuid(request.session.contextId) || !request.session.csrfToken) {
    throw new WorkspaceApiError('AUTH_CONTEXT_MISMATCH', 409);
  }
  if (!isPositiveInt(request.ifMatchRevision)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/ifMatch', code: 'FORMAT' }]);
  }

  const payload = buildPatchProfilePreferencesPayload({ displayTimezone: request.displayTimezone });
  const serialized = JSON.stringify(payload);
  if (new TextEncoder().encode(serialized).length > MAX_REST_BODY_BYTES) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 413);
  }

  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy lời gọi nếu máy chủ không phản hồi trong hạn mức UX; không tự động resend vì kết quả có thể UNKNOWN. */
    () => controller.abort(),
    PROFILE_PREF_TIMEOUT_MS,
  );
  /** Chuyển tiếp hủy từ caller khi user đăng xuất, đổi phiên hoặc unmount view. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (request.signal) {
    if (request.signal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu cập nhật hồ sơ đã bị hủy.', 'AbortError');
    }
    request.signal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch('/api/v1/me/preferences', {
      method: 'PATCH',
      headers: {
        'Content-Type': 'application/json',
        'X-Auth-Context-Id': request.session.contextId,
        'X-CSRF-Token': request.session.csrfToken,
        'If-Match': `"${request.ifMatchRevision}"`,
      },
      body: serialized,
      credentials: 'include',
      cache: 'no-store',
      signal: controller.signal,
    });

    if (!response.ok) {
      let errorBody: unknown;
      try {
        errorBody = await response.json();
      } catch {
        if (response.status >= 500) {
          throw new WorkspaceApiError('SERVICE_UNAVAILABLE', response.status);
        }
        if (response.status === 404 || response.status === 405) {
          throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', response.status);
        }
        throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
      }
      const parsed = parseErrorEnvelope(response.status, errorBody);
      // Fallback bảo vệ route chưa triển khai trên dev (`protected_unavailable`) trả 404 RESOURCE_NOT_FOUND cho endpoint toàn cục luôn tồn tại của user.
      if (response.status === 404 && parsed.code === 'RESOURCE_NOT_FOUND') {
        throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', 404, [], parsed.correlationId);
      }
      if (response.status === 405) {
        throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', 405, [], parsed.correlationId);
      }
      throw parsed;
    }

    let body: unknown;
    try {
      body = await response.json();
    } catch {
      throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
    }
    return parseProfilePreferencesDto(body);
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') {
      if (request.signal?.aborted) throw error;
      throw new WorkspaceApiError('NETWORK_ERROR', 0);
    }
    if (error instanceof WorkspaceApiError) throw error;
    throw new WorkspaceApiError('NETWORK_ERROR', 0);
  } finally {
    window.clearTimeout(timeoutId);
    request.signal?.removeEventListener('abort', forwardAbort);
  }
}

/**
 * Tải nhật ký kiểm toán scoped workspace cho Admin qua `GET /api/v1/audit-logs` (FEAT-TN-040).
 * Input
 * Param: request — `workspaceId`, `session`, bộ lọc hợp lệ và tín hiệu hủy.
 * Output: `AuditLogsPageDto` gồm các bản ghi đã redaction và `nextCursor`.
 * Errors: ném `WorkspaceApiError` cho 403/422/400 `CURSOR_INVALID`/401/409/503 hoặc `ENDPOINT_UNAVAILABLE` khi route chưa gắn.
 */
export async function listAuditLogsApi(request: ListAuditLogsRequest): Promise<AuditLogsPageDto> {
  const filters = request.filters ?? {};
  validateAuditLogQueryFilters(filters);

  const params = new URLSearchParams();
  if (filters.from) params.set('from', filters.from);
  if (filters.to) params.set('to', filters.to);
  if (filters.actorId) params.set('actorId', filters.actorId);
  if (filters.action) params.set('action', filters.action);
  if (filters.resourceType) params.set('resourceType', filters.resourceType);
  if (filters.resourceId) params.set('resourceId', filters.resourceId);
  if (filters.correlationId) params.set('correlationId', filters.correlationId);
  if (filters.cursor) params.set('cursor', filters.cursor);
  if (filters.limit !== undefined) params.set('limit', String(filters.limit));

  const queryString = params.toString();
  const path = queryString ? `/audit-logs?${queryString}` : '/audit-logs';

  try {
    const { body, headers } = await workspaceRequest(path, {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseAuditLogsPageDto(body, request.workspaceId, headers?.get('X-Audit-Coverage') ?? null);
  } catch (error) {
    if (error instanceof WorkspaceApiError) {
      if ((error.status === 404 && error.code === 'RESOURCE_NOT_FOUND') || error.status === 405 || error.code === 'PROTOCOL_ERROR' && error.status === 404) {
        throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', error.status, [], error.correlationId);
      }
    }
    throw error;
  }
}

/**
 * Thăm dò không gây mutation xem endpoint toàn cục `PATCH /api/v1/me/preferences` có được mount trên backend hay không.
 * Backend Axum gắn route chỉ cho PATCH trả `405 Method Not Allowed` kèm `Allow: PATCH` cho `GET`.
 * Không dùng PATCH để thăm dò và không gửi `X-Workspace-Id` cho route toàn cục.
 * Input
 * Param: session — metadata phiên hiện hành (`contextId`, `csrfToken`).
 * Param: signal — tín hiệu hủy khi đổi scope hoặc phiên bị khóa.
 * Output: true khi GET trả 405 và Allow có đúng phương thức PATCH; chỉ đọc được dữ liệu không chứng minh khả năng ghi.
 * Errors: ném `WorkspaceApiError` khi gặp `401`/`409` hoặc thiếu metadata phiên, và `AbortError` khi caller hủy.
 */
export async function probeProfilePreferencesCapabilityApi(
  session: SessionMetadata,
  signal?: AbortSignal,
): Promise<boolean> {
  if (!isContractUuid(session.contextId) || !session.csrfToken) {
    throw new WorkspaceApiError('AUTH_CONTEXT_MISMATCH', 409);
  }

  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy thăm dò nếu máy chủ không phản hồi kịp thời. */
    () => controller.abort(),
    PROFILE_PREF_TIMEOUT_MS,
  );
  /** Chuyển tiếp hủy từ caller khi đổi workspace hoặc phiên bị khóa. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (signal) {
    if (signal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu thăm dò hồ sơ đã bị hủy.', 'AbortError');
    }
    signal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch('/api/v1/me/preferences', {
      method: 'GET',
      headers: {
        'X-Auth-Context-Id': session.contextId,
      },
      credentials: 'include',
      cache: 'no-store',
      signal: controller.signal,
    });
    if (response.status === 405) {
      return response.headers.get('Allow')?.split(',').some(
        /** So khớp cả tên phương thức để không nhận nhầm phương thức như X-PATCH. */
        (method) => method.trim().toUpperCase() === 'PATCH',
      ) ?? false;
    }
    if ([401, 409].includes(response.status)) {
      let errorBody: unknown;
      try {
        errorBody = await response.json();
      } catch {
        throw new WorkspaceApiError(
          response.status === 409 ? 'AUTH_CONTEXT_MISMATCH' : 'SESSION_EXPIRED',
          response.status,
        );
      }
      throw parseErrorEnvelope(response.status, errorBody);
    }
    return false;
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') {
      if (signal?.aborted) throw error;
      return false;
    }
    if (error instanceof WorkspaceApiError) throw error;
    return false;
  } finally {
    window.clearTimeout(timeoutId);
    signal?.removeEventListener('abort', forwardAbort);
  }
}
