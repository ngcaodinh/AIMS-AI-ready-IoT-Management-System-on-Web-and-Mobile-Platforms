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
