import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  isJsonRecord,
  isPositiveInt,
  isUtcTimestamp,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  parseCommandUpdatedEvent,
  type CommandUpdatedEventDto,
} from '../commands/commandContract.ts';
import {
  parseDevicePresenceChangedFrameJsonText,
  type WsDevicePresenceChangedEvent,
} from '../devices/deviceContract.ts';

export const REALTIME_MAX_RESOURCES_PER_SOCKET = 64;
export const REALTIME_MAX_FRAME_BYTES = 8 * 1024;
export const REALTIME_MAX_COALESCE_ROUNDS = 3;
export const REALTIME_RECONNECT_BACKOFF_MS = [250, 500, 1000, 2000, 4000] as const;
export const REALTIME_CLOSE_POLICY_VIOLATION = 1008;

const TICKET_HEX_PATTERN = /^[0-9a-f]{64}$/;
const REQUEST_ID_PATTERN = /^[!-~]{1,64}$/;
const TICKET_KEYS = new Set<string>(['ticket', 'expiresAt', 'workspaceId']);
const DEVICE_UPDATED_FIELDS = new Set<string>(['name', 'room', 'tags']);
const SESSION_INVALID_CODES = new Set<string>([
  'SESSION_EXPIRED',
  'SESSION_REVOKED',
  'AUTH_CONTEXT_MISMATCH',
  'CSRF_INVALID',
]);

const REALTIME_RESOURCE_TYPES = [
  'DASHBOARD', 'DEVICE', 'COMMAND', 'RULE', 'EXECUTION', 'EVENT', 'NOTIFICATION', 'NOTIFICATION_FEED',
] as const;
export type RealtimeResourceType = typeof REALTIME_RESOURCE_TYPES[number];

/** Kiểm tra loại tài nguyên theo allowlist chung cho frame gửi đi và ACK nhận về. */
function isRealtimeResourceType(value: unknown): value is RealtimeResourceType {
  return REALTIME_RESOURCE_TYPES.some(
    /** So khớp một loại trên giao thức mà không ép kiểu dữ liệu nhận được. */
    (resourceType) => resourceType === value,
  );
}

export interface RealtimeResourceRef {
  resourceType: RealtimeResourceType;
  resourceId: string;
}

export interface RealtimeTicketDto {
  ticket: string;
  expiresAt: string;
  workspaceId?: string;
}

export type DashboardConfigChangeKind = 'UPDATED' | 'DELETED';

export interface DashboardConfigUpdatedEventDto {
  eventId: string;
  type: 'config.updated';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
  data: {
    resourceType: 'DASHBOARD';
    changeKind: DashboardConfigChangeKind;
  };
}

export interface RuleConfigUpdatedEventDto {
  eventId: string;
  type: 'config.updated';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
  data: {
    resourceType: 'RULE';
    changeKind: DashboardConfigChangeKind;
  };
}

export type DeviceUpdatedChangedField = 'name' | 'room' | 'tags';

export interface DeviceUpdatedEventDto {
  eventId: string;
  type: 'device.updated';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
  data: {
    resourceType: 'DEVICE';
    changeKind: 'UPDATED';
    changedFields: DeviceUpdatedChangedField[];
  };
}

export interface TelemetryStoredEventDto {
  eventId: string;
  type: 'telemetry.stored';
  workspaceId: string;
  resourceId: string;
  revision: null;
  occurredAt: string;
  data: Record<string, never>;
}

export type RealtimeInvalidationEvent =
  | { kind: 'presence'; event: WsDevicePresenceChangedEvent }
  | { kind: 'device_updated'; event: DeviceUpdatedEventDto }
  | { kind: 'command'; event: CommandUpdatedEventDto }
  | { kind: 'dashboard'; event: DashboardConfigUpdatedEventDto }
  | { kind: 'rule'; event: RuleConfigUpdatedEventDto }
  | { kind: 'telemetry'; event: TelemetryStoredEventDto }
  | { kind: 'batch2b'; event: Batch2bInvalidation };

interface Batch2bInvalidation {
  eventId: string;
  workspaceId: string;
  resourceId: string;
  revision: number;
  resourceType: 'EXECUTION' | 'EVENT' | 'NOTIFICATION';
  ruleId?: string;
}

/**
 * Đọc metadata invalidation đã commit để tải lại HTTP trong đúng scope.
 * Input
 * Param: raw — frame JSON đã so khớp workspace.
 * Output: định danh tài nguyên và revision hợp lệ, hoặc null.
 */
function parseBatch2bInvalidation(raw: Record<string, unknown>): RealtimeInvalidationEvent | null {
  if (!isContractUuid(raw.eventId) || !isContractUuid(raw.resourceId) || !isContractUuid(raw.workspaceId)
    || !isPositiveInt(raw.revision) || !isUtcTimestamp(raw.occurredAt) || !isJsonRecord(raw.data)) return null;

  const event = {
    eventId: raw.eventId.toLowerCase(),
    workspaceId: raw.workspaceId.toLowerCase(),
    resourceId: raw.resourceId.toLowerCase(),
    revision: raw.revision,
  };
  const data = raw.data;
  if (raw.type === 'execution.updated') {
    return isContractUuid(data.ruleId)
      ? { kind: 'batch2b', event: { ...event, resourceType: 'EXECUTION', ruleId: data.ruleId.toLowerCase() } }
      : null;
  }
  if (raw.type === 'event.updated') {
    return data.state === 'OPEN' || data.state === 'ACKNOWLEDGED' || data.state === 'RESOLVED'
      ? { kind: 'batch2b', event: { ...event, resourceType: 'EVENT' } }
      : null;
  }
  if (data.schemaVersion !== 1 || data.notificationId !== raw.resourceId
    || !((data.kind === 'EVENT' && isContractUuid(data.eventId)) || (data.kind === 'PUSH_TEST' && data.eventId === null))) return null;
  if (raw.type === 'notification.created') {
    if (raw.revision !== 1 || data.kind !== 'EVENT') return null;
  } else if (raw.revision !== 2 || data.revision !== raw.revision
    || !isUtcTimestamp(data.readAt) || !isUtcTimestamp(data.updatedAt)
    || Date.parse(data.readAt) !== Date.parse(raw.occurredAt)
    || Date.parse(data.updatedAt) !== Date.parse(raw.occurredAt)) {
    return null;
  }
  return { kind: 'batch2b', event: { ...event, resourceType: 'NOTIFICATION' } };
}

export type RealtimeControlErrorCode = 'RESOURCE_NOT_FOUND' | 'INVALID_SUBSCRIPTION' | string;

export interface RealtimeAckFrame {
  type: 'subscribe.ack' | 'unsubscribe.ack';
  requestId: string;
  resources: RealtimeResourceRef[];
}

export interface RealtimeErrorFrame {
  type: 'error';
  requestId: string | null;
  code: RealtimeControlErrorCode;
}

export type RealtimeControlFrame = RealtimeAckFrame | RealtimeErrorFrame;

export type WorkspaceRealtimeStatus =
  | 'connecting'
  | 'subscribing'
  | 'authenticated'
  | 'reconnecting'
  | 'disconnected';

export interface RealtimeSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: 'open', listener: () => void): void;
  addEventListener(type: 'message', listener: (event: { data: unknown }) => void): void;
  addEventListener(type: 'close', listener: (event: { code?: number; reason?: string }) => void): void;
  addEventListener(type: 'error', listener: () => void): void;
}

export interface WorkspaceRealtimeController {
  /** Cập nhật danh sách tài nguyên cần theo dõi qua subscribe/unsubscribe diff trên socket hiện tại. */
  setResources(resources: readonly RealtimeResourceRef[]): void;
  /** Chủ động đóng kết nối cũ (nếu còn mở) và nối lại bằng ticket mới. */
  reconnectNow(): void;
  /** Đóng vĩnh viễn controller, hủy timer/request đang bay và chặn mọi callback sau dispose. */
  close(): void;
}

/**
 * Tạo khóa định danh duy nhất cho một cặp `resourceType:resourceId` sau khi chuẩn hóa UUID chữ thường.
 * Input
 * Param: ref — tham chiếu tài nguyên WS (`DASHBOARD` | `DEVICE` | `COMMAND`).
 * Output: chuỗi khóa canonical dùng để so khớp diff và chống trùng lặp.
 */
export function getRealtimeResourceKey(ref: RealtimeResourceRef): string {
  return `${ref.resourceType}:${ref.resourceId.toLowerCase()}`;
}

/**
 * Chuẩn hóa, khử trùng lặp và giới hạn tối đa 64 tài nguyên hợp lệ cho một kết nối WS.
 * Input
 * Param: resources — danh sách tài nguyên thô từ màn hình UI.
 * Output: mảng `RealtimeResourceRef` duy nhất (giữ thứ tự xuất hiện đầu tiên, tối đa 64 phần tử).
 */
export function dedupeRealtimeResources(
  resources: readonly RealtimeResourceRef[],
): RealtimeResourceRef[] {
  const seen = new Set<string>();
  const result: RealtimeResourceRef[] = [];
  for (const item of resources) {
    if (!isRealtimeResourceType(item.resourceType)) {
      continue;
    }
    const normalizedId = item.resourceId.trim().toLowerCase();
    if (!isContractUuid(normalizedId)) {
      continue;
    }
    const normalized: RealtimeResourceRef = {
      resourceType: item.resourceType,
      resourceId: normalizedId,
    };
    const key = getRealtimeResourceKey(normalized);
    if (seen.has(key)) {
      continue;
    }
    seen.add(key);
    result.push(normalized);
    if (result.length >= REALTIME_MAX_RESOURCES_PER_SOCKET) {
      break;
    }
  }
  return result;
}

/**
 * Sinh `requestId` ASCII 1–64 byte không chứa khoảng trắng theo giới hạn giao thức WS subscribe/unsubscribe.
 * Output: chuỗi `requestId` hợp lệ theo regex `^[!-~]{1,64}$`.
 */
export function createRealtimeRequestId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  const suffix = Math.random().toString(16).slice(2, 12);
  return `req-${Date.now().toString(36)}-${suffix}`.slice(0, 64);
}

/**
 * Đóng gói frame JSON `subscribe` hoặc `unsubscribe` hợp lệ theo hợp đồng BE (`1–64` tài nguyên duy nhất,
 * `requestId` 1–64 ASCII không khoảng trắng, kích thước byte `<= 8192`).
 * Input
 * Param: action — `'subscribe'` hoặc `'unsubscribe'`.
 * Param: requestId — định danh yêu cầu ASCII của client.
 * Param: resources — mảng tài nguyên cần gửi trong batch.
 * Output: chuỗi JSON sẵn sàng gửi qua WebSocket TEXT frame.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vi phạm số lượng, định dạng hoặc ngưỡng 8 KiB.
 */
export function buildRealtimeSubscriptionFrame(
  action: 'subscribe' | 'unsubscribe',
  requestId: string,
  resources: readonly RealtimeResourceRef[],
): string {
  if (!REQUEST_ID_PATTERN.test(requestId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (resources.length < 1 || resources.length > REALTIME_MAX_RESOURCES_PER_SOCKET) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const normalized = dedupeRealtimeResources(resources);
  if (normalized.length !== resources.length) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const serialized = JSON.stringify({
    type: action,
    requestId,
    resources: normalized,
  });
  if (new TextEncoder().encode(serialized).length > REALTIME_MAX_FRAME_BYTES) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return serialized;
}

/**
 * Kiểm tra hai danh sách tài nguyên có trùng khớp từng phần tử và đúng thứ tự như BE ACK trả về hay không.
 * Input
 * Param: expected — danh sách client đã gửi trong request.
 * Param: actual — danh sách server trả về trong `subscribe.ack` / `unsubscribe.ack`.
 * Output: `true` khi độ dài, `resourceType` và `resourceId` khớp theo từng vị trí.
 */
export function haveSameOrderedResources(
  expected: readonly RealtimeResourceRef[],
  actual: readonly RealtimeResourceRef[],
): boolean {
  if (expected.length !== actual.length) {
    return false;
  }
  return expected.every(
    (item, index) =>
      actual[index].resourceType === item.resourceType
      && actual[index].resourceId.toLowerCase() === item.resourceId.toLowerCase(),
  );
}

/**
 * Parse phản hồi cấp ticket realtime một lần (`POST /api/v1/realtime/tickets`).
 * Yêu cầu `ticket` là chuỗi đúng 64 ký tự hex viết thường theo hợp đồng đầu frame raw.
 * Input
 * Param: raw — object JSON trả về từ HTTP 201.
 * Output: `RealtimeTicketDto` đã xác thực ticket hex-64 và mốc `expiresAt` UTC.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường, sai định dạng hex-64 hoặc dư field.
 */
export function parseRealtimeTicketDto(raw: unknown): RealtimeTicketDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  for (const key of Object.keys(raw)) {
    if (!TICKET_KEYS.has(key)) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  }
  if (
    typeof raw.ticket !== 'string'
    || !TICKET_HEX_PATTERN.test(raw.ticket)
    || !isUtcTimestamp(raw.expiresAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.workspaceId !== undefined && !isContractUuid(raw.workspaceId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ticket: raw.ticket,
    expiresAt: raw.expiresAt,
    ...(raw.workspaceId ? { workspaceId: raw.workspaceId } : {}),
  };
}

/**
 * Xin ticket kết nối WebSocket dùng một lần (`POST /api/v1/realtime/tickets`) với body HTTP rỗng hoàn toàn.
 * Input
 * Param: workspaceId — UUID workspace cần theo dõi.
 * Param: session — metadata phiên (contextId + CSRF) trong RAM.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc hủy kết nối.
 * Output: `RealtimeTicketDto` chứa chuỗi hex-64 dùng cho frame TEXT đầu tiên.
 */
export async function createRealtimeTicketApi(
  workspaceId: string,
  session: SessionMetadata,
  signal?: AbortSignal,
): Promise<RealtimeTicketDto> {
  const { body } = await workspaceRequest('/realtime/tickets', {
    method: 'POST',
    workspaceId,
    session,
    signal,
  });
  return parseRealtimeTicketDto(body);
}

/**
 * Parse frame điều khiển `subscribe.ack`, `unsubscribe.ack` hoặc `error` từ WebSocket server.
 * Input
 * Param: rawText — chuỗi TEXT frame nhận sau bước `"AUTHENTICATED"`.
 * Output: `RealtimeControlFrame` nếu là frame ACK/error hợp lệ, ngược lại `null`.
 */
export function parseRealtimeControlFrame(rawText: string): RealtimeControlFrame | null {
  if (rawText === 'AUTHENTICATED') {
    return null;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    return null;
  }
  if (!isJsonRecord(parsed) || typeof parsed.type !== 'string') {
    return null;
  }

  if (parsed.type === 'subscribe.ack' || parsed.type === 'unsubscribe.ack') {
    if (
      typeof parsed.requestId !== 'string'
      || !REQUEST_ID_PATTERN.test(parsed.requestId)
      || !Array.isArray(parsed.resources)
      || parsed.resources.length < 1
      || parsed.resources.length > REALTIME_MAX_RESOURCES_PER_SOCKET
    ) {
      return null;
    }
    const parsedResources: RealtimeResourceRef[] = [];
    for (const item of parsed.resources) {
      if (!isJsonRecord(item)) {
        return null;
      }
      if (
        !isRealtimeResourceType(item.resourceType)
        || !isContractUuid(item.resourceId)
      ) {
        return null;
      }
      parsedResources.push({
        resourceType: item.resourceType,
        resourceId: item.resourceId.toLowerCase(),
      });
    }
    return {
      type: parsed.type,
      requestId: parsed.requestId,
      resources: parsedResources,
    };
  }

  if (parsed.type === 'error') {
    const reqId =
      parsed.requestId === null
        ? null
        : typeof parsed.requestId === 'string' && REQUEST_ID_PATTERN.test(parsed.requestId)
          ? parsed.requestId
          : undefined;
    if (reqId === undefined || typeof parsed.code !== 'string' || parsed.code.length === 0) {
      return null;
    }
    return {
      type: 'error',
      requestId: reqId,
      code: parsed.code,
    };
  }

  return null;
}

/**
 * Giải mã frame invalidation WebSocket hợp lệ (`device.presence.changed`, `device.updated`, `command.updated`,
 * `config.updated`, `telemetry.stored`). Chặn mọi event khác `expectedWorkspaceId` để cô lập cross-workspace.
 * Riêng `telemetry.stored` bắt buộc `revision === null` và `data` rỗng (`{}`), không xếp thứ tự theo revision.
 * Input
 * Param: rawText — chuỗi TEXT frame nhận sau `"AUTHENTICATED"`.
 * Param: expectedWorkspaceId — UUID workspace đang mở của socket hiện tại.
 * Output: `RealtimeInvalidationEvent` hợp lệ hoặc `null` nếu sai scope / sai schema.
 */
export function parseRealtimeInvalidationFrame(
  rawText: string,
  expectedWorkspaceId: string,
): RealtimeInvalidationEvent | null {
  if (rawText === 'AUTHENTICATED') {
    return null;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    return null;
  }
  if (!isJsonRecord(parsed) || typeof parsed.type !== 'string') {
    return null;
  }
  if (
    typeof parsed.workspaceId !== 'string'
    || parsed.workspaceId.toLowerCase() !== expectedWorkspaceId.toLowerCase()
  ) {
    return null;
  }

  try {
    if (['execution.updated', 'event.updated', 'notification.created', 'notification.updated'].includes(parsed.type)) {
      return parseBatch2bInvalidation(parsed);
    }
    if (parsed.type === 'device.presence.changed') {
      return { kind: 'presence', event: parseDevicePresenceChangedFrameJsonText(rawText) };
    }
    if (parsed.type === 'command.updated') {
      return { kind: 'command', event: parseCommandUpdatedEvent(parsed) };
    }
    if (parsed.type === 'config.updated') {
      if (
        !isContractUuid(parsed.eventId)
        || !isContractUuid(parsed.workspaceId)
        || !isContractUuid(parsed.resourceId)
        || !isPositiveInt(parsed.revision)
        || !isUtcTimestamp(parsed.occurredAt)
        || !isJsonRecord(parsed.data)
        || (parsed.data.changeKind !== 'UPDATED' && parsed.data.changeKind !== 'DELETED')
      ) {
        return null;
      }
      // Giữ frame refetch owner-only v1 cho RULE (chỉ chứa resourceType & changeKind, loại bỏ field dư/lifecycle).
      if (parsed.data.resourceType === 'RULE') {
        if (Object.keys(parsed.data).some((k) => k !== 'resourceType' && k !== 'changeKind')) {
          return null;
        }
        return {
          kind: 'rule',
          event: {
            eventId: parsed.eventId.toLowerCase(),
            type: 'config.updated',
            workspaceId: parsed.workspaceId.toLowerCase(),
            resourceId: parsed.resourceId.toLowerCase(),
            revision: parsed.revision,
            occurredAt: parsed.occurredAt,
            data: {
              resourceType: 'RULE',
              changeKind: parsed.data.changeKind,
            },
          },
        };
      }
      if (parsed.data.resourceType !== 'DASHBOARD') {
        return null;
      }
      return {
        kind: 'dashboard',
        event: {
          eventId: parsed.eventId.toLowerCase(),
          type: 'config.updated',
          workspaceId: parsed.workspaceId.toLowerCase(),
          resourceId: parsed.resourceId.toLowerCase(),
          revision: parsed.revision,
          occurredAt: parsed.occurredAt,
          data: {
            resourceType: 'DASHBOARD',
            changeKind: parsed.data.changeKind,
          },
        },
      };
    }
    if (parsed.type === 'device.updated') {
      if (
        !isContractUuid(parsed.eventId)
        || !isContractUuid(parsed.workspaceId)
        || !isContractUuid(parsed.resourceId)
        || !isPositiveInt(parsed.revision)
        || !isUtcTimestamp(parsed.occurredAt)
        || !isJsonRecord(parsed.data)
        || parsed.data.resourceType !== 'DEVICE'
        || parsed.data.changeKind !== 'UPDATED'
        || !Array.isArray(parsed.data.changedFields)
        || parsed.data.changedFields.some(
          (field) => typeof field !== 'string' || !DEVICE_UPDATED_FIELDS.has(field),
        )
      ) {
        return null;
      }
      return {
        kind: 'device_updated',
        event: {
          eventId: parsed.eventId.toLowerCase(),
          type: 'device.updated',
          workspaceId: parsed.workspaceId.toLowerCase(),
          resourceId: parsed.resourceId.toLowerCase(),
          revision: parsed.revision,
          occurredAt: parsed.occurredAt,
          data: {
            resourceType: 'DEVICE',
            changeKind: 'UPDATED',
            changedFields: parsed.data.changedFields as DeviceUpdatedChangedField[],
          },
        },
      };
    }
    if (parsed.type === 'telemetry.stored') {
      if (
        !isContractUuid(parsed.eventId)
        || !isContractUuid(parsed.workspaceId)
        || !isContractUuid(parsed.resourceId)
        || parsed.revision !== null
        || !isUtcTimestamp(parsed.occurredAt)
        || !isJsonRecord(parsed.data)
        || Object.keys(parsed.data).length !== 0
      ) {
        return null;
      }
      return {
        kind: 'telemetry',
        event: {
          eventId: parsed.eventId.toLowerCase(),
          type: 'telemetry.stored',
          workspaceId: parsed.workspaceId.toLowerCase(),
          resourceId: parsed.resourceId.toLowerCase(),
          revision: null,
          occurredAt: parsed.occurredAt,
          data: {},
        },
      };
    }
  } catch {
    return null;
  }
  return null;
}

/**
 * Tạo bộ lọc `eventId` có kích thước giới hạn (FIFO) dùng cho chống trùng frame WS,
 * đặc biệt với `telemetry.stored` không có revision số (`revision === null`).
 * Input
 * Param: maxEntries — số `eventId` tối đa lưu trong bộ nhớ.
 * Output: hàm `accept(eventId)` trả `true` nếu chưa từng thấy `eventId` và `false` nếu trùng.
 */
export function createBoundedEventIdDeduper(maxEntries = 2048): (eventId: string) => boolean {
  const seen = new Set<string>();
  const order: string[] = [];
  return (eventId: string) => {
    const normalized = eventId.toLowerCase();
    if (seen.has(normalized)) {
      return false;
    }
    seen.add(normalized);
    order.push(normalized);
    if (order.length > maxEntries) {
      const oldest = order.shift();
      if (oldest) {
        seen.delete(oldest);
      }
    }
    return true;
  };
}

export interface CoalescedPostAckSyncRunner {
  /** Bắt đầu chu kỳ refetch hậu ACK (hoặc đánh dấu bẩn nếu một vòng GET đang chạy). */
  requestSync(): void;
  /** Ghi nhận có invalidation tới trong lúc đang đồng bộ để tự refetch gộp khi vòng hiện tại xong. */
  notifyInvalidation(): void;
  /** Dừng mọi timer backoff và vô hiệu hóa callback sau khi unmount hoặc đổi context. */
  dispose(): void;
}

/**
 * Điều phối refetch hậu `subscribe.ack` theo quy tắc FEAT-TN-010 §8.5 / 042 §8.3:
 * gộp các invalidation đến trong khi GET đang bay, chạy tối đa 3 vòng nối tiếp ngay lập tức
 * rồi chuyển sang backoff có giới hạn mà vẫn giữ trạng thái `syncing` cho tới khi hội tụ sạch.
 * Input
 * Param: runFetch — tác vụ async tải lại tập GET theo scope hiện tại.
 * Param: onPhaseChange — callback báo `'syncing'` khi đang đồng bộ và `'ready'` khi kết thúc sạch.
 * Param: options — cho phép override `maxImmediateRounds` / `retryDelaysMs` trong kiểm thử.
 * Output: `CoalescedPostAckSyncRunner`.
 */
export function createCoalescedPostAckSync(
  runFetch: () => Promise<void>,
  onPhaseChange: (phase: 'syncing' | 'ready') => void,
  options?: {
    maxImmediateRounds?: number;
    retryDelaysMs?: readonly number[];
  },
): CoalescedPostAckSyncRunner {
  const maxImmediateRounds = options?.maxImmediateRounds ?? REALTIME_MAX_COALESCE_ROUNDS;
  const retryDelaysMs = options?.retryDelaysMs ?? REALTIME_RECONNECT_BACKOFF_MS;
  let disposed = false;
  let inFlight = false;
  let dirty = false;
  let hasSyncedOnce = false;
  let immediateRounds = 0;
  let overflowCount = 0;
  let retryTimer: ReturnType<typeof setTimeout> | null = null;

  /** Thực thi tuần tự từng vòng refetch và quyết định chuyển `ready` hay gộp tiếp. */
  async function executeRound(): Promise<void> {
    if (disposed) return;
    if (inFlight) {
      dirty = true;
      return;
    }
    if (retryTimer !== null) {
      clearTimeout(retryTimer);
      retryTimer = null;
    }

    inFlight = true;
    dirty = false;
    onPhaseChange('syncing');

    try {
      await runFetch();
    } finally {
      inFlight = false;
    }
    if (disposed) return;

    hasSyncedOnce = true;

    // Nếu không có invalidation xen giữa, chu kỳ đồng bộ hậu ACK đã hội tụ sạch -> mở khóa ready.
    if (!dirty) {
      immediateRounds = 0;
      overflowCount = 0;
      onPhaseChange('ready');
      return;
    }

    if (immediateRounds + 1 < maxImmediateRounds) {
      immediateRounds += 1;
      void executeRound();
      return;
    }

    // Quá 3 vòng liên tiếp vẫn có invalidation tới: giữ `'syncing'` và lùi backoff có giới hạn.
    const delayIdx = Math.min(overflowCount, retryDelaysMs.length - 1);
    const delayMs = retryDelaysMs[delayIdx];
    overflowCount += 1;
    retryTimer = setTimeout(() => {
      retryTimer = null;
      if (!disposed) {
        void executeRound();
      }
    }, delayMs);
  }

  return {
    requestSync(): void {
      if (disposed) return;
      immediateRounds = 0;
      if (inFlight) {
        dirty = true;
        return;
      }
      void executeRound();
    },
    notifyInvalidation(): void {
      if (disposed) return;
      if (inFlight) {
        dirty = true;
        return;
      }
      if (!hasSyncedOnce) {
        return;
      }
      // Giữ đồng bộ tiếp tục an toàn nếu backoff timer đang chờ sau 3 vòng.
      if (retryTimer !== null) {
        dirty = true;
      }
    },
    dispose(): void {
      disposed = true;
      dirty = false;
      if (retryTimer !== null) {
        clearTimeout(retryTimer);
        retryTimer = null;
      }
    },
  };
}

export interface ConnectWorkspaceRealtimeParams {
  workspaceId: string;
  session: SessionMetadata;
  resources: readonly RealtimeResourceRef[];
  onStatusChange: (status: WorkspaceRealtimeStatus) => void;
  onEvent: (event: RealtimeInvalidationEvent) => void;
  /** Gọi mỗi khi server trả `subscribe.ack` khớp; `isReconnect` true ở các lần nối lại sau ngắt mạng. */
  onSubscribed?: (info: {
    resources: readonly RealtimeResourceRef[];
    isInitialForSocket: boolean;
    isReconnect: boolean;
  }) => void;
  /** Gọi khi server trả `unsubscribe.ack` khớp cho các tài nguyên đã gỡ. */
  onUnsubscribed?: (resources: readonly RealtimeResourceRef[]) => void;
  /** Gọi khi server từ chối atomic (`RESOURCE_NOT_FOUND` | `INVALID_SUBSCRIPTION`). */
  onSubscriptionError?: (frame: RealtimeErrorFrame) => void;
  /** Gọi khi ticket/socket bị từ chối auth/policy (`1008` hoặc `401/409`); chặn reconnect tự động. */
  onPolicyClose?: (info: { code: number | string; reason: string }) => void;
  /** Ghi đè cách cấp ticket hoặc tạo WebSocket phục vụ kiểm thử đơn vị. */
  ticketFetcher?: (
    workspaceId: string,
    session: SessionMetadata,
    signal?: AbortSignal,
  ) => Promise<RealtimeTicketDto>;
  webSocketFactory?: (wsUrl: string) => RealtimeSocketLike;
  maxReconnectAttempts?: number;
  reconnectBackoffMs?: readonly number[];
}

interface PendingSubscriptionRequest {
  action: 'subscribe' | 'unsubscribe';
  requestId: string;
  resources: RealtimeResourceRef[];
  isInitialForSocket: boolean;
}

/**
 * Tạo bộ điều khiển WebSocket theo đúng giao thức `do_an_3-473` / `FEAT-TN-067 §8.4`:
 * - Xin ticket 64 hex từ `POST /api/v1/realtime/tickets` (body rỗng), kết nối `/api/v1/realtime` không query.
 * - Gửi raw 64 hex ở TEXT frame đầu, chờ `"AUTHENTICATED"`.
 * - Gửi JSON `subscribe`/`unsubscribe` (`1–64` resource `DASHBOARD|DEVICE|COMMAND`), chỉ đánh dấu `authenticated`
 *   sau khi nhận `subscribe.ack` khớp `requestId` + đúng thứ tự `resources`.
 * - Tự động nối lại theo backoff có giới hạn bằng ticket mới + subscription rỗng sau ngắt kết nối bất thường
 *   (trừ mã đóng `1008` policy/auth close sẽ kích hoạt `onPolicyClose`).
 * Input
 * Param: params — cấu hình workspace, session, danh sách tài nguyên ban đầu và các callback vòng đời.
 * Output: `WorkspaceRealtimeController` cho phép cập nhật diff `setResources`, `reconnectNow`, `close`.
 */
export function createWorkspaceRealtimeController(
  params: ConnectWorkspaceRealtimeParams,
): WorkspaceRealtimeController {
  const maxReconnectAttempts = params.maxReconnectAttempts ?? REALTIME_RECONNECT_BACKOFF_MS.length;
  const backoffDelays = params.reconnectBackoffMs ?? REALTIME_RECONNECT_BACKOFF_MS;
  const fetchTicket = params.ticketFetcher ?? createRealtimeTicketApi;
  const dedupeEventId = createBoundedEventIdDeduper();

  let disposed = false;
  let desiredResources = dedupeRealtimeResources(params.resources);
  const activeResources = new Map<string, RealtimeResourceRef>();

  let currentSocket: RealtimeSocketLike | null = null;
  let currentAbort: AbortController | null = null;
  let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  let reconnectAttempt = 0;
  let everConnected = false;
  let socketAuthenticated = false;
  let socketHasAckedInitial = false;
  let pendingRequest: PendingSubscriptionRequest | null = null;
  let blockedByError = false;

  /** Xóa bỏ bộ đếm chờ reconnect nếu đang có. */
  function clearReconnectTimer(): void {
    if (reconnectTimer !== null) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
  }

  /** Đóng socket hiện hành (nếu có) và reset trạng thái gắn với socket cũ. */
  function teardownActiveSocket(): void {
    currentAbort?.abort();
    currentAbort = null;
    const ws = currentSocket;
    currentSocket = null;
    socketAuthenticated = false;
    socketHasAckedInitial = false;
    pendingRequest = null;
    activeResources.clear();
    if (ws && (ws.readyState === 0 || ws.readyState === 1)) {
      try {
        ws.close();
      } catch {
        // Bỏ qua lỗi khi socket đã tự đóng.
      }
    }
  }

  /** So sánh `desiredResources` với `activeResources` đã ACK và gửi một batch `subscribe` hoặc `unsubscribe`. */
  function flushSubscriptionDiff(): void {
    if (
      disposed
      || blockedByError
      || !currentSocket
      || currentSocket.readyState !== 1
      || !socketAuthenticated
      || pendingRequest !== null
    ) {
      return;
    }

    const desiredMap = new Map<string, RealtimeResourceRef>();
    for (const ref of desiredResources) {
      desiredMap.set(getRealtimeResourceKey(ref), ref);
    }

    const toSubscribe: RealtimeResourceRef[] = [];
    for (const [key, ref] of desiredMap.entries()) {
      if (!activeResources.has(key)) {
        toSubscribe.push(ref);
      }
    }

    if (toSubscribe.length > 0) {
      // Backend giới hạn tối đa 64 tài nguyên active per socket; nếu còn slot mới subscribe.
      const remainingSlots = Math.max(0, REALTIME_MAX_RESOURCES_PER_SOCKET - activeResources.size);
      const batch = toSubscribe.slice(0, remainingSlots);
      if (batch.length > 0) {
        const requestId = createRealtimeRequestId();
        const frame = buildRealtimeSubscriptionFrame('subscribe', requestId, batch);
        const isInitialForSocket = !socketHasAckedInitial;
        pendingRequest = {
          action: 'subscribe',
          requestId,
          resources: batch,
          isInitialForSocket,
        };
        if (isInitialForSocket) {
          params.onStatusChange('subscribing');
        }
        currentSocket.send(frame);
        return;
      }
    }

    const toUnsubscribe: RealtimeResourceRef[] = [];
    for (const [key, ref] of activeResources.entries()) {
      if (!desiredMap.has(key)) {
        toUnsubscribe.push(ref);
      }
    }

    if (toUnsubscribe.length > 0) {
      const batch = toUnsubscribe.slice(0, REALTIME_MAX_RESOURCES_PER_SOCKET);
      const requestId = createRealtimeRequestId();
      const frame = buildRealtimeSubscriptionFrame('unsubscribe', requestId, batch);
      pendingRequest = {
        action: 'unsubscribe',
        requestId,
        resources: batch,
        isInitialForSocket: false,
      };
      currentSocket.send(frame);
    }
  }

  /** Lập lịch nối lại với ticket mới theo backoff có giới hạn nếu chưa vượt ngưỡng lỗi. */
  function scheduleReconnect(): void {
    if (disposed || blockedByError || reconnectTimer !== null) {
      return;
    }
    if (reconnectAttempt >= maxReconnectAttempts) {
      params.onStatusChange('disconnected');
      return;
    }
    const delayMs = backoffDelays[Math.min(reconnectAttempt, backoffDelays.length - 1)];
    reconnectAttempt += 1;
    params.onStatusChange('reconnecting');
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      if (!disposed) {
        void openAttempt();
      }
    }, delayMs);
  }

  /** Thực thi một lượt xin ticket mới -> mở WS -> gửi raw ticket -> chờ `AUTHENTICATED` -> subscribe. */
  async function openAttempt(): Promise<void> {
    if (disposed) return;
    clearReconnectTimer();
    teardownActiveSocket();

    const attemptAbort = new AbortController();
    currentAbort = attemptAbort;
    params.onStatusChange(reconnectAttempt > 0 ? 'reconnecting' : 'connecting');

    let ticketDto: RealtimeTicketDto;
    try {
      ticketDto = await fetchTicket(params.workspaceId, params.session, attemptAbort.signal);
    } catch (error) {
      if (disposed || attemptAbort.signal.aborted) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && SESSION_INVALID_CODES.has(error.code)
      ) {
        blockedByError = true;
        params.onStatusChange('disconnected');
        params.onPolicyClose?.({ code: error.status, reason: error.code });
        return;
      }
      scheduleReconnect();
      return;
    }

    if (disposed || attemptAbort.signal.aborted) return;

    const protocol = typeof window !== 'undefined' && window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const host = typeof window !== 'undefined' ? window.location.host : 'localhost';
    const wsUrl = `${protocol}//${host}/api/v1/realtime`;
    const ws: RealtimeSocketLike = params.webSocketFactory
      ? params.webSocketFactory(wsUrl)
      : new WebSocket(wsUrl);
    currentSocket = ws;

    ws.addEventListener('open', () => {
      if (disposed || currentSocket !== ws) {
        ws.close();
        return;
      }
      ws.send(ticketDto.ticket);
    });

    ws.addEventListener('message', (messageEvent) => {
      if (disposed || currentSocket !== ws || typeof messageEvent.data !== 'string') {
        return;
      }
      const rawText = messageEvent.data;

      if (!socketAuthenticated) {
        if (rawText === 'AUTHENTICATED') {
          socketAuthenticated = true;
          params.onStatusChange('subscribing');
          flushSubscriptionDiff();
        }
        return;
      }

      const control = parseRealtimeControlFrame(rawText);
      if (control) {
        if (control.type === 'error') {
          const failedPending = pendingRequest;
          if (!failedPending || control.requestId === null || control.requestId === failedPending.requestId) {
            pendingRequest = null;
            blockedByError = true;
            params.onStatusChange('disconnected');
            params.onSubscriptionError?.(control);
          }
          return;
        }

        if (
          pendingRequest
          && control.type === (pendingRequest.action === 'subscribe' ? 'subscribe.ack' : 'unsubscribe.ack')
          && control.requestId === pendingRequest.requestId
          && haveSameOrderedResources(pendingRequest.resources, control.resources)
        ) {
          const completed = pendingRequest;
          pendingRequest = null;

          if (completed.action === 'subscribe') {
            for (const ref of control.resources) {
              activeResources.set(getRealtimeResourceKey(ref), ref);
            }
            const isReconnect = everConnected && completed.isInitialForSocket;
            socketHasAckedInitial = true;
            everConnected = true;
            reconnectAttempt = 0;
            params.onStatusChange('authenticated');
            params.onSubscribed?.({
              resources: control.resources,
              isInitialForSocket: completed.isInitialForSocket,
              isReconnect,
            });
          } else {
            for (const ref of control.resources) {
              activeResources.delete(getRealtimeResourceKey(ref));
            }
            params.onUnsubscribed?.(control.resources);
          }

          flushSubscriptionDiff();
          return;
        }

        // Frame ACK lệch requestId/resources là bất thường giao thức -> đóng để nối lại sạch.
        ws.close();
        return;
      }

      const invalidation = parseRealtimeInvalidationFrame(rawText, params.workspaceId);
      if (!invalidation) {
        return;
      }
      // Feed đã ACK nhận Notification mới theo quyền recipient; các loại khác cần đúng UUID đã đăng ký.
      if (invalidation.kind === 'batch2b') {
        const directlySubscribed = activeResources.has(getRealtimeResourceKey(invalidation.event));
        const viaFeed = invalidation.event.resourceType === 'NOTIFICATION'
          && [...activeResources.values()].some(
            /** Server kiểm UUID của chính actor trước khi ACK feed cho workspace này. */
            (resource) => resource.resourceType === 'NOTIFICATION_FEED',
          );
        if (!directlySubscribed && !viaFeed) return;
      }
      // Chống trùng event theo canonical `eventId` (đặc biệt bắt buộc cho `telemetry.stored` revision=null).
      if (!dedupeEventId(invalidation.event.eventId)) {
        return;
      }
      params.onEvent(invalidation);
    });

    ws.addEventListener('close', (closeEvent) => {
      if (disposed || currentSocket !== ws) {
        return;
      }
      currentSocket = null;
      socketAuthenticated = false;
      socketHasAckedInitial = false;
      pendingRequest = null;
      activeResources.clear();

      if (closeEvent.code === REALTIME_CLOSE_POLICY_VIOLATION) {
        blockedByError = true;
        params.onStatusChange('disconnected');
        params.onPolicyClose?.({
          code: REALTIME_CLOSE_POLICY_VIOLATION,
          reason: closeEvent.reason || 'POLICY_VIOLATION',
        });
        return;
      }

      params.onStatusChange('disconnected');
      scheduleReconnect();
    });

    ws.addEventListener('error', () => {
      if (disposed || currentSocket !== ws) {
        return;
      }
      params.onStatusChange('disconnected');
    });
  }

  void openAttempt();

  return {
    setResources(nextResources: readonly RealtimeResourceRef[]): void {
      if (disposed) return;
      desiredResources = dedupeRealtimeResources(nextResources);
      // Nếu lỗi từ chối trước đó là do danh sách cũ, cho phép thử lại khi danh sách mới thay đổi.
      if (blockedByError && desiredResources.length > 0 && currentSocket && socketAuthenticated) {
        blockedByError = false;
      }
      flushSubscriptionDiff();
    },
    reconnectNow(): void {
      if (disposed) return;
      blockedByError = false;
      reconnectAttempt = 0;
      clearReconnectTimer();
      void openAttempt();
    },
    close(): void {
      disposed = true;
      clearReconnectTimer();
      teardownActiveSocket();
    },
  };
}

/**
 * Wrapper tương thích trả về hàm `close()` cho các caller không cần cập nhật diff động.
 * Input
 * Param: params — cấu hình kết nối WS theo `ConnectWorkspaceRealtimeParams`.
 * Output: hàm `close()` hủy socket và dừng reconnect.
 */
export function connectWorkspaceRealtime(params: ConnectWorkspaceRealtimeParams): () => void {
  const controller = createWorkspaceRealtimeController(params);
  return () => controller.close();
}
