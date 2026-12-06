import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import type { SessionMetadata } from '../auth/api';
import { formatUtcLabel } from '../preferences/timezoneFormatter';
import { isContractUuid, WorkspaceApiError } from '../workspace/workspaceApi';
import {
  ackEventApi,
  getEventDetailApi,
  getNotificationDetailApi,
  listEventsApi,
  listNotificationsApi,
  markNotificationReadApi,
  resolveEventApi,
} from './inboxApi';
import {
  EVENT_RESOLVE_REASON_MAX_CODE_POINTS,
  INBOX_DEFAULT_LIMIT,
  INBOX_MAX_LIMIT,
  WB11_BLOCKED_CAPABILITIES,
  type EventDto,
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
  | {
    kind: 'ready';
    items: NotificationDto[];
    nextCursor: string | null;
    frozenFrom?: string;
    frozenTo?: string;
    frozenLimit: number;
  };

type EventsLoadState =
  | { kind: 'loading' }
  | { kind: 'blocked'; message: string }
  | { kind: 'error'; message: string }
  | {
    kind: 'ready';
    items: EventDto[];
    nextCursor: string | null;
    frozenFrom?: string;
    frozenTo?: string;
    frozenLimit: number;
  };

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
  const [filterFrom, setFilterFrom] = useState<string>('');
  const [filterTo, setFilterTo] = useState<string>('');
  const [filterLimit, setFilterLimit] = useState<number>(INBOX_DEFAULT_LIMIT);
  const [appliedFilters, setAppliedFilters] = useState<{ from?: string; to?: string; limit: number }>({
    limit: INBOX_DEFAULT_LIMIT,
  });
  const [loadingMoreNotif, setLoadingMoreNotif] = useState<boolean>(false);
  const [loadingMoreEvents, setLoadingMoreEvents] = useState<boolean>(false);
  const [lookupNotificationId, setLookupNotificationId] = useState<string>('');
  const [selectedNotification, setSelectedNotification] = useState<NotificationDto | null>(null);
  const [selectedEventDetail, setSelectedEventDetail] = useState<EventDto | null>(null);
  const [detailError, setDetailError] = useState<string | null>(null);
  const [loadingDetail, setLoadingDetail] = useState<boolean>(false);
  const [eventMutationBlocked, setEventMutationBlocked] = useState<string | null>(null);

  const headingId = useId();
  const generationRef = useRef(0);
  const scopeKey = `${session.contextId}:${workspaceId}:${currentUserId}`;

  /** Kiểm tra lỗi auth/CSRF 401/403/409 để đẩy về guard đăng nhập chung. */
  function isAuthBoundaryError(error: unknown): boolean {
    return error instanceof WorkspaceApiError
      && [401, 409].includes(error.status)
      && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'PASSWORD_CHANGE_REQUIRED', 'CSRF_INVALID', 'AUTH_CONTEXT_MISMATCH'].includes(error.code);
  }

  /** Tải song song hộp thư cá nhân và danh sách sự kiện của workspace hiện hành, hủy sạch khi đổi scope/account. */
  useEffect(() => {
    generationRef.current += 1;
    const activeGen = generationRef.current;
    const controller = new AbortController();

    setNotifState({ kind: 'loading' });
    setEventState({ kind: 'loading' });
    setActionNotice(null);
    setBusyId('');
    setSelectedNotification(null);
    setSelectedEventDetail(null);
    setDetailError(null);
    setEventMutationBlocked(null);

    /** Đọc đồng thời `GET /notifications` và `GET /events` nhưng xử lý lỗi độc lập từng khối. */
    async function loadInboxAndEvents(): Promise<void> {
      const requestFilter = {
        ...(appliedFilters.from ? { from: appliedFilters.from } : {}),
        ...(appliedFilters.to ? { to: appliedFilters.to } : {}),
        limit: appliedFilters.limit,
      };
      const [notifRes, eventRes] = await Promise.allSettled([
        listNotificationsApi({ workspaceId, session, currentUserId, ...requestFilter, signal: controller.signal }),
        listEventsApi({ workspaceId, session, ...requestFilter, signal: controller.signal }),
      ]);
      if (controller.signal.aborted || activeGen !== generationRef.current) return;

      for (const res of [notifRes, eventRes]) {
        if (res.status === 'rejected' && isAuthBoundaryError(res.reason)) {
          onAuthError((res.reason as WorkspaceApiError).code);
          return;
        }
      }

      if (notifRes.status === 'fulfilled') {
        setNotifState({
          kind: 'ready',
          items: notifRes.value.items,
          nextCursor: notifRes.value.nextCursor,
          frozenFrom: appliedFilters.from,
          frozenTo: appliedFilters.to,
          frozenLimit: appliedFilters.limit,
        });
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
        setEventState({
          kind: 'ready',
          items: eventRes.value.items,
          nextCursor: eventRes.value.nextCursor,
          frozenFrom: appliedFilters.from,
          frozenTo: appliedFilters.to,
          frozenLimit: appliedFilters.limit,
        });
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
    return () => {
      controller.abort();
    };
  }, [scopeKey, reloadNonce, appliedFilters, workspaceId, currentUserId, session, onAuthError]);

  /** Áp dụng bộ lọc `from` / `to` / `limit` cho danh sách thông báo và sự kiện, reset con trỏ phân trang. */
  function handleApplyFilters(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    setAppliedFilters({
      from: filterFrom.trim() || undefined,
      to: filterTo.trim() || undefined,
      limit: Math.max(1, Math.min(INBOX_MAX_LIMIT, filterLimit || INBOX_DEFAULT_LIMIT)),
    });
  }

  /** Xóa bộ lọc thời gian và quay về trang mặc định 20 bản ghi. */
  function handleClearFilters(): void {
    setFilterFrom('');
    setFilterTo('');
    setFilterLimit(INBOX_DEFAULT_LIMIT);
    setAppliedFilters({ limit: INBOX_DEFAULT_LIMIT });
  }

  /** Tải trang tiếp theo của hộp thư cá nhân bằng `nextCursor` đã đóng băng bộ lọc (`batch3-workspace-reads`). */
  async function handleLoadMoreNotifications(): Promise<void> {
    if (notifState.kind !== 'ready' || !notifState.nextCursor || loadingMoreNotif || offline) return;
    const activeGen = generationRef.current;
    setLoadingMoreNotif(true);
    try {
      const page = await listNotificationsApi({
        workspaceId,
        session,
        currentUserId,
        cursor: notifState.nextCursor,
        ...(notifState.frozenFrom ? { from: notifState.frozenFrom } : {}),
        ...(notifState.frozenTo ? { to: notifState.frozenTo } : {}),
        limit: notifState.frozenLimit,
      });
      if (activeGen !== generationRef.current) return;
      setNotifState((prev) => {
        if (prev.kind !== 'ready') return prev;
        const existingIds = new Set(prev.items.map((item) => item.notificationId));
        return {
          ...prev,
          items: [...prev.items, ...page.items.filter((item) => !existingIds.has(item.notificationId))],
          nextCursor: page.nextCursor,
        };
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
      setActionNotice({ kind: 'error', message: `Không thể tải thêm thông báo (${code}).` });
    } finally {
      if (activeGen === generationRef.current) setLoadingMoreNotif(false);
    }
  }

  /** Tải trang tiếp theo của danh sách sự kiện bằng `nextCursor` đã đóng băng bộ lọc. */
  async function handleLoadMoreEvents(): Promise<void> {
    if (eventState.kind !== 'ready' || !eventState.nextCursor || loadingMoreEvents || offline) return;
    const activeGen = generationRef.current;
    setLoadingMoreEvents(true);
    try {
      const page = await listEventsApi({
        workspaceId,
        session,
        cursor: eventState.nextCursor,
        ...(eventState.frozenFrom ? { from: eventState.frozenFrom } : {}),
        ...(eventState.frozenTo ? { to: eventState.frozenTo } : {}),
        limit: eventState.frozenLimit,
      });
      if (activeGen !== generationRef.current) return;
      setEventState((prev) => {
        if (prev.kind !== 'ready') return prev;
        const existingIds = new Set(prev.items.map((item) => item.eventId));
        return {
          ...prev,
          items: [...prev.items, ...page.items.filter((item) => !existingIds.has(item.eventId))],
          nextCursor: page.nextCursor,
        };
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
      setActionNotice({ kind: 'error', message: `Không thể tải thêm sự kiện (${code}).` });
    } finally {
      if (activeGen === generationRef.current) setLoadingMoreEvents(false);
    }
  }

  /**
   * Đọc chi tiết thông báo qua `GET /api/v1/notifications/{id}` để đối chiếu quyền và deep-link (`FEAT-TN-047`),
   * không tự ghi `readAt` nếu người dùng chưa bấm nút Đánh dấu đã đọc.
   * Input
   * Param: notificationId — UUID thông báo cần kiểm tra chi tiết.
   */
  async function handleOpenNotificationDetail(notificationId: string): Promise<void> {
    if (loadingDetail || offline) return;
    const trimmed = notificationId.trim();
    if (!isContractUuid(trimmed)) {
      setDetailError('UUID thông báo không đúng định dạng (FEAT-TN-047).');
      return;
    }
    const activeGen = generationRef.current;
    setLoadingDetail(true);
    setDetailError(null);
    setSelectedEventDetail(null);
    try {
      const detail = await getNotificationDetailApi({
        workspaceId,
        session,
        notificationId: trimmed,
        currentUserId,
      });
      if (activeGen !== generationRef.current) return;
      setSelectedNotification(detail);
      setNotifState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map((item) => (item.notificationId === detail.notificationId ? detail : item)),
        };
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      setSelectedNotification(null);
      if (error instanceof WorkspaceApiError && error.status === 404) {
        setDetailError('404: Thông báo không tồn tại, không thuộc tài khoản bạn hoặc quyền xem target đã bị thu hồi.');
      } else {
        const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
        setDetailError(`Không thể mở chi tiết thông báo (${code}).`);
      }
    } finally {
      if (activeGen === generationRef.current) setLoadingDetail(false);
    }
  }

  /**
   * Đọc chi tiết Event đích qua `GET /api/v1/events/{id}` khi xem liên kết từ Notification (`FEAT-TN-047` / `038`).
   * Input
   * Param: eventId — UUID sự kiện đích trong notification.
   */
  async function handleOpenEventDetail(eventId: string): Promise<void> {
    if (loadingDetail || offline) return;
    const activeGen = generationRef.current;
    setLoadingDetail(true);
    setDetailError(null);
    try {
      const ev = await getEventDetailApi({ workspaceId, session, eventId });
      if (activeGen !== generationRef.current) return;
      setSelectedEventDetail(ev);
    } catch (error) {
      if (activeGen !== generationRef.current) return;
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      setSelectedEventDetail(null);
      if (error instanceof WorkspaceApiError && error.status === 404) {
        setDetailError('404: Không thể mở Event đích (sự kiện bị ẩn hoặc đã mất quyền thiết bị/rule).');
      } else {
        const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
        setDetailError(`Không thể tải chi tiết sự kiện (${code}).`);
      }
    } finally {
      if (activeGen === generationRef.current) setLoadingDetail(false);
    }
  }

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
      setNotifState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map((item) => (item.notificationId === updated.notificationId ? updated : item)),
        };
      });
      setActionNotice({
        kind: 'success',
        message: 'Đã cập nhật mốc readAt trên máy chủ (không làm thay đổi trạng thái ACK của Event).',
      });
    } catch (error) {
      if (activeGen !== generationRef.current) return;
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
      setEventState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map((ev) => (ev.eventId === updated.eventId
            ? {
              ...ev,
              state: updated.state,
              acknowledgedAt: updated.acknowledgedAt,
              acknowledgedBy: updated.acknowledgedBy,
              revision: updated.revision,
              updatedAt: updated.updatedAt,
            }
            : ev)),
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
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      if (error instanceof WorkspaceApiError && error.code === 'ENDPOINT_UNAVAILABLE') {
        setEventMutationBlocked(WB11_BLOCKED_CAPABILITIES.eventAck.reason);
        setActionNotice({ kind: 'error', message: `BLOCKED_DEPENDENCY: ${WB11_BLOCKED_CAPABILITIES.eventAck.reason}` });
      } else {
        const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
        setActionNotice({ kind: 'error', message: `Không thể ACK sự kiện (${code}).` });
      }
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
      setEventState((prev) => {
        if (prev.kind !== 'ready') return prev;
        return {
          ...prev,
          items: prev.items.map((ev) => (ev.eventId === updated.eventId
            ? {
              ...ev,
              state: updated.state,
              acknowledgedAt: updated.acknowledgedAt,
              acknowledgedBy: updated.acknowledgedBy,
              resolvedAt: updated.resolvedAt,
              resolvedBy: updated.resolvedBy,
              resolutionReason: updated.resolutionReason,
              revision: updated.revision,
              updatedAt: updated.updatedAt,
            }
            : ev)),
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
      if (isAuthBoundaryError(error)) {
        onAuthError((error as WorkspaceApiError).code);
        return;
      }
      if (error instanceof WorkspaceApiError && error.code === 'ENDPOINT_UNAVAILABLE') {
        setEventMutationBlocked(WB11_BLOCKED_CAPABILITIES.eventResolve.reason);
        setActionNotice({ kind: 'error', message: `BLOCKED_DEPENDENCY: ${WB11_BLOCKED_CAPABILITIES.eventResolve.reason}` });
      } else {
        const code = error instanceof WorkspaceApiError ? error.code : 'NETWORK_ERROR';
        setActionNotice({
          kind: 'error',
          message: code === 'EVENT_REASON_INVALID'
            ? `Lý do đóng sự kiện cần từ 1 đến ${EVENT_RESOLVE_REASON_MAX_CODE_POINTS} ký tự hợp lệ.`
            : `Không thể Resolve sự kiện (${code}).`,
        });
      }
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
            onClick={
              /** Tải lại trạng thái authoritative của Inbox và Events từ backend. */
              () => setReloadNonce((prev) => prev + 1)
            }
          >
            Làm mới hộp thư &amp; sự kiện
          </button>
        </div>

        <div className="inbox-notice inbox-notice-info" role="note">
          <strong>Nguồn sự thật Inbox &amp; tách biệt trạng thái:</strong> Hộp thư cá nhân lưu mọi thông báo hợp lệ ngay cả khi push đang tắt, bị suppress hoặc Android từ chối quyền OS.
          <code>readAt</code> phản ánh thao tác đọc cá nhân trên API và không tự động ACK Event; trạng thái <code>ACCEPTED</code> của FCM không làm thay đổi <code>readAt</code>.
        </div>

        <form className="inbox-filters" onSubmit={handleApplyFilters}>
          <div className="inbox-field">
            <label htmlFor={`${headingId}-from`}>Từ UTC (RFC3339)</label>
            <input
              id={`${headingId}-from`}
              type="text"
              className="inbox-input inbox-mono"
              value={filterFrom}
              placeholder="2026-12-01T00:00:00Z"
              onChange={(e) => setFilterFrom(e.target.value)}
            />
          </div>
          <div className="inbox-field">
            <label htmlFor={`${headingId}-to`}>Đến UTC (RFC3339)</label>
            <input
              id={`${headingId}-to`}
              type="text"
              className="inbox-input inbox-mono"
              value={filterTo}
              placeholder="2026-12-07T00:00:00Z"
              onChange={(e) => setFilterTo(e.target.value)}
            />
          </div>
          <div className="inbox-field">
            <label htmlFor={`${headingId}-limit`}>Số dòng / trang (1–{INBOX_MAX_LIMIT})</label>
            <input
              id={`${headingId}-limit`}
              type="number"
              className="inbox-input"
              min={1}
              max={INBOX_MAX_LIMIT}
              value={filterLimit}
              onChange={(e) => setFilterLimit(Math.max(1, Math.min(INBOX_MAX_LIMIT, Number(e.target.value) || INBOX_DEFAULT_LIMIT)))}
            />
          </div>
          <div className="inbox-actions">
            <button type="submit" className="inbox-btn inbox-btn-secondary" disabled={offline}>
              Áp dụng bộ lọc
            </button>
            <button type="button" className="inbox-btn inbox-btn-ghost" disabled={offline} onClick={handleClearFilters}>
              Xóa bộ lọc
            </button>
          </div>
        </form>

        <div className="inbox-resolve-row" aria-label="Tra cứu thông báo theo UUID (FEAT-TN-047)">
          <input
            type="text"
            className="inbox-input inbox-mono"
            aria-label="UUID thông báo cần mở (FEAT-TN-047)"
            placeholder="Dán UUID thông báo để đối chiếu GET /api/v1/notifications/{id}"
            value={lookupNotificationId}
            onChange={(e) => setLookupNotificationId(e.target.value)}
          />
          <button
            type="button"
            className="inbox-btn inbox-btn-secondary"
            disabled={loadingDetail || offline}
            onClick={() => void handleOpenNotificationDetail(lookupNotificationId)}
          >
            {loadingDetail ? 'Đang kiểm tra…' : 'Mở thông báo theo UUID'}
          </button>
        </div>

        {detailError ? (
          <div className="inbox-notice inbox-notice-error" role="alert">
            <span>{detailError}</span>
          </div>
        ) : null}

        {selectedNotification ? (
          <div className="inbox-detail-card" role="region" aria-label="Chi tiết thông báo (FEAT-TN-047)">
            <div className="inbox-head">
              <strong>Chi tiết thông báo ({selectedNotification.kind})</strong>
              <button type="button" className="inbox-btn inbox-btn-ghost" onClick={() => { setSelectedNotification(null); setSelectedEventDetail(null); }}>
                Đóng chi tiết
              </button>
            </div>
            <dl className="inbox-detail-grid">
              <div><dt>notificationId</dt><dd className="inbox-mono">{selectedNotification.notificationId}</dd></div>
              <div><dt>Đích điều hướng (target)</dt><dd className="inbox-mono">{selectedNotification.target.type}:{selectedNotification.target.id}</dd></div>
              <div><dt>readAt ({displayTimezone})</dt><dd>{selectedNotification.readAt ? formatUtcLabel(selectedNotification.readAt, displayTimezone) : 'null (chưa đọc)'}</dd></div>
              <div><dt>revision</dt><dd className="inbox-mono">rev {selectedNotification.revision}</dd></div>
              {selectedNotification.pushTestStatus ? (
                <div className="inbox-field">
                  <dt>Trạng thái PUSH_TEST</dt>
                  <dd>
                    {selectedNotification.pushTestStatus.status} ({selectedNotification.pushTestStatus.attemptCount}/4)
                    {selectedNotification.pushTestStatus.reasonCode ? ` · ${selectedNotification.pushTestStatus.reasonCode}` : ''}
                  </dd>
                </div>
              ) : null}
            </dl>
            <div className="inbox-actions">
              {selectedNotification.target.type === 'EVENT' ? (
                <button
                  type="button"
                  className="inbox-btn inbox-btn-secondary"
                  disabled={loadingDetail || offline}
                  onClick={() => void handleOpenEventDetail(selectedNotification.target.id)}
                >
                  Xem Event gốc (GET /events/id)
                </button>
              ) : null}
              {!selectedNotification.readAt ? (
                <button
                  type="button"
                  className="inbox-btn inbox-btn-primary"
                  disabled={busyId === selectedNotification.notificationId || offline}
                  onClick={() => void handleMarkRead(selectedNotification.notificationId)}
                >
                  Đánh dấu đã đọc
                </button>
              ) : null}
            </div>
            {selectedEventDetail ? (
              <div className="inbox-notice inbox-notice-info" role="status">
                <strong>Event gốc:</strong> <span className="inbox-mono">{selectedEventDetail.eventType}</span> ·{' '}
                <span>{selectedEventDetail.severity}</span> · <strong>{selectedEventDetail.state}</strong> (rev {selectedEventDetail.revision}) ·{' '}
                <span>{formatUtcLabel(selectedEventDetail.createdAt, displayTimezone)}</span>
                {selectedEventDetail.resolutionReason ? ` · Lý do đóng: ${selectedEventDetail.resolutionReason}` : ''}
              </div>
            ) : null}
          </div>
        ) : null}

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
                    <div className="inbox-actions">
                      <button
                        type="button"
                        className="inbox-btn inbox-btn-ghost"
                        disabled={loadingDetail || offline}
                        onClick={
                          /** Gọi GET /notifications/{id} kiểm tra chi tiết và target; không tự đánh dấu đã đọc. */
                          () => void handleOpenNotificationDetail(item.notificationId)
                        }
                      >
                        Xem chi tiết
                      </button>
                      {!item.readAt ? (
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
                      ) : null}
                    </div>
                  </li>
                ))}
              </ul>
            )
          ) : null}
          {notifState.kind === 'ready' && notifState.nextCursor ? (
            <div className="inbox-actions">
              <button
                type="button"
                className="inbox-btn inbox-btn-secondary"
                disabled={loadingMoreNotif || offline}
                onClick={() => void handleLoadMoreNotifications()}
              >
                {loadingMoreNotif ? 'Đang tải thêm…' : 'Tải thêm thông báo'}
              </button>
            </div>
          ) : null}
        </div>

        <div className="inbox-subsection">
          <h3>2. Sự kiện workspace (OPEN / ACKNOWLEDGED / RESOLVED)</h3>
          {eventMutationBlocked ? (
            <div className="inbox-notice inbox-notice-blocked" role="status">
              <span className="inbox-badge inbox-badge-blocked">BLOCKED_DEPENDENCY</span>{' '}
              <span>{eventMutationBlocked}</span>
            </div>
          ) : null}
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
          {eventState.kind === 'ready' && eventState.nextCursor ? (
            <div className="inbox-actions">
              <button
                type="button"
                className="inbox-btn inbox-btn-secondary"
                disabled={loadingMoreEvents || offline}
                onClick={() => void handleLoadMoreEvents()}
              >
                {loadingMoreEvents ? 'Đang tải thêm…' : 'Tải thêm sự kiện'}
              </button>
            </div>
          ) : null}
        </div>
      </section>
    </div>
  );
}
