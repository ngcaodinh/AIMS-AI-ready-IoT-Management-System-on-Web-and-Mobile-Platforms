import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  isValidIdempotencyKey,
  parseCommandDtoJsonText,
  type AcknowledgeUnknownInput,
  type CommandDto,
  type CommandRequestInput,
} from './commandContract.ts';

export interface CommandRequestContext {
  workspaceId: string;
  session: SessionMetadata;
}

/**
 * Gửi lệnh `SET_VALUE` tới thiết bị (`POST /api/v1/devices/{id}/commands`) kèm `Idempotency-Key` bắt buộc.
 * HTTP 202 chỉ xác nhận admission và xếp lịch gửi; tuyệt đối không suy diễn đã tác động vật lý.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: deviceId — UUID thiết bị đích.
 * Param: payload — yêu cầu `SET_VALUE` đã kiểm kiểu/biên theo stream pin.
 * Param: idempotencyKey — khóa ASCII 16–128 ký tự cho đúng một ý định điều khiển.
 * Param: signal — tín hiệu hủy khi chuyển workspace.
 * Output: `CommandDto` snapshot (202 khi tạo mới hoặc replay 24h cùng key/body).
 * Errors: 409 (`DEVICE_OFFLINE`/`DEVICE_MAINTENANCE`/`DEVICE_BUSY`/`CLOCK_UNSYNCED`/`IDEMPOTENCY_CONFLICT`), 422 `COMMAND_INVALID`, 404.
 */
export async function submitDeviceCommandApi(
  ctx: CommandRequestContext,
  deviceId: string,
  payload: CommandRequestInput,
  idempotencyKey: string,
  signal?: AbortSignal,
): Promise<CommandDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  if (!isValidIdempotencyKey(idempotencyKey)) {
    throw new WorkspaceApiError('IDEMPOTENCY_KEY_INVALID', 400);
  }
  const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/commands`, {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    idempotencyKey,
    body: payload,
    parseResponseText: parseCommandDtoJsonText,
    signal,
  });
  return body as CommandDto;
}

/**
 * Tra cứu chỉ đọc ý định lệnh theo `Idempotency-Key` (`GET /api/v1/devices/{id}/commands/lookup`)
 * sau khi rớt mạng hoặc mất response 202. Không bao giờ tạo lệnh mới; `404 COMMAND_INTENT_NOT_FOUND` vẫn là chưa kết luận.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: deviceId — UUID thiết bị đích.
 * Param: idempotencyKey — khóa của ý định gốc đang đối soát.
 * Param: signal — tín hiệu hủy khi đổi ngữ cảnh workspace.
 * Output: `CommandDto` hiện tại nếu đã admit, hoặc `null` khi server trả `404 COMMAND_INTENT_NOT_FOUND`.
 */
export async function lookupDeviceCommandApi(
  ctx: CommandRequestContext,
  deviceId: string,
  idempotencyKey: string,
  signal?: AbortSignal,
): Promise<CommandDto | null> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  if (!isValidIdempotencyKey(idempotencyKey)) {
    throw new WorkspaceApiError('IDEMPOTENCY_KEY_INVALID', 400);
  }
  try {
    const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/commands/lookup`, {
      method: 'GET',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      idempotencyKey,
      parseResponseText: parseCommandDtoJsonText,
      signal,
    });
    return body as CommandDto;
  } catch (error) {
    if (error instanceof WorkspaceApiError && error.status === 404 && error.code === 'COMMAND_INTENT_NOT_FOUND') {
      return null;
    }
    throw error;
  }
}

/**
 * Đọc chi tiết hiện tại của một lệnh (`GET /api/v1/commands/{id}`) theo phạm vi workspace và quyền hiện hành.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: commandId — UUID của lệnh cần đồng bộ.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc đóng màn hình.
 * Output: `CommandDto` hiện hành trên server.
 */
export async function getCommandApi(
  ctx: CommandRequestContext,
  commandId: string,
  signal?: AbortSignal,
): Promise<CommandDto> {
  if (!isContractUuid(commandId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/commands/${encodeURIComponent(commandId)}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    parseResponseText: parseCommandDtoJsonText,
    signal,
  });
  return body as CommandDto;
}

/**
 * Xác nhận đối soát cho lệnh đang `TIMED_OUT`/`UNKNOWN` (`POST /api/v1/commands/{id}/acknowledge-unknown`)
 * với `If-Match` revision và `Idempotency-Key`. Outcome vẫn giữ `UNKNOWN` và không tự tiếp tục rule cũ.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: commandId — UUID lệnh `TIMED_OUT/UNKNOWN`.
 * Param: ifMatchRevision — revision hiện tại của lệnh để chống ghi đè cạnh tranh (412/428).
 * Param: idempotencyKey — khóa idempotency ASCII 16–128 ký tự cho thao tác ACK này.
 * Param: payload — lý do đối soát và giá trị quan sát thủ công (tùy chọn).
 * Param: signal — tín hiệu hủy khi đổi ngữ cảnh.
 * Output: `CommandDto` đã cập nhật `resolutionStatus` (`ACKNOWLEDGED_UNKNOWN`) và `manualObservation`.
 */
export async function acknowledgeUnknownCommandApi(
  ctx: CommandRequestContext,
  commandId: string,
  ifMatchRevision: number,
  idempotencyKey: string,
  payload: AcknowledgeUnknownInput,
  signal?: AbortSignal,
): Promise<CommandDto> {
  if (!isContractUuid(commandId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  if (!isValidIdempotencyKey(idempotencyKey)) {
    throw new WorkspaceApiError('IDEMPOTENCY_KEY_INVALID', 400);
  }
  const { body } = await workspaceRequest(`/commands/${encodeURIComponent(commandId)}/acknowledge-unknown`, {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    ifMatchRevision,
    idempotencyKey,
    body: payload,
    parseResponseText: parseCommandDtoJsonText,
    signal,
  });
  return body as CommandDto;
}
