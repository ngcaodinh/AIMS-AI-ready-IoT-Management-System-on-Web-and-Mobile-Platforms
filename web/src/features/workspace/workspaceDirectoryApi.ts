import {
  isContractUuid,
  parseErrorEnvelope,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  parseWorkspaceDetailDto,
  type WorkspaceDetailDto,
} from './workspaceContract.ts';

export interface WorkspaceDetailRequest {
  contextId: string;
  workspaceId: string;
  verifyWorkspaceHeader?: boolean;
  signal?: AbortSignal;
}

// Thời hạn chờ tối đa (ms) khi đọc chi tiết workspace; tránh treo UI khi mất mạng.
const WORKSPACE_DETAIL_TIMEOUT_MS = 15_000;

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

  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy lời gọi nếu server không phản hồi trong hạn mức UX hữu hạn. */
    () => controller.abort(),
    WORKSPACE_DETAIL_TIMEOUT_MS,
  );
  /** Chuyển tiếp hủy từ caller khi người dùng chuyển workspace hoặc unmount view. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (request.signal) {
    if (request.signal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu chi tiết workspace đã bị hủy.', 'AbortError');
    }
    request.signal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch(
      `/api/v1/workspaces/${encodeURIComponent(request.workspaceId)}`,
      {
        method: 'GET',
        headers,
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      },
    );
    if (!response.ok) {
      let errorBody: unknown;
      try {
        errorBody = await response.json();
      } catch {
        if (response.status >= 500) {
          throw new WorkspaceApiError('SERVICE_UNAVAILABLE', response.status);
        }
        throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
      }
      throw parseErrorEnvelope(response.status, errorBody);
    }

    let body: unknown;
    try {
      body = await response.json();
    } catch {
      throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
    }

    const detail = parseWorkspaceDetailDto(body);
    if (detail.id !== request.workspaceId) {
      throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
    }
    return detail;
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
