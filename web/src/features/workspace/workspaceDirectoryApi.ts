import {
  isContractUuid,
  MAX_REST_BODY_BYTES,
  parseErrorEnvelope,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildCreateWorkspacePayload,
  parseWorkspaceDetailDto,
  WORKSPACE_IDEMPOTENCY_KEY_PATTERN,
  type CreateWorkspaceInput,
  type WorkspaceDetailDto,
} from './workspaceContract.ts';

export interface WorkspaceDetailRequest {
  contextId: string;
  workspaceId: string;
  verifyWorkspaceHeader?: boolean;
  signal?: AbortSignal;
}

export interface CreateWorkspaceRequest {
  contextId: string;
  csrfToken: string;
  idempotencyKey: string;
  input: CreateWorkspaceInput;
  signal?: AbortSignal;
}

// Thời hạn chờ tối đa (ms) khi gọi API workspace 065; tránh treo UI khi mất mạng.
const WORKSPACE_DIRECTORY_TIMEOUT_MS = 15_000;

/**
 * Thực thi `fetch` với timeout hữu hạn và chuyển tiếp `AbortSignal`, đọc lỗi JSON chuẩn hoặc phân biệt route chưa gắn.
 * Input
 * Param: url — đường dẫn API tương đối.
 * Param: init — cấu hình RequestInit không gồm signal.
 * Param: externalSignal — tín hiệu hủy từ caller nếu có.
 * Output: `{ status, body }` đã parse JSON an toàn.
 * Errors: ném `WorkspaceApiError` cho 4xx/5xx/mạng/protocol hoặc `DOMException('AbortError')` khi caller chủ động hủy.
 */
async function fetchWorkspaceDirectoryJson(
  url: string,
  init: Omit<RequestInit, 'signal'>,
  externalSignal?: AbortSignal,
): Promise<{ status: number; body: unknown }> {
  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy lời gọi nếu server không phản hồi trong hạn mức UX hữu hạn. */
    () => controller.abort(),
    WORKSPACE_DIRECTORY_TIMEOUT_MS,
  );
  /** Chuyển tiếp hủy từ caller khi người dùng chuyển workspace hoặc unmount view. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (externalSignal) {
    if (externalSignal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu workspace đã bị hủy.', 'AbortError');
    }
    externalSignal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch(url, {
      ...init,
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
      throw parseErrorEnvelope(response.status, errorBody);
    }

    // Đọc stream ngoài khối parse để kết nối đứt sau header 201 vẫn là lỗi transport.
    const responseText = await response.text();
    let body: unknown;
    try {
      body = JSON.parse(responseText);
    } catch {
      throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
    }
    return { status: response.status, body };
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
 * Đọc chi tiết workspace hiện hành từ `GET /api/v1/workspaces/{id}` dùng hợp đồng thật trên `origin/dev`,
 * gửi `X-Auth-Context-Id` khớp phiên và tùy chọn gửi kèm `X-Workspace-Id` trùng `path.id` để kiểm tra đồng nhất.
 * Input
 * Param: request — `contextId` phiên đã xác nhận, `workspaceId` UUID mục tiêu và tín hiệu hủy.
 * Output: `WorkspaceDetailDto` với `authzVersion` và `membershipAuthzVersion` tách biệt.
 * Errors: ném `WorkspaceApiError` cho 401/403/404/409/503 hoặc `NETWORK_ERROR`/`PROTOCOL_ERROR`.
 */
export async function getWorkspaceDetailApi(
  request: WorkspaceDetailRequest,
): Promise<WorkspaceDetailDto> {
  if (!isContractUuid(request.contextId)) {
    throw new WorkspaceApiError('AUTH_CONTEXT_MISMATCH', 409);
  }
  if (!isContractUuid(request.workspaceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }

  const headers: Record<string, string> = {
    'X-Auth-Context-Id': request.contextId,
  };
  if (request.verifyWorkspaceHeader !== false) {
    headers['X-Workspace-Id'] = request.workspaceId;
  }

  const { status, body } = await fetchWorkspaceDirectoryJson(
    `/api/v1/workspaces/${encodeURIComponent(request.workspaceId)}`,
    { method: 'GET', headers },
    request.signal,
  );
  const detail = parseWorkspaceDetailDto(body);
  if (detail.id !== request.workspaceId) {
    throw new WorkspaceApiError('PROTOCOL_ERROR', status);
  }
  return detail;
}

/**
 * Tạo workspace mới qua `POST /api/v1/workspaces` (hợp đồng 065 / PR #26), gửi `X-Auth-Context-Id`, `X-CSRF-Token`
 * và `Idempotency-Key` bắt buộc mà không gắn `X-Workspace-Id` vì đây là route toàn cục trước khi chọn workspace.
 * Input
 * Param: request — phiên hiện hành (`contextId`, `csrfToken`), `idempotencyKey` và dữ liệu tạo workspace.
 * Output: `WorkspaceDetailDto` vừa được tạo (hoặc phát lại idempotent từ 201 Created).
 * Errors: ném `WorkspaceApiError` cho 401/403/404/409 (`WORKSPACE_LIMIT_EXCEEDED`, `IDEMPOTENCY_CONFLICT`, `AUTH_CONTEXT_MISMATCH`)/422/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function createWorkspaceApi(
  request: CreateWorkspaceRequest,
): Promise<WorkspaceDetailDto> {
  if (!isContractUuid(request.contextId)) {
    throw new WorkspaceApiError('AUTH_CONTEXT_MISMATCH', 409);
  }
  if (!request.csrfToken || request.csrfToken.trim().length === 0) {
    throw new WorkspaceApiError('CSRF_INVALID', 403);
  }
  if (!WORKSPACE_IDEMPOTENCY_KEY_PATTERN.test(request.idempotencyKey)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [
      { path: '/idempotencyKey', code: 'FORMAT' },
    ]);
  }

  const payload = buildCreateWorkspacePayload(request.input);
  const serialized = JSON.stringify(payload);
  if (new TextEncoder().encode(serialized).length > MAX_REST_BODY_BYTES) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [
      { path: '/description', code: 'LENGTH' },
    ]);
  }

  const { status, body } = await fetchWorkspaceDirectoryJson(
    '/api/v1/workspaces',
    {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Auth-Context-Id': request.contextId,
        'X-CSRF-Token': request.csrfToken,
        'Idempotency-Key': request.idempotencyKey,
      },
      body: serialized,
    },
    request.signal,
  );
  if (status !== 201) {
    throw new WorkspaceApiError('PROTOCOL_ERROR', status);
  }
  try {
    return parseWorkspaceDetailDto(body);
  } catch (error) {
    // Giữ 201 để phía gọi biết server có thể đã tạo workspace dù DTO không dùng được.
    if (error instanceof WorkspaceApiError) throw new WorkspaceApiError(error.code, status);
    throw error;
  }
}
