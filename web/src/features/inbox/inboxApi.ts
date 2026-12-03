import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  parseEventMutationDto,
  parseEventsPageDto,
  parseNotificationDto,
  parseNotificationsPageDto,
  validateEventResolveReason,
  type EventMutationDto,
  type EventsPageDto,
  type NotificationDto,
  type NotificationsPageDto,
} from './inboxContract.ts';

export interface ListInboxRequest {
  workspaceId: string;
  session: SessionMetadata;
  currentUserId?: string;
  cursor?: string;
  limit?: number;
  signal?: AbortSignal;
}

export interface NotificationActionRequest {
  workspaceId: string;
  session: SessionMetadata;
  notificationId: string;
  currentUserId?: string;
  signal?: AbortSignal;
}

export interface EventAckRequest {
  workspaceId: string;
  session: SessionMetadata;
  eventId: string;
  signal?: AbortSignal;
}

export interface EventResolveRequest {
  workspaceId: string;
  session: SessionMetadata;
  eventId: string;
  reason: string;
  signal?: AbortSignal;
}

/**
 * Chuẩn hóa 404/405 trên các route danh sách (`/notifications`, `/events`) thành `ENDPOINT_UNAVAILABLE`
 * khi backend FEAT-TN-037/038 chưa được gắn, đồng thời không che giấu 404 hợp lệ trên từng ID cụ thể.
 * Input
 * Param: error — ngoại lệ từ `workspaceRequest`.
 * Errors: ném `ENDPOINT_UNAVAILABLE` cho 404/405 trên route list, hoặc giữ nguyên lỗi gốc.
 */
function rethrowListBlockedCheck(error: unknown): never {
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
 * Tải danh sách hộp thư cá nhân của chính chủ qua `GET /api/v1/notifications` trong phạm vi workspace hiện hành.
 * Input
 * Param: request — `workspaceId`, `session`, `currentUserId` tùy chọn và tham số phân trang.
 * Output: `NotificationsPageDto` chỉ chứa thông báo của chính chủ.
 * Errors: ném `WorkspaceApiError` cho 401/403/400 `CURSOR_INVALID`/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function listNotificationsApi(request: ListInboxRequest): Promise<NotificationsPageDto> {
  const params = new URLSearchParams();
  if (request.cursor) params.set('cursor', request.cursor);
  if (request.limit !== undefined) params.set('limit', String(request.limit));
  const query = params.toString();
  try {
    const { body } = await workspaceRequest(query ? `/notifications?${query}` : '/notifications', {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseNotificationsPageDto(body, request.workspaceId, request.currentUserId);
  } catch (error) {
    rethrowListBlockedCheck(error);
  }
}

/**
 * Đánh dấu đã đọc một thông báo cá nhân qua `POST /api/v1/notifications/{id}/read` (body rỗng, không gửi `readAt`/`userId`).
 * Hành động này hoàn toàn tách biệt với Event ACK/Resolve và chỉ giữ mốc `readAt` đầu tiên trên server.
 * Input
 * Param: request — `workspaceId`, `session`, `notificationId` và `currentUserId`.
 * Output: `NotificationDto` với `readAt` đồng bộ từ server.
 * Errors: ném `WorkspaceApiError` cho 404 (thông báo của người khác hoặc không tồn tại), 401/403/409/503.
 */
export async function markNotificationReadApi(
  request: NotificationActionRequest,
): Promise<NotificationDto> {
  if (!isContractUuid(request.notificationId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(
    `/notifications/${encodeURIComponent(request.notificationId)}/read`,
    {
      method: 'POST',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    },
  );
  return parseNotificationDto(body, request.workspaceId, request.currentUserId);
}

/**
 * Tải danh sách sự kiện cảnh báo theo quyền tài nguyên trong workspace qua `GET /api/v1/events`.
 * Input
 * Param: request — `workspaceId`, `session` và phân trang.
 * Output: `EventsPageDto` đã xác thực scope workspace.
 * Errors: ném `WorkspaceApiError` cho 401/403/400/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function listEventsApi(request: ListInboxRequest): Promise<EventsPageDto> {
  const params = new URLSearchParams();
  if (request.cursor) params.set('cursor', request.cursor);
  if (request.limit !== undefined) params.set('limit', String(request.limit));
  const query = params.toString();
  try {
    const { body } = await workspaceRequest(query ? `/events?${query}` : '/events', {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseEventsPageDto(body, request.workspaceId);
  } catch (error) {
    rethrowListBlockedCheck(error);
  }
}

/**
 * Xác nhận đã tiếp nhận sự kiện qua `POST /api/v1/events/{id}/ack` (tách biệt với `Notification.readAt` và không tự clear threshold).
 * Input
 * Param: request — `workspaceId`, `session`, `eventId`.
 * Output: `EventMutationDto` chứa `state`, `acknowledgedAt`, `acknowledgedBy` và cờ `idempotent`.
 */
export async function ackEventApi(request: EventAckRequest): Promise<EventMutationDto> {
  if (!isContractUuid(request.eventId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/events/${encodeURIComponent(request.eventId)}/ack`, {
    method: 'POST',
    workspaceId: request.workspaceId,
    session: request.session,
    signal: request.signal,
  });
  return parseEventMutationDto(body, request.eventId);
}

/**
 * Đóng sự kiện thủ công qua `POST /api/v1/events/{id}/resolve` kèm `reason` bắt buộc (1–500 Unicode code points).
 * Input
 * Param: request — `workspaceId`, `session`, `eventId` và `reason`.
 * Output: `EventMutationDto` giữ nguyên `resolutionReason` đầu tiên khi retry idempotent.
 */
export async function resolveEventApi(request: EventResolveRequest): Promise<EventMutationDto> {
  if (!isContractUuid(request.eventId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const normalizedReason = validateEventResolveReason(request.reason);
  const { body } = await workspaceRequest(`/events/${encodeURIComponent(request.eventId)}/resolve`, {
    method: 'POST',
    workspaceId: request.workspaceId,
    session: request.session,
    body: { reason: normalizedReason },
    signal: request.signal,
  });
  return parseEventMutationDto(body, request.eventId);
}
