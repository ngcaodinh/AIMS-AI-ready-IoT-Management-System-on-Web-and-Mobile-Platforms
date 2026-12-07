import { useEffect, useId, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api';
import { formatUtcLabel } from '../preferences/timezoneFormatter';
import { useCommittedRealtime } from '../workspace/useCommittedRealtime';
import { WorkspaceApiError } from '../workspace/workspaceApi';
import {
  ackEventApi,
  listEventsApi,
  listNotificationsApi,
  markNotificationReadApi,
  resolveEventApi,
} from './inboxApi';
import {
  EVENT_RESOLVE_REASON_MAX_CODE_POINTS,
  describeRuleRateLimit,
  WB11_BLOCKED_CAPABILITIES,
  type EventDto,
  type EventMutationDto,
  type NotificationDto,
} from './inboxContract';
import './inbox.css';

export interface InboxEventsPanelProps {
  workspaceId: string;
  workspaceName: string;
  currentUserId: string;
  session: SessionMetadata;
  displayTimezone: string;
  offline?: boolean;
  onAuthError: (code: string) => void;
}

type InboxLoadState =
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; message: string }
  | { kind: 'ready'; items: NotificationDto[]; nextCursor: string | null };

type EventsLoadState =
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; message: string }
  | { kind: 'ready'; items: EventDto[]; nextCursor: string | null };

/** Cập nhật lifecycle theo revision để phản hồi ACK đến muộn không ghi đè Resolve đã commit. */
function mergeEventMutation(event: EventDto, update: EventMutationDto): EventDto {
  if (event.eventId !== update.eventId || event.revision >= update.revision) return event;
  return {
    ...event,
    state: update.state,
    acknowledgedAt: update.acknowledgedAt,
    acknowledgedBy: update.acknowledgedBy,
    resolvedAt: update.resolvedAt,
    resolvedBy: update.resolvedBy,
    resolutionReason: update.resolutionReason,
    revision: update.revision,
    updatedAt: update.updatedAt,
  };
}

/** Điều hướng hai chiều bằng cursor opaque của một danh sách Inbox. */
function InboxPagination({ cursors, next, offline, onChange }: {
  cursors: readonly (string | null)[];
  next: string | null;
  offline: boolean;
  onChange: (cursors: readonly (string | null)[]) => void;
}) {
  return <div className="inbox-actions">
    {cursors.length > 1 && (
      <button type="button" className="inbox-btn inbox-btn-ghost" disabled={offline} onClick={
        /** Quay về cursor trước đó trong cùng danh sách. */
        () => onChange(cursors.slice(0, -1))
      }>Trang trước</button>
    )}
    {next && (
      <button type="button" className="inbox-btn inbox-btn-ghost" disabled={offline} onClick={
        /** Chuyển bằng cursor do server cấp cho trang đang hiển thị. */
        () => onChange([...cursors, next])
      }>Trang tiếp</button>
    )}
  </div>;
}

/**
 * Màn hình Hộp thư cá nhân & Sự kiện (WB-11 / FEAT-TN-037, 038, 046, 047, 048 parity).
 * Tách bạch trạng thái `Notification.readAt` (chỉ chính chủ đọc, độc lập push status) khỏi `Event.state` (`OPEN|ACKNOWLEDGED|RESOLVED`),
 * giữ nút Đánh dấu đã đọc, ACK và Resolve hoàn toàn tách riêng theo đúng hợp đồng.
 * Input
 * Param: props — `workspaceId`, `workspaceName`, `currentUserId`, `session`, `displayTimezone` và callback lỗi auth.
 * Output: giao diện hộp thư & sự kiện hoặc trạng thái `BLOCKED_DEPENDENCY` rõ ràng khi backend 037/038 chưa mở route.
 */
export function InboxEventsPanel({
  workspaceId,
  workspaceName,
  currentUserId,
  session,
  displayTimezone,
  offline = false,
  onAuthError,
}: InboxEventsPanelProps) {
  const [notifState, setNotifState] = useState<InboxLoadState>({ kind: 'loading' });
  const [eventState, setEventState] = useState<EventsLoadState>({ kind: 'loading' });
  const [reloadNonce, setReloadNonce] = useState(0);
  const [actionNotice, setActionNotice] = useState<{ kind: 'success' | 'error'; message: string } | null>(null);
  const [busyId, setBusyId] = useState<string>('');
  const [resolveReasons, setResolveReasons] = useState<Record<string, string>>({});
  const [notificationCursors, setNotificationCursors] = useState<readonly (string | null)[]>([null]);
  const [eventCursors, setEventCursors] = useState<readonly (string | null)[]>([null]);
  const notificationCursor = notificationCursors[notificationCursors.length - 1];
  const eventCursor = eventCursors[eventCursors.length - 1];

  const headingId = useId();
  const generationRef = useRef(0);
  const readRequestRef = useRef<AbortController | null>(null);
  const scopeKey = `${session.contextId}:${workspaceId}:${currentUserId}`;

  /** Hủy hiệu lực các mutation cũ khi đổi phạm vi hoặc unmount. */
  useEffect(() => {
    setNotifState({ kind: 'loading' });
    setEventState({ kind: 'loading' });
    setActionNotice(null);
    setBusyId('');
    setResolveReasons({});
    /** Ngăn phản hồi của phiên/workspace cũ cập nhật dữ liệu. */
    return () => { generationRef.current += 1; };
  }, [scopeKey]);

  /** Đọc lại từng danh sách sau commit, sau ACK và khi phát hiện mục mới. */
  function refresh(): void {
    readRequestRef.current?.abort();
    setReloadNonce(
      /** Đánh dấu snapshot đang đọc đã cũ và lên lịch đọc lại. */
      (previous) => previous + 1,
    );
  }

  /** Xóa bản ghi đã xem khi quyền trên socket thay đổi rồi đọc lại scope từ server. */
  function recheck(): void {
    generationRef.current += 1;
    setNotifState({ kind: 'loading' });
    setEventState({ kind: 'loading' });
    setBusyId('');
    setResolveReasons({});
    setActionNotice(null);
    refresh();
  }

  /** Xử lý lỗi quyền khi mutation thất bại để xóa dữ liệu không còn được phép xem. */
  function handleMutationBoundary(error: unknown): boolean {
    if (!(error instanceof WorkspaceApiError)) return false;
    if (error.status === 401 || error.code === 'AUTH_CONTEXT_MISMATCH' || error.code === 'CSRF_INVALID') {
      recheck();
      onAuthError(error.code);
      return true;
    }
    if (error.status === 403 || error.status === 404) {
      recheck();
      return false;
    }
    return false;
  }

  useCommittedRealtime({
    workspaceId, session, offline, refresh, recheck,
    resources: [
      ...(notifState.kind === 'ready' ? [{ resourceType: 'NOTIFICATION_FEED' as const, resourceId: currentUserId }] : []),
      ...(eventState.kind === 'ready' ? eventState.items.map(
        /** Đăng ký theo UUID sự kiện đã đọc được trong workspace hiện tại. */
        (item) => ({ resourceType: 'EVENT' as const, resourceId: item.eventId }),
      ) : []),
    ],
    /** Dùng event riêng tư để tải lại qua HTTP, bỏ qua revision cũ hoặc trùng. */
    onEvent: (invalidation) => {
      if (invalidation.kind !== 'batch2b') return;
      const event = invalidation.event;
      if (event.resourceType === 'EVENT' && eventState.kind === 'ready'
        && eventState.items.some(
          /** Chỉ tải lại khi Event đang hiển thị có revision mới. */
          (item) => item.eventId === event.resourceId && item.revision < event.revision,
        )) refresh();
      if (event.resourceType === 'NOTIFICATION' && notifState.kind === 'ready'
      ) {
        const current = notifState.items.find(
          /** Đối chiếu ID thông báo, không dùng ID occurrence hoặc Event. */
          (item) => item.notificationId === event.resourceId,
        );
        // Feed nhận cả thông báo chưa có trong snapshot, gồm trường hợp hộp thư đang trống.
        if (!current || current.revision < event.revision) refresh();
      }
    },
  });

  /** Tải song song hai trang; dừng request đang bay khi cursor hoặc scope thay đổi. */
  useEffect(() => {
    if (offline) return;
    const activeGen = generationRef.current;
    const controller = new AbortController();
    readRequestRef.current = controller;

    /** Đọc đồng thời `GET /notifications` và `GET /events` nhưng xử lý lỗi độc lập từng khối. */
    async function loadInboxAndEvents(): Promise<void> {
      const [notifRes, eventRes] = await Promise.allSettled([
        listNotificationsApi({ workspaceId, session, currentUserId, cursor: notificationCursor ?? undefined, limit: 20, signal: controller.signal }),
        listEventsApi({ workspaceId, session, cursor: eventCursor ?? undefined, limit: 20, signal: controller.signal }),
      ]);
      if (controller.signal.aborted || activeGen !== generationRef.current) return;

      for (const res of [notifRes, eventRes]) {
        if (
          res.status === 'rejected'
          && res.reason instanceof WorkspaceApiError
          && [401, 409].includes(res.reason.status)
          && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(res.reason.code)
        ) {
          setNotifState({ kind: 'loading' });
          setEventState({ kind: 'loading' });
          onAuthError(res.reason.code);
          return;
        }
      }

      if (notifRes.status === 'fulfilled') {
        setNotifState({ kind: 'ready', items: notifRes.value.items, nextCursor: notifRes.value.nextCursor });
      } else {
        const err = notifRes.reason;
        if (err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE') {
          setNotifState({ kind: 'blocked', message: WB11_BLOCKED_CAPABILITIES.notifications.reason });
        } else {
          const code = err instanceof WorkspaceApiError ? err.code : 'NETWORK_ERROR';
          setNotifState({ kind: 'error', message: `Không thể tải hộp thư thông báo (${code}).` });
        }
      }

      if (eventRes.status === 'fulfilled') {
        setEventState({ kind: 'ready', items: eventRes.value.items, nextCursor: eventRes.value.nextCursor });
      } else {
        const err = eventRes.reason;
        if (err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE') {
          setEventState({ kind: 'blocked', message: WB11_BLOCKED_CAPABILITIES.events.reason });
        } else {
          const code = err instanceof WorkspaceApiError ? err.code : 'NETWORK_ERROR';
          setEventState({ kind: 'error', message: `Không thể tải danh sách sự kiện (${code}).` });
        }
      }
    }

    void loadInboxAndEvents();
    /** Hủy kết quả đọc khi đã có yêu cầu mới hơn hoặc unmount. */
    return () => {
      controller.abort();
    };
  }, [scopeKey, reloadNonce, workspaceId, currentUserId, session, onAuthError, notificationCursor, eventCursor, offline]);

  /**
   * Đánh dấu đã đọc một thông báo cá nhân (`POST /notifications/{id}/read`), giữ nguyên `Event.state`.
   * Input
   * Param: notificationId — UUID thông báo của chính chủ.
   */
  async function handleMarkRead(notificationId: string): Promise<void> {
    if (busyId || offline) return;
    const activeGen = generationRef.current;
    setBusyId(notificationId);
    setActionNotice(null);
    try {
      const updated = await markNotificationReadApi({
        workspaceId,
        session,
        notificationId,
        currentUserId,
      });
      if (activeGen !== generationRef.current) return;
      refresh();
      setNotifState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map(
            /** Giữ revision mới hơn nếu vừa nhận snapshot từ một phiên khác. */
            (item) => (item.notificationId === updated.notificationId && item.revision < updated.revision ? updated : item),
          ),
        };
      });
      setActionNotice({
        kind: 'success',
        message: 'Đã cập nhật mốc readAt trên máy chủ (không làm thay đổi trạng thái ACK của Event).',
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (handleMutationBoundary(error)) return;
      const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
      setActionNotice({ kind: 'error', message: `Không thể đánh dấu đã đọc (${code}).` });
    } finally {
      if (activeGen === generationRef.current) setBusyId('');
    }
  }

  /**
   * Gửi xác nhận tiếp nhận sự kiện (`POST /events/{id}/ack`), giữ nguyên `Notification.readAt`.
   * Input
   * Param: eventId — UUID sự kiện trong workspace.
   */
  async function handleAckEvent(eventId: string): Promise<void> {
    if (busyId || offline) return;
    const activeGen = generationRef.current;
    setBusyId(eventId);
    setActionNotice(null);
    try {
      const updated = await ackEventApi({ workspaceId, session, eventId });
      if (activeGen !== generationRef.current) return;
      refresh();
      setEventState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map(
            /** Giữ đầy đủ lifecycle khi ACK idempotent trả về Event đã Resolve. */
            (event) => mergeEventMutation(event, updated),
          ),
        };
      });
      setActionNotice({
        kind: 'success',
        message: updated.idempotent
          ? 'Sự kiện đã được ACK trước đó; máy chủ giữ nguyên mốc thời gian đầu tiên.'
          : 'Đã xác nhận tiếp nhận (ACK) sự kiện trên máy chủ.',
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (handleMutationBoundary(error)) return;
      const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
      setActionNotice({ kind: 'error', message: `Không thể ACK sự kiện (${code}).` });
    } finally {
      if (activeGen === generationRef.current) setBusyId('');
    }
  }

  /**
   * Đóng sự kiện thủ công (`POST /events/{id}/resolve`) với lý do 1–500 ký tự, không tự xóa lịch sử hoặc re-arm ngưỡng.
   * Input
   * Param: eventId — UUID sự kiện cần đóng.
   */
  async function handleResolveEvent(eventId: string): Promise<void> {
    if (busyId || offline) return;
    const activeGen = generationRef.current;
    setBusyId(eventId);
    setActionNotice(null);
    try {
      const updated = await resolveEventApi({
        workspaceId,
        session,
        eventId,
        reason: resolveReasons[eventId] ?? '',
      });
      if (activeGen !== generationRef.current) return;
      refresh();
      setEventState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map(
            /** Chỉ áp dụng dữ liệu Resolve có revision mới hơn hàng đang hiển thị. */
            (event) => mergeEventMutation(event, updated),
          ),
        };
      });
      setActionNotice({
        kind: 'success',
        message: updated.idempotent
          ? 'Sự kiện đã được Resolve trước đó; máy chủ giữ nguyên lý do đầu tiên.'
          : 'Đã đóng sự kiện (RESOLVED) trên máy chủ.',
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (handleMutationBoundary(error)) return;
      const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
      setActionNotice({
        kind: 'error',
        message: code === 'EVENT_REASON_INVALID'
          ? `Lý do đóng sự kiện cần từ 1 đến ${EVENT_RESOLVE_REASON_MAX_CODE_POINTS} ký tự hợp lệ.`
          : `Không thể Resolve sự kiện (${code}).`,
      });
    } finally {
      if (activeGen === generationRef.current) setBusyId('');
    }
  }

  return (
    <div className="inbox-stack">
      <section className="inbox-panel" aria-labelledby={headingId}>
        <div className="inbox-head">
          <div>
            <span className="inbox-badge inbox-badge-info">HỘP THƯ &amp; SỰ KIỆN</span>
            <h2 id={headingId}>Hộp thư cá nhân &amp; Sự kiện: {workspaceName}</h2>
          </div>
          <button
            type="button"
            className="inbox-btn inbox-btn-ghost"
            disabled={notifState.kind === 'loading' || eventState.kind === 'loading' || offline}
            onClick={refresh}
          >
            Làm mới hộp thư &amp; sự kiện
          </button>
        </div>

        {offline && <p className="inbox-hint" role="status">Đang ngoại tuyến. Hộp thư và sự kiện đã tải có thể đã thay đổi.</p>}

        <div className="inbox-notice inbox-notice-info" role="note">
          <strong>Nguồn sự thật Inbox &amp; tách biệt trạng thái:</strong> Hộp thư cá nhân lưu mọi thông báo hợp lệ ngay cả khi push đang tắt, bị suppress hoặc Android từ chối quyền OS.
          <code>readAt</code> phản ánh thao tác đọc cá nhân trên API và không tự động ACK Event; trạng thái <code>ACCEPTED</code> của FCM không làm thay đổi <code>readAt</code>.
        </div>

        {actionNotice ? (
          <div
            className={`inbox-notice inbox-notice-${actionNotice.kind}`}
            role={actionNotice.kind === 'error' ? 'alert' : 'status'}
          >
            <span>{actionNotice.message}</span>
          </div>
        ) : null}

        <div className="inbox-subsection">
          <h3>1. Hộp thư thông báo cá nhân (Notification.readAt)</h3>
          {notifState.kind === 'loading' ? (
            <p className="inbox-hint" role="status">Đang tải hộp thư cá nhân…</p>
          ) : null}
          {notifState.kind === 'blocked' ? (
            <div className="inbox-notice inbox-notice-blocked" role="status">
              <span className="inbox-badge inbox-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
              <strong>{WB11_BLOCKED_CAPABILITIES.notifications.endpoint}:</strong>{' '}
              <span>{notifState.message}</span>
            </div>
          ) : null}
          {notifState.kind === 'error' ? (
            <div className="inbox-notice inbox-notice-error" role="alert">{notifState.message}</div>
          ) : null}
          {notifState.kind === 'ready' ? (
            notifState.items.length === 0 ? (
              <p className="inbox-hint" role="status">Hộp thư trong workspace này chưa có thông báo nào.</p>
            ) : (
              <ul className="inbox-list">
                {notifState.items.map((item) => (
                  <li key={item.notificationId} className="inbox-item">
                    <div className="inbox-item-head">
                      <span className="inbox-badge">{item.kind}</span>
                      <span className="inbox-badge">{item.target.type}</span>
                      <span className={`inbox-badge ${item.readAt ? 'inbox-badge-info' : 'inbox-badge-blocked'}`}>
                        {item.readAt ? `Đã đọc · ${formatUtcLabel(item.readAt, displayTimezone)}` : 'Chưa đọc (readAt = null)'}
                      </span>
                    </div>
                    <p className="inbox-item-text">{item.text}</p>
                    <p className="inbox-hint">
                      Tạo lúc: {formatUtcLabel(item.createdAt, displayTimezone)}
                      {item.pushTestStatus ? ` · Push test: ${item.pushTestStatus.status} (${item.pushTestStatus.attemptCount}/4)` : ''}
                    </p>
                    {!item.readAt ? (
                      <div className="inbox-actions">
                        <button
                          type="button"
                          className="inbox-btn inbox-btn-secondary"
                          disabled={busyId === item.notificationId || offline}
                          onClick={
                            /** Gọi POST /notifications/{id}/read để ghi nhận readAt cá nhân. */
                            () => void handleMarkRead(item.notificationId)
                          }
                        >
                          {busyId === item.notificationId ? 'Đang cập nhật…' : 'Đánh dấu đã đọc'}
                        </button>
                      </div>
                    ) : null}
                  </li>
                ))}
              </ul>
            )
          ) : null}
          <InboxPagination cursors={notificationCursors} next={notifState.kind === 'ready' ? notifState.nextCursor : null}
            offline={offline} onChange={
              /** Đổi trang của riêng hộp thư, giữ nguyên cursor Event. */
              (cursors) => {
                readRequestRef.current?.abort();
                setNotifState({ kind: 'loading' });
                setNotificationCursors(cursors);
              }
            } />
        </div>

        <div className="inbox-subsection">
          <h3>2. Sự kiện workspace (OPEN / ACKNOWLEDGED / RESOLVED)</h3>
          {eventState.kind === 'loading' ? (
            <p className="inbox-hint" role="status">Đang tải danh sách sự kiện…</p>
          ) : null}
          {eventState.kind === 'blocked' ? (
            <div className="inbox-notice inbox-notice-blocked" role="status">
              <span className="inbox-badge inbox-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
              <strong>{WB11_BLOCKED_CAPABILITIES.events.endpoint}:</strong>{' '}
              <span>{eventState.message}</span>
            </div>
          ) : null}
          {eventState.kind === 'error' ? (
            <div className="inbox-notice inbox-notice-error" role="alert">{eventState.message}</div>
          ) : null}
          {eventState.kind === 'ready' ? (
            eventState.items.length === 0 ? (
              <p className="inbox-hint" role="status">Chưa có sự kiện nào trong phạm vi quyền của bạn ở workspace này.</p>
            ) : (
              <ul className="inbox-list">
                {eventState.items.map((ev) => (
                  <li key={ev.eventId} className="inbox-item">
                    <div className="inbox-item-head">
                      <span className="inbox-badge">{ev.severity}</span>
                      <span className="inbox-badge inbox-badge-info">{ev.state}</span>
                      <span className="inbox-mono inbox-hint">rev {ev.revision}</span>
                    </div>
                    {ev.eventType === 'RULE_RATE_LIMITED' && (
                      <p className="inbox-item-text">
                        <strong>RULE_RATE_LIMITED</strong> · {describeRuleRateLimit(ev)} Các bước chưa gửi bị chặn.
                        Chủ Rule cần kiểm tra trước khi bật lại.
                      </p>
                    )}
                    <p className="inbox-hint">
                      Tạo lúc: {formatUtcLabel(ev.createdAt, displayTimezone)}
                      {ev.acknowledgedAt ? ` · ACK: ${formatUtcLabel(ev.acknowledgedAt, displayTimezone)}` : ''}
                      {ev.resolvedAt ? ` · Resolve: ${formatUtcLabel(ev.resolvedAt, displayTimezone)}` : ''}
                    </p>
                    {ev.resolutionReason ? (
                      <p className="inbox-item-text">Lý do đóng: {ev.resolutionReason}</p>
                    ) : null}
                    {ev.state !== 'RESOLVED' ? (
                      <div className="inbox-resolve-row">
                        {ev.state === 'OPEN' ? (
                          <button
                            type="button"
                            className="inbox-btn inbox-btn-secondary"
                            disabled={busyId === ev.eventId || offline}
                            onClick={
                              /** Chỉ gửi Event ACK; không thay đổi readAt hoặc re-arm threshold. */
                              () => void handleAckEvent(ev.eventId)
                            }
                          >
                            Xác nhận (ACK)
                          </button>
                        ) : null}
                        <input
                          type="text"
                          className="inbox-input"
                          aria-label={`Lý do đóng sự kiện ${ev.eventId}`}
                          placeholder={`Lý do Resolve (1–${EVENT_RESOLVE_REASON_MAX_CODE_POINTS} ký tự)`}
                          value={resolveReasons[ev.eventId] ?? ''}
                          onChange={
                            /** Lưu nháp lý do resolve theo từng eventId. */
                            (e) => setResolveReasons((prev) => ({ ...prev, [ev.eventId]: e.target.value }))
                          }
                        />
                        <button
                          type="button"
                          className="inbox-btn inbox-btn-primary"
                          disabled={busyId === ev.eventId || offline}
                          onClick={
                            /** Đóng sự kiện thủ công với lý do bắt buộc. */
                            () => void handleResolveEvent(ev.eventId)
                          }
                        >
                          Đóng sự kiện (Resolve)
                        </button>
                      </div>
                    ) : null}
                  </li>
                ))}
              </ul>
            )
          ) : null}
          <InboxPagination cursors={eventCursors} next={eventState.kind === 'ready' ? eventState.nextCursor : null}
            offline={offline} onChange={
              /** Đổi trang của riêng sự kiện, giữ nguyên cursor thông báo. */
              (cursors) => {
                readRequestRef.current?.abort();
                setEventState({ kind: 'loading' });
                setEventCursors(cursors);
              }
            } />
        </div>
      </section>
    </div>
  );
}
