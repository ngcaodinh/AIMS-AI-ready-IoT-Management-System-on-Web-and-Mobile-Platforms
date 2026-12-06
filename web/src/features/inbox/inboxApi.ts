import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  parseEventDto,
  parseEventMutationDto,
  parseEventsPageDto,
  parseNotificationDto,
  parseNotificationsPageDto,
  validateEventResolveReason,
  validateInboxQueryFilters,
  type EventDto,
  type EventMutationDto,
  type EventsPageDto,
  type InboxQueryFilters,
  type NotificationDto,
  type NotificationsPageDto,
} from './inboxContract.ts';

export interface ListInboxRequest extends InboxQueryFilters {
  workspaceId: string;
  session: SessionMetadata;
  currentUserId?: string;
  signal?: AbortSignal;
}

export interface EventDetailRequest {
  workspaceId: string;
  session: SessionMetadata;
  eventId: string;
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
 * Chuẩn hóa 404 thân rỗng (Axum route chưa mount -> `PROTOCOL_ERROR`) hoặc 405 trên detail/mutation thành `ENDPOINT_UNAVAILABLE`,
 * nhưng giữ nguyên 404 nghiệp vụ có JSON body chuẩn (`RESOURCE_NOT_FOUND`, `EVENT_NOT_FOUND`).
 * Input
 * Param: error — ngoại lệ từ `workspaceRequest`.
 * Errors: ném `ENDPOINT_UNAVAILABLE` nếu route chưa mount, hoặc giữ nguyên lỗi gốc.
 */
function rethrowUnmountedRouteCheck(error: unknown): never {
  if (error instanceof WorkspaceApiError) {
    if (error.status === 405 || (error.status === 404 && error.code === 'PROTOCOL_ERROR')) {
      throw new WorkspaceApiError('ENDPOINT_UNAVAILABLE', error.status, [], error.correlationId);
    }
  }
  throw error;
}

/**
 * Tải danh sách hộp thư cá nhân của chính chủ qua `GET /api/v1/notifications` trong phạm vi workspace hiện hành.
 * Input
 * Param: request — `workspaceId`, `session`, `currentUserId` tùy chọn và bộ lọc thời gian/phân trang.
 * Output: `NotificationsPageDto` chỉ chứa thông báo của chính chủ.
 * Errors: ném `WorkspaceApiError` cho 401/403/400 `CURSOR_INVALID`/422/503 hoặc `ENDPOINT_UNAVAILABLE`.
 */
export async function listNotificationsApi(request: ListInboxRequest): Promise<NotificationsPageDto> {
  validateInboxQueryFilters(request);
  const params = new URLSearchParams();
  if (request.from) params.set('from', request.from);
  if (request.to) params.set('to', request.to);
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
 * Đọc chi tiết một thông báo cá nhân (`GET /api/v1/notifications/{id}`) để xác minh quyền nhận và trạng thái `readAt`/`pushTestStatus`
 * trước khi mở đích điều hướng (`FEAT-TN-047`, không tự động đánh dấu đã đọc chỉ vì gọi GET).
 * Input
 * Param: request — `workspaceId`, `session`, `notificationId` và `currentUserId`.
 * Output: `NotificationDto` thuộc chính chủ trong workspace hiện tại.
 * Errors: 404 `RESOURCE_NOT_FOUND` nếu thông báo không tồn tại, thuộc người khác hoặc target đã bị thu hồi quyền.
 */
export async function getNotificationDetailApi(
  request: NotificationActionRequest,
): Promise<NotificationDto> {
  if (!isContractUuid(request.notificationId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const canonicalId = request.notificationId.toLowerCase();
  try {
    const { body } = await workspaceRequest(`/notifications/${encodeURIComponent(canonicalId)}`, {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseNotificationDto(body, request.workspaceId, request.currentUserId);
  } catch (error) {
    rethrowUnmountedRouteCheck(error);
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
  validateInboxQueryFilters(request);
  const params = new URLSearchParams();
  if (request.from) params.set('from', request.from);
  if (request.to) params.set('to', request.to);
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
 * Đọc chi tiết một sự kiện đơn lẻ trong workspace (`GET /api/v1/events/{id}`) theo cùng chính sách quyền nguồn
 * của `GET /events` (`FEAT-TN-047` mở đích EVENT, trả 404 khi bị ẩn/thu hồi quyền).
 * Input
 * Param: request — `workspaceId`, `session`, `eventId`.
 * Output: `EventDto` đầy đủ đã kiểm scope workspace.
 */
export async function getEventDetailApi(request: EventDetailRequest): Promise<EventDto> {
  if (!isContractUuid(request.eventId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const canonicalId = request.eventId.toLowerCase();
  try {
    const { body } = await workspaceRequest(`/events/${encodeURIComponent(canonicalId)}`, {
      method: 'GET',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseEventDto(body, request.workspaceId);
  } catch (error) {
    rethrowUnmountedRouteCheck(error);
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
  try {
    const { body } = await workspaceRequest(`/events/${encodeURIComponent(request.eventId)}/ack`, {
      method: 'POST',
      workspaceId: request.workspaceId,
      session: request.session,
      signal: request.signal,
    });
    return parseEventMutationDto(body, request.eventId);
  } catch (error) {
    rethrowUnmountedRouteCheck(error);
  }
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
  try {
    const { body } = await workspaceRequest(`/events/${encodeURIComponent(request.eventId)}/resolve`, {
      method: 'POST',
      workspaceId: request.workspaceId,
      session: request.session,
      body: { reason: normalizedReason },
      signal: request.signal,
    });
    return parseEventMutationDto(body, request.eventId);
  } catch (error) {
    rethrowUnmountedRouteCheck(error);
  }
}
