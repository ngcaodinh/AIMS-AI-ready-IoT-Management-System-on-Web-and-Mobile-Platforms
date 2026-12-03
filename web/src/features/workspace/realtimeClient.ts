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

export interface RealtimeTicketDto {
  ticket: string;
  expiresAt: string;
  workspaceId?: string;
}

export interface DashboardConfigUpdatedEventDto {
  eventId: string;
  type: 'dashboard.config.updated';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
}

export type RealtimeInvalidationEvent =
  | { kind: 'presence'; event: WsDevicePresenceChangedEvent }
  | { kind: 'command'; event: CommandUpdatedEventDto }
  | { kind: 'dashboard'; event: DashboardConfigUpdatedEventDto };

export interface RealtimeResourceRef {
  resourceType: 'device' | 'command' | 'dashboard';
  resourceId: string;
}

const TICKET_KEYS = new Set<string>(['ticket', 'expiresAt', 'workspaceId']);

/**
 * Parse phản hồi cấp ticket realtime một lần (`POST /api/v1/realtime/tickets`).
 * Input
 * Param: raw — object JSON trả về từ HTTP 201.
 * Output: `RealtimeTicketDto` chứa chuỗi ticket <= 64 ký tự và thời điểm hết hạn UTC.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu ticket hoặc quá độ dài frame.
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
    || raw.ticket.length < 1
    || raw.ticket.length > 64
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
 * Xin ticket kết nối WebSocket dùng một lần trong 30 giây (`POST /api/v1/realtime/tickets`) với body rỗng hoàn toàn.
 * Input
 * Param: workspaceId — UUID workspace cần theo dõi.
 * Param: session — metadata phiên (contextId + CSRF) trong RAM.
 * Param: signal — tín hiệu hủy khi người dùng chuyển workspace.
 * Output: `RealtimeTicketDto`.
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
 * Giải mã frame invalidation WebSocket theo từng loại sự kiện hợp lệ của Batch 1 (`device.presence.changed`,
 * `command.updated`, `dashboard.config.updated`). Mọi payload sai schema hoặc webhook không hợp lệ đều bị loại bỏ.
 * Input
 * Param: rawText — chuỗi text frame nhận từ WebSocket sau khi đã qua bước `"AUTHENTICATED"`.
 * Param: expectedWorkspaceId — UUID workspace mà kết nối hiện tại đang gắn.
 * Output: `RealtimeInvalidationEvent` hợp lệ hoặc `null` nếu frame không thuộc tập invalidation hỗ trợ / sai scope.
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
  if (parsed.workspaceId !== expectedWorkspaceId) {
    return null;
  }

  try {
    if (parsed.type === 'device.presence.changed') {
      return { kind: 'presence', event: parseDevicePresenceChangedFrameJsonText(rawText) };
    }
    if (parsed.type === 'command.updated') {
      return { kind: 'command', event: parseCommandUpdatedEvent(parsed) };
    }
    if (parsed.type === 'dashboard.config.updated') {
      if (
        !isContractUuid(parsed.eventId)
        || !isContractUuid(parsed.workspaceId)
        || !isContractUuid(parsed.resourceId)
        || !isPositiveInt(parsed.revision)
        || !isUtcTimestamp(parsed.occurredAt)
      ) {
        return null;
      }
      return {
        kind: 'dashboard',
        event: {
          eventId: parsed.eventId,
          type: 'dashboard.config.updated',
          workspaceId: parsed.workspaceId,
          resourceId: parsed.resourceId,
          revision: parsed.revision,
          occurredAt: parsed.occurredAt,
        },
      };
    }
  } catch {
    return null;
  }
  return null;
}

/**
 * Mở kết nối WebSocket theo giao thức first-frame ticket của `realtime.rs`:
 * không đưa ticket lên URL query, gửi ticket ở text frame đầu tiên và chỉ bật `onReady` sau frame `"AUTHENTICATED"`.
 * Input
 * Param: params — ngữ cảnh workspace, session, danh sách tài nguyên đăng ký và callback gắn generation.
 * Output: hàm `close()` để hủy kết nối và chặn mọi callback cũ ngay khi chuyển workspace hoặc unmount.
 */
export function connectWorkspaceRealtime(params: {
  workspaceId: string;
  session: SessionMetadata;
  resources: readonly RealtimeResourceRef[];
  onStatusChange: (status: 'connecting' | 'authenticated' | 'disconnected') => void;
  onEvent: (event: RealtimeInvalidationEvent) => void;
}): () => void {
  let closed = false;
  let authenticated = false;
  let socket: WebSocket | null = null;
  const abortController = new AbortController();

  params.onStatusChange('connecting');

  /** Xin ticket một lần và thiết lập WebSocket first-frame auth. */
  async function start(): Promise<void> {
    try {
      const ticketDto = await createRealtimeTicketApi(
        params.workspaceId,
        params.session,
        abortController.signal,
      );
      if (closed || abortController.signal.aborted) return;

      const protocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
      const wsUrl = `${protocol}//${window.location.host}/api/v1/realtime`;
      const ws = new WebSocket(wsUrl);
      socket = ws;

      ws.addEventListener('open',
        /** Gửi chuỗi ticket thô ở frame text đầu tiên để backend consume theo `realtime.rs`. */
        () => {
          if (closed) {
            ws.close();
            return;
          }
          ws.send(ticketDto.ticket);
        },
      );

      ws.addEventListener('message',
        /** Chờ `"AUTHENTICATED"` trước khi mở kênh invalidation; lọc mọi frame sai workspace. */
        (messageEvent) => {
          if (closed || typeof messageEvent.data !== 'string') return;
          if (!authenticated) {
            if (messageEvent.data === 'AUTHENTICATED') {
              authenticated = true;
              params.onStatusChange('authenticated');
              if (params.resources.length > 0 && ws.readyState === WebSocket.OPEN) {
                try {
                  ws.send(JSON.stringify({
                    type: 'subscribe',
                    requestId: crypto.randomUUID(),
                    resources: params.resources,
                  }));
                } catch {
                  // Một số bản backend chưa mở subscription frame; vẫn giữ socket để nhận close/reconcile.
                }
              }
            }
            return;
          }
          const parsed = parseRealtimeInvalidationFrame(messageEvent.data, params.workspaceId);
          if (parsed) {
            params.onEvent(parsed);
          }
        },
      );

      ws.addEventListener('close',
        /** Cập nhật trạng thái ngắt kết nối khi socket đóng mà không tự mở socket mới vô hạn. */
        () => {
          if (!closed) {
            params.onStatusChange('disconnected');
          }
        },
      );

      ws.addEventListener('error',
        /** Hạ trạng thái kết nối về ngắt kết nối; kiểm soát command vẫn giữ khóa an toàn. */
        () => {
          if (!closed) {
            params.onStatusChange('disconnected');
          }
        },
      );
    } catch {
      if (!closed) {
        params.onStatusChange('disconnected');
      }
    }
  }

  void start();

  /** Đóng socket và hủy xin ticket ngay khi người dùng đổi workspace hoặc unmount UI. */
  return () => {
    closed = true;
    abortController.abort();
    if (socket && (socket.readyState === WebSocket.OPEN || socket.readyState === WebSocket.CONNECTING)) {
      socket.close();
    }
  };
}
