import {
  PUSH_DELIVERY_STATUSES,
  PUSH_SEVERITIES,
  type PushDeliveryStatus,
  type PushMinSeverity,
} from '../push/pushContract.ts';
import {
  assertAllowedKeys,
  countCodePoints,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';

export type NotificationKind = 'EVENT' | 'PUSH_TEST';
export type NotificationTargetType = 'EVENT' | 'EXECUTION' | 'DEVICE' | 'NOTIFICATION';
export type EventLifecycleState = 'OPEN' | 'ACKNOWLEDGED' | 'RESOLVED';

export const INBOX_DEFAULT_LIMIT = 20;
export const INBOX_MAX_LIMIT = 100;

export interface InboxQueryFilters {
  from?: string;
  to?: string;
  cursor?: string;
  limit?: number;
}

/** Định danh đích điều hướng bất biến được gắn trên NotificationDTO (ADR-002 DEC-04 & FEAT-TN-047). */
export interface NotificationTargetDto {
  type: NotificationTargetType;
  id: string;
}

/** Trạng thái delivery của riêng một thông báo kiểm thử `PUSH_TEST` (chỉ hiển thị cho chính người gửi). */
export interface PushTestStatusDto {
  status: PushDeliveryStatus;
  reasonCode: string | null;
  attemptCount: number;
  updatedAt: string;
}

/** Bản ghi thông báo hộp thư cá nhân (FEAT-TN-037/038/047/048). */
export interface NotificationDto {
  schemaVersion: 1;
  notificationId: string;
  kind: NotificationKind;
  eventId: string | null;
  workspaceId: string;
  recipientId: string;
  text: string;
  target: NotificationTargetDto;
  createdAt: string;
  readAt: string | null;
  revision: number;
  updatedAt: string;
  pushTestStatus?: PushTestStatusDto;
}

/** Trang kết quả danh sách hộp thư cá nhân `GET /api/v1/notifications`. */
export interface NotificationsPageDto {
  items: NotificationDto[];
  nextCursor: string | null;
}

/** Bản ghi sự kiện cảnh báo trong phạm vi workspace `GET /api/v1/events`. */
export interface EventDto {
  schemaVersion: 1;
  eventType: string;
  workspaceId: string;
  eventId: string;
  episodeKey: string;
  payloadHash: string;
  severity: PushMinSeverity;
  state: EventLifecycleState;
  ruleId: string | null;
  deviceId: string | null;
  createdAt: string;
  acknowledgedAt: string | null;
  acknowledgedBy: string | null;
  resolvedAt: string | null;
  resolvedBy: string | null;
  resolutionReason: string | null;
  revision: number;
  updatedAt: string;
}

/** Trang kết quả danh sách sự kiện `GET /api/v1/events`. */
export interface EventsPageDto {
  items: EventDto[];
  nextCursor: string | null;
}

/** Kết quả mutation `POST /events/{id}/ack` hoặc `POST /events/{id}/resolve` (FEAT-TN-038 mục 8.2). */
export interface EventMutationDto {
  schemaVersion: 1;
  eventId: string;
  state: EventLifecycleState;
  acknowledgedAt: string | null;
  acknowledgedBy: string | null;
  resolvedAt: string | null;
  resolvedBy: string | null;
  resolutionReason: string | null;
  revision: number;
  updatedAt: string;
  correlationId: string;
  idempotent: boolean;
}

/** Mô tả năng lực Inbox/Event bị chặn khi backend FEAT-TN-037/038 hoặc 035 chưa mở route trên nhánh hiện hành. */
export interface BlockedInboxCapability {
  capability:
    | 'NOTIFICATIONS_INBOX'
    | 'WORKSPACE_EVENTS'
    | 'EVENT_ACK_MUTATION'
    | 'EVENT_RESOLVE_MUTATION'
    | 'EXECUTION_TARGET_READ';
  status: 'BLOCKED_DEPENDENCY';
  endpoint: string;
  dependencyRef: string;
  reason: string;
}

export const WB11_BLOCKED_CAPABILITIES: Record<
  'notifications' | 'events' | 'eventAck' | 'eventResolve' | 'executionTarget',
  BlockedInboxCapability
> = {
  notifications: {
    capability: 'NOTIFICATIONS_INBOX',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/notifications',
    dependencyRef: 'FEAT-TN-037/038 backend personal notification inbox endpoint',
    reason: 'Backend chưa mở /api/v1/notifications trên nhánh hiện tại; chưa thể tải hoặc đánh dấu đã đọc (readAt) hộp thư thật.',
  },
  events: {
    capability: 'WORKSPACE_EVENTS',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/events',
    dependencyRef: 'FEAT-TN-037/038 backend workspace events & ACK/resolve endpoint',
    reason: 'Backend chưa mở /api/v1/events trên nhánh hiện tại; chưa thể tải danh sách sự kiện hoặc gửi ACK/Resolve.',
  },
  eventAck: {
    capability: 'EVENT_ACK_MUTATION',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'POST /api/v1/events/{id}/ack',
    dependencyRef: 'FEAT-TN-038 event ACK mutation endpoint',
    reason: 'Backend chưa mở POST /api/v1/events/{id}/ack; giữ tách bạch Notification.readAt và chỉ đọc danh sách Event hiện có.',
  },
  eventResolve: {
    capability: 'EVENT_RESOLVE_MUTATION',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'POST /api/v1/events/{id}/resolve',
    dependencyRef: 'FEAT-TN-038 event resolve mutation endpoint',
    reason: 'Backend chưa mở POST /api/v1/events/{id}/resolve; đóng sự kiện thủ công đang chờ provider 038.',
  },
  executionTarget: {
    capability: 'EXECUTION_TARGET_READ',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/executions/{id}',
    dependencyRef: 'FEAT-TN-035/047 rule execution detail endpoint',
    reason: 'Backend chưa tích hợp route GET /api/v1/executions/{id} trên nhánh hiện tại; chưa thể mở chi tiết phiên chạy rule đích từ thông báo.',
  },
};

/**
 * Kiểm tra điều kiện hợp lệ của bộ lọc `GET /api/v1/notifications` và `GET /api/v1/events`
 * theo OpenAPI `batch3-workspace-reads.v1.json` (`from`/`to` UTC Z, `from < to`, `limit` 1–100).
 * Input
 * Param: filters — tham số lọc khoảng thời gian, cursor và kích thước trang.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR' | 'QUERY_TOO_LARGE', 422)` khi đầu vào sai chuẩn.
 */
export function validateInboxQueryFilters(filters: InboxQueryFilters): void {
  if (filters.from !== undefined && !isUtcTimestamp(filters.from)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/from', code: 'FORMAT' }]);
  }
  if (filters.to !== undefined && !isUtcTimestamp(filters.to)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'FORMAT' }]);
  }
  if (filters.from && filters.to && Date.parse(filters.from) >= Date.parse(filters.to)) {
    throw new WorkspaceApiError('QUERY_TOO_LARGE', 422, [{ path: '/from', code: 'RANGE' }]);
  }
  if (filters.limit !== undefined) {
    if (!Number.isInteger(filters.limit) || filters.limit < 1 || filters.limit > INBOX_MAX_LIMIT) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/limit', code: 'FORMAT' }]);
    }
  }
}

// Giới hạn tối đa 500 Unicode code points cho lý do đóng sự kiện (FEAT-TN-038 mục 8.2).
export const EVENT_RESOLVE_REASON_MAX_CODE_POINTS = 500;

const PAGE_KEYS = new Set<string>(['items', 'nextCursor']);
const NOTIFICATION_KEYS = new Set<string>([
  'schemaVersion',
  'notificationId',
  'kind',
  'eventId',
  'workspaceId',
  'recipientId',
  'text',
  'target',
  'createdAt',
  'readAt',
  'revision',
  'updatedAt',
  'pushTestStatus',
]);
const TARGET_KEYS = new Set<string>(['type', 'id']);
const PUSH_TEST_STATUS_KEYS = new Set<string>(['status', 'reasonCode', 'attemptCount', 'updatedAt']);
const EVENT_KEYS = new Set<string>([
  'schemaVersion',
  'eventType',
  'workspaceId',
  'eventId',
  'episodeKey',
  'payloadHash',
  'severity',
  'state',
  'ruleId',
  'deviceId',
  'createdAt',
  'acknowledgedAt',
  'acknowledgedBy',
  'resolvedAt',
  'resolvedBy',
  'resolutionReason',
  'revision',
  'updatedAt',
]);
const EVENT_MUTATION_KEYS = new Set<string>([
  'schemaVersion',
  'eventId',
  'state',
  'acknowledgedAt',
  'acknowledgedBy',
  'resolvedAt',
  'resolvedBy',
  'resolutionReason',
  'revision',
  'updatedAt',
  'correlationId',
  'idempotent',
]);
const EVENT_TARGET_TYPES = new Set<string>(['EVENT', 'EXECUTION', 'DEVICE']);
const EVENT_STATES = new Set<string>(['OPEN', 'ACKNOWLEDGED', 'RESOLVED']);

/**
 * Chuẩn hóa NFC + trim và kiểm tra lý do đóng sự kiện `POST /events/{id}/resolve` (1–500 Unicode code points).
 * Input
 * Param: rawReason — chuỗi lý do người dùng nhập.
 * Output: chuỗi đã NFC + trim hợp lệ.
 * Errors: ném `WorkspaceApiError('EVENT_REASON_INVALID', 422)` khi rỗng hoặc vượt 500 code points.
 */
export function validateEventResolveReason(rawReason: unknown): string {
  if (typeof rawReason !== 'string') {
    throw new WorkspaceApiError('EVENT_REASON_INVALID', 422, [{ path: '/reason', code: 'TYPE' }]);
  }
  const normalized = rawReason.normalize('NFC').trim();
  const len = countCodePoints(normalized);
  if (len < 1 || len > EVENT_RESOLVE_REASON_MAX_CODE_POINTS) {
    throw new WorkspaceApiError('EVENT_REASON_INVALID', 422, [
      { path: '/reason', code: len === 0 ? 'REQUIRED' : 'LENGTH' },
    ]);
  }
  return normalized;
}

/**
 * Parse `NotificationDTO` theo contract union `EVENT | PUSH_TEST` (ADR-002 DEC-04).
 * Fail-closed khi `kind=EVENT` thiếu `eventId`, khi `kind=PUSH_TEST` có `eventId` khác null hoặc sai target tự tham chiếu,
 * hoặc khi `workspaceId`/`recipientId` lệch scope hiện hành.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Param: expectedRecipientId — UUID user hiện hành (nếu có) để chống lộ inbox của người khác.
 * Output: `NotificationDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vi phạm union invariant hoặc sai scope.
 */
export function parseNotificationDto(
  raw: unknown,
  expectedWorkspaceId: string,
  expectedRecipientId?: string,
): NotificationDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, NOTIFICATION_KEYS);

  if (
    raw.schemaVersion !== 1
    || !isContractUuid(raw.notificationId)
    || (raw.kind !== 'EVENT' && raw.kind !== 'PUSH_TEST')
    || !isContractUuid(raw.workspaceId)
    || raw.workspaceId !== expectedWorkspaceId
    || !isContractUuid(raw.recipientId)
    || (expectedRecipientId && raw.recipientId !== expectedRecipientId)
    || typeof raw.text !== 'string'
    || !isJsonRecord(raw.target)
    || !isUtcTimestamp(raw.createdAt)
    || !(raw.readAt === null || isUtcTimestamp(raw.readAt))
    || !isPositiveInt(raw.revision)
    || !isUtcTimestamp(raw.updatedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  assertAllowedKeys(raw.target, TARGET_KEYS);
  if (typeof raw.target.type !== 'string' || !isContractUuid(raw.target.id)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.kind === 'EVENT') {
    if (!isContractUuid(raw.eventId) || !EVENT_TARGET_TYPES.has(raw.target.type) || raw.pushTestStatus !== undefined) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else {
    // PUSH_TEST bắt buộc eventId=null và target trỏ chính notificationId để không tạo Event giả hoặc giả route EVENT.
    if (raw.eventId !== null || raw.target.type !== 'NOTIFICATION' || raw.target.id !== raw.notificationId) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  }

  let pushTestStatus: PushTestStatusDto | undefined;
  if (raw.pushTestStatus !== undefined) {
    if (!isJsonRecord(raw.pushTestStatus)) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    assertAllowedKeys(raw.pushTestStatus, PUSH_TEST_STATUS_KEYS);
    if (
      typeof raw.pushTestStatus.status !== 'string'
      || !PUSH_DELIVERY_STATUSES.includes(raw.pushTestStatus.status as PushDeliveryStatus)
      || !(raw.pushTestStatus.reasonCode === undefined || raw.pushTestStatus.reasonCode === null || typeof raw.pushTestStatus.reasonCode === 'string')
      || !isNonNegativeInt(raw.pushTestStatus.attemptCount)
      || raw.pushTestStatus.attemptCount > 4
      || !isUtcTimestamp(raw.pushTestStatus.updatedAt)
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    pushTestStatus = {
      status: raw.pushTestStatus.status as PushDeliveryStatus,
      reasonCode: raw.pushTestStatus.reasonCode ?? null,
      attemptCount: raw.pushTestStatus.attemptCount,
      updatedAt: raw.pushTestStatus.updatedAt,
    };
  }

  return {
    schemaVersion: 1,
    notificationId: raw.notificationId,
    kind: raw.kind,
    eventId: raw.eventId,
    workspaceId: raw.workspaceId,
    recipientId: raw.recipientId,
    text: raw.text,
    target: {
      type: raw.target.type as NotificationTargetType,
      id: raw.target.id,
    },
    createdAt: raw.createdAt,
    readAt: raw.readAt,
    revision: raw.revision,
    updatedAt: raw.updatedAt,
    ...(pushTestStatus ? { pushTestStatus } : {}),
  };
}

/**
 * Parse trang danh sách `GET /api/v1/notifications`.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Param: expectedRecipientId — UUID người dùng hiện hành.
 * Output: `NotificationsPageDto` hợp lệ.
 */
export function parseNotificationsPageDto(
  raw: unknown,
  expectedWorkspaceId: string,
  expectedRecipientId?: string,
): NotificationsPageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PAGE_KEYS);
  if (!Array.isArray(raw.items) || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(
      /** Kiểm tra union invariant và scope workspace/recipient trên từng notification. */
      (item) => parseNotificationDto(item, expectedWorkspaceId, expectedRecipientId),
    ),
    nextCursor: raw.nextCursor,
  };
}

/**
 * Parse `EventDTO` trong phạm vi workspace hiện hành (FEAT-TN-037 mục 8.3).
 * Input
 * Param: raw — JSON object chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Output: `EventDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai kiểu, severity không hợp lệ hoặc lệch workspace.
 */
export function parseEventDto(raw: unknown, expectedWorkspaceId: string): EventDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, EVENT_KEYS);

  if (
    raw.schemaVersion !== 1
    || typeof raw.eventType !== 'string'
    || raw.eventType.length === 0
    || !isContractUuid(raw.workspaceId)
    || raw.workspaceId !== expectedWorkspaceId
    || !isContractUuid(raw.eventId)
    || typeof raw.episodeKey !== 'string'
    || raw.episodeKey.length === 0
    || typeof raw.payloadHash !== 'string'
    || raw.payloadHash.length === 0
    || typeof raw.severity !== 'string'
    || !PUSH_SEVERITIES.includes(raw.severity as PushMinSeverity)
    || typeof raw.state !== 'string'
    || !EVENT_STATES.has(raw.state)
    || !(raw.ruleId === undefined || raw.ruleId === null || isContractUuid(raw.ruleId))
    || !(raw.deviceId === undefined || raw.deviceId === null || isContractUuid(raw.deviceId))
    || !isUtcTimestamp(raw.createdAt)
    || !(raw.acknowledgedAt === undefined || raw.acknowledgedAt === null || isUtcTimestamp(raw.acknowledgedAt))
    || !(raw.acknowledgedBy === undefined || raw.acknowledgedBy === null || isContractUuid(raw.acknowledgedBy))
    || !(raw.resolvedAt === undefined || raw.resolvedAt === null || isUtcTimestamp(raw.resolvedAt))
    || !(raw.resolvedBy === undefined || raw.resolvedBy === null || isContractUuid(raw.resolvedBy))
    || !(raw.resolutionReason === undefined || raw.resolutionReason === null || typeof raw.resolutionReason === 'string')
    || !isPositiveInt(raw.revision)
    || !isUtcTimestamp(raw.updatedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    schemaVersion: 1,
    eventType: raw.eventType,
    workspaceId: raw.workspaceId,
    eventId: raw.eventId,
    episodeKey: raw.episodeKey,
    payloadHash: raw.payloadHash,
    severity: raw.severity as PushMinSeverity,
    state: raw.state as EventLifecycleState,
    ruleId: raw.ruleId ?? null,
    deviceId: raw.deviceId ?? null,
    createdAt: raw.createdAt,
    acknowledgedAt: raw.acknowledgedAt ?? null,
    acknowledgedBy: raw.acknowledgedBy ?? null,
    resolvedAt: raw.resolvedAt ?? null,
    resolvedBy: raw.resolvedBy ?? null,
    resolutionReason: raw.resolutionReason ?? null,
    revision: raw.revision,
    updatedAt: raw.updatedAt,
  };
}

/**
 * Parse trang danh sách `GET /api/v1/events`.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Output: `EventsPageDto` hợp lệ.
 */
export function parseEventsPageDto(raw: unknown, expectedWorkspaceId: string): EventsPageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PAGE_KEYS);
  if (!Array.isArray(raw.items) || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(
      /** Kiểm tra schema và phạm vi workspace của từng sự kiện. */
      (item) => parseEventDto(item, expectedWorkspaceId),
    ),
    nextCursor: raw.nextCursor,
  };
}

/**
 * Parse phản hồi `EventMutationDTO` từ `POST /events/{id}/ack` hoặc `POST /events/{id}/resolve` (FEAT-TN-038 mục 8.2).
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedEventId — UUID sự kiện đã gửi mutation.
 * Output: `EventMutationDto` hợp lệ.
 */
export function parseEventMutationDto(raw: unknown, expectedEventId: string): EventMutationDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, EVENT_MUTATION_KEYS);
  if (
    raw.schemaVersion !== 1
    || !isContractUuid(raw.eventId)
    || raw.eventId !== expectedEventId
    || typeof raw.state !== 'string'
    || !EVENT_STATES.has(raw.state)
    || !(raw.acknowledgedAt === undefined || raw.acknowledgedAt === null || isUtcTimestamp(raw.acknowledgedAt))
    || !(raw.acknowledgedBy === undefined || raw.acknowledgedBy === null || isContractUuid(raw.acknowledgedBy))
    || !(raw.resolvedAt === undefined || raw.resolvedAt === null || isUtcTimestamp(raw.resolvedAt))
    || !(raw.resolvedBy === undefined || raw.resolvedBy === null || isContractUuid(raw.resolvedBy))
    || !(raw.resolutionReason === undefined || raw.resolutionReason === null || typeof raw.resolutionReason === 'string')
    || !isPositiveInt(raw.revision)
    || !isUtcTimestamp(raw.updatedAt)
    || typeof raw.correlationId !== 'string'
    || raw.correlationId.length === 0
    || typeof raw.idempotent !== 'boolean'
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    schemaVersion: 1,
    eventId: raw.eventId,
    state: raw.state as EventLifecycleState,
    acknowledgedAt: raw.acknowledgedAt ?? null,
    acknowledgedBy: raw.acknowledgedBy ?? null,
    resolvedAt: raw.resolvedAt ?? null,
    resolvedBy: raw.resolvedBy ?? null,
    resolutionReason: raw.resolutionReason ?? null,
    revision: raw.revision,
    updatedAt: raw.updatedAt,
    correlationId: raw.correlationId,
    idempotent: raw.idempotent,
  };
}
