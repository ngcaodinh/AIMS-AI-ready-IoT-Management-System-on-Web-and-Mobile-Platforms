import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import type { LiveDeviceContext } from './deviceApi.ts';
import {
  parseDeviceDetailDto,
  parseDeviceDetailJsonText,
  type DeviceDetailDto,
} from './deviceDetailContract.ts';

/**
 * Đọc chi tiết thiết bị theo quyền trong workspace hiện hành (`GET /api/v1/devices/{id}`)
 * khớp OpenAPI `device-detail.v1.json`, gửi `X-Workspace-Id` + `X-Auth-Context-Id` và tắt hoàn toàn HTTP cache.
 * Input
 * Param: ctx — ngữ cảnh workspace (`workspaceId`) và metadata phiên trong RAM (`session`).
 * Param: deviceId — UUID của thiết bị cần đọc; chỉ là định danh, server kiểm quyền workspace trước owner/Admin.
 * Param: signal — tín hiệu hủy khi người dùng chuyển workspace hoặc rời màn hình.
 * Output: `DeviceDetailDto` gồm metadata thiết bị, `templateSnapshot` đã pin và `snapshotAt` của server.
 * Errors: ném `WorkspaceApiError` cho 400 (`VALIDATION_ERROR`/`WORKSPACE_REQUIRED`), 401/403/404 (`RESOURCE_NOT_FOUND`), 409/503 hoặc lỗi mạng.
 */
export async function getDeviceDetailApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  signal?: AbortSignal,
): Promise<DeviceDetailDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 400, [{ path: '/id', code: 'FORMAT' }]);
  }

  const canonicalDeviceId = deviceId.toLowerCase();
  const { body } = await workspaceRequest(
    `/devices/${encodeURIComponent(canonicalDeviceId)}`,
    {
      method: 'GET',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      // Giải mã trực tiếp trên text thô để giữ nguyên số ngoài float64 và chặn duplicate JSON keys.
      parseResponseText: parseDeviceDetailJsonText,
      signal,
    },
  );

  const detail = parseDeviceDetailDto(body);
  if (detail.workspaceId !== ctx.workspaceId || detail.id !== canonicalDeviceId) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return detail;
}

/**
 * Thăm dò read-only xem route `GET /api/v1/devices/{id}` (WB-06) có được mount và cho phép truy cập ở workspace hiện hành hay không.
 * Handler thật trả `400 VALIDATION_ERROR` ở `/id` cho segment không phải UUID (cả ADMIN và USER đều gọi được), còn route chưa mount trả `404`.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên hiện hành.
 * Param: signal — tín hiệu hủy khi đổi scope hoặc khi probe khác phát hiện lỗi phiên.
 * Output: true khi route `GET /devices/{id}` khả dụng, false khi route không khả dụng (`404`/`405`/`503`/mạng).
 * Errors: ném lại `WorkspaceApiError` cho lỗi phiên/bối cảnh (`401`/`409`) hoặc `AbortError` khi bị hủy.
 */
export async function probeDeviceDetailCapabilityApi(
  ctx: LiveDeviceContext,
  signal?: AbortSignal,
): Promise<boolean> {
  try {
    await workspaceRequest('/devices/runtime-availability-probe', {
      method: 'GET',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      signal,
    });
    return true;
  } catch (error) {
    if (error instanceof WorkspaceApiError) {
      if (error.status === 400 && error.code === 'VALIDATION_ERROR') {
        return true;
      }
      if (
        error.status === 404
        || error.status === 405
        || error.status >= 500
        || error.code === 'NETWORK_ERROR'
      ) {
        return false;
      }
    }
    throw error;
  }
}
