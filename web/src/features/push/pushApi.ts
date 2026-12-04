import type { SessionMetadata } from '../auth/api.ts';
import {
  isNonNegativeInt,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildPatchWorkspacePushPreferencePayload,
  parsePushDeliveriesPageDto,
  parseWorkspacePushPreferenceDto,
  validatePushDeliveriesQueryFilters,
  type PatchWorkspacePushPreferencePayload,
  type PushDeliveriesPageDto,
  type PushDeliveriesQueryFilters,
  type WorkspacePushPreferenceDto,
} from './pushContract.ts';

export interface GetWorkspacePushPreferenceRequest {
  workspaceId: string;
  session: SessionMetadata;
  signal?: AbortSignal;
}

export interface PatchWorkspacePushPreferenceRequest {
  workspaceId: string;
  session: SessionMetadata;
  ifMatchRevision: number;
  payload: PatchWorkspacePushPreferencePayload;
  signal?: AbortSignal;
}

export interface ListPushDeliveriesRequest {
  workspaceId: string;
  session: SessionMetadata;
  filters?: PushDeliveriesQueryFilters;
  signal?: AbortSignal;
}

/**
 * Chuẩn hóa lỗi 404/405 trên các endpoint singleton/list của FEAT-TN-048 thành `ENDPOINT_UNAVAILABLE`
 * khi backend chưa gắn route trên nhánh hiện tại (giữ nguyên lỗi auth/403/412/422 thật).
 * Input
 * Param: error — ngoại lệ từ `workspaceRequest`.
 * Output: không trả về nếu ném lại lỗi.
 * Errors: ném `WorkspaceApiError('ENDPOINT_UNAVAILABLE')` cho 404/405 trên route chưa mở, hoặc ném nguyên `error`.
 */
function rethrowWithBlockedRouteCheck(error: unknown): never {
  if (error instanceof WorkspaceApiError) {
    if (
      (error.status === 404 && (error.code === 'RESOURCE_NOT_FOUND' || error.code === 'PROTOCOL_ERROR'))
      || error.status === 405
    ) {
      throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', error.status, [], error.correlationId);
    }
  }
  throw error;
}

/**
 * Đọc cài đặt push cá nhân của người gọi trong phạm vi workspace hiện hành qua
 * `GET /api/v1/me/workspace-notification-preferences` (trả virtual `revision=0` nếu chưa từng lưu).
 * Input
 * Param: request — `workspaceId` hiện chọn, metadata phiên và tín hiệu hủy.
 * Output: `WorkspacePushPreferenceDto` đã kiểm chứng khớp đúng `workspaceId`.
 * Errors: ném `WorkspaceApiError` cho 401/403/409/503 hoặc `ENDPOINT_UNAVAILABLE` khi route chưa gắn.
 */
export async function getWorkspacePushPreferenceApi(
  request: GetWorkspacePushPreferenceRequest,
): Promise<WorkspacePushPreferenceDto> {
  try {
    const { body } = await workspaceRequest('/me/workspace-notification-preferences', {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseWorkspacePushPreferenceDto(body, request.workspaceId);
  } catch (error) {
    rethrowWithBlockedRouteCheck(error);
  }
}

/**
 * Cập nhật `pushEnabled` và/hoặc `minSeverity` cho đúng `(workspaceId, userId)` của chính chủ qua
 * `PATCH /api/v1/me/workspace-notification-preferences` với `If-Match` CAS (cho phép `If-Match: "0"` khi tạo lần đầu).
 * Input
 * Param: request — `workspaceId`, `session`, `ifMatchRevision` (>= 0) và payload hợp lệ.
 * Output: `WorkspacePushPreferenceDto` mới với revision tăng 1 và `effectiveAt` UTC từ server.
 * Errors: ném `WorkspaceApiError` cho 412/428/422/401/403/409/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function patchWorkspacePushPreferenceApi(
  request: PatchWorkspacePushPreferenceRequest,
): Promise<WorkspacePushPreferenceDto> {
  if (!isNonNegativeInt(request.ifMatchRevision)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/ifMatch', code: 'FORMAT' }]);
  }
  const validated = buildPatchWorkspacePushPreferencePayload(request.payload);

  // `workspaceRequest` yêu cầu `ifMatchRevision >= 1`; khi `ifMatchRevision === 0` (tạo mới row missing),
  // tự gắn header `If-Match: "0"` trực tiếp bằng fetch có cùng contract bảo vệ CSRF/AuthContext/timeout.
  if (request.ifMatchRevision >= 1) {
    try {
      const { body } = await workspaceRequest('/me/workspace-notification-preferences', {
        method: 'PATCH',
        workspaceId: request.workspaceId,
        session: request.session,
        ifMatchRevision: request.ifMatchRevision,
        body: validated,
        signal: request.signal,
      });
      return parseWorkspacePushPreferenceDto(body, request.workspaceId);
    } catch (error) {
      rethrowWithBlockedRouteCheck(error);
    }
  }

  return patchWorkspacePushPreferenceWithZeroRevision(request.workspaceId, request.session, validated, request.signal);
}

/**
 * Gửi `PATCH /api/v1/me/workspace-notification-preferences` với `If-Match: "0"` khi row preference chưa tồn tại trên server.
 * Input
 * Param: workspaceId — UUID workspace hiện hành.
 * Param: session — metadata phiên (`contextId`, `csrfToken`).
 * Param: validated — payload đã kiểm chuẩn schema đóng.
 * Param: externalSignal — tín hiệu hủy khi chuyển workspace hoặc unmount.
 * Output: `WorkspacePushPreferenceDto` vừa khởi tạo ở `revision = 1`.
 */
async function patchWorkspacePushPreferenceWithZeroRevision(
  workspaceId: string,
  session: SessionMetadata,
  validated: PatchWorkspacePushPreferencePayload,
  externalSignal?: AbortSignal,
): Promise<WorkspacePushPreferenceDto> {
  // Dùng AbortController cục bộ 15 giây giống `workspaceRequest` để tránh treo UI khi mất mạng.
  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy lời gọi nếu máy chủ không phản hồi kịp thời. */
    () => controller.abort(),
    15_000,
  );
  /** Chuyển tiếp tín hiệu hủy khi người dùng chuyển workspace A→B. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (externalSignal) {
    if (externalSignal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu cập nhật push preference đã bị hủy.', 'AbortError');
    }
    externalSignal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch('/api/v1/me/workspace-notification-preferences', {
      method: 'PATCH',
      headers: {
        'Content-Type': 'application/json',
        'X-Workspace-Id': workspaceId,
        'X-Auth-Context-Id': session.contextId,
        'X-CSRF-Token': session.csrfToken,
        'If-Match': '"0"',
      },
      body: JSON.stringify(validated),
      credentials: 'include',
      cache: 'no-store',
      signal: controller.signal,
    });
    if (!response.ok) {
      let errBody: unknown;
      try {
        errBody = await response.json();
      } catch {
        if (response.status >= 500) throw new WorkspaceApiError('SERVICE_UNAVAILABLE', response.status);
        if (response.status === 404 || response.status === 405) throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', response.status);
        throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
      }
      const code = typeof errBody === 'object' && errBody !== null && 'error' in errBody
        && typeof (errBody as { error?: { code?: unknown } }).error?.code === 'string'
        ? String((errBody as { error: { code: string } }).error.code)
        : 'PROTOCOL_ERROR';
      if ((response.status === 404 && code === 'RESOURCE_NOT_FOUND') || response.status === 405) {
        throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', response.status);
      }
      throw new WorkspaceApiError(code, response.status);
    }
    const body: unknown = await response.json();
    return parseWorkspacePushPreferenceDto(body, workspaceId);
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') {
      if (externalSignal?.aborted) throw error;
      throw new WorkspaceApiError('NETWORK_ERROR', 0);
    }
    if (error instanceof WorkspaceApiError) throw error;
    throw new WorkspaceApiError('NETWORK_ERROR', 0);
  } finally {
    window.clearTimeout(timeoutId);
    externalSignal?.removeEventListener('abort', forwardAbort);
  }
}

/**
 * Đọc danh sách trạng thái/attempt giao push đã redaction cho Admin workspace qua `GET /api/v1/push-deliveries`.
 * Tuyệt đối chỉ dành cho role ADMIN; UI không gọi hàm này khi role là USER.
 * Input
 * Param: request — `workspaceId`, `session`, bộ lọc hợp lệ và tín hiệu hủy.
 * Output: `PushDeliveriesPageDto` gồm các mục đã kiểm tra redaction và `nextCursor`.
 * Errors: ném `WorkspaceApiError` cho 403/400 `CURSOR_INVALID`/422/401/409/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function listPushDeliveriesApi(
  request: ListPushDeliveriesRequest,
): Promise<PushDeliveriesPageDto> {
  const filters = request.filters ?? {};
  validatePushDeliveriesQueryFilters(filters);

  const params = new URLSearchParams();
  if (filters.status) params.set('status', filters.status);
  if (filters.from) params.set('from', filters.from);
  if (filters.to) params.set('to', filters.to);
  if (filters.cursor) params.set('cursor', filters.cursor);
  if (filters.limit !== undefined) params.set('limit', String(filters.limit));

  const queryString = params.toString();
  const path = queryString ? `/push-deliveries?${queryString}` : '/push-deliveries';

  try {
    const { body } = await workspaceRequest(path, {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parsePushDeliveriesPageDto(body, request.workspaceId);
  } catch (error) {
    rethrowWithBlockedRouteCheck(error);
  }
}
