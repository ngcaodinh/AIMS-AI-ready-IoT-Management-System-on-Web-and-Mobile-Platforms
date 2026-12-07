import { useEffect, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { listEventsApi } from '../inbox/inboxApi.ts';
import { describeRuleRateLimit, type EventDto } from '../inbox/inboxContract.ts';
import { formatUtcLabel } from '../preferences/timezoneFormatter.ts';

interface RateDiagnosticProps {
  ruleId: string;
  workspaceId: string;
  session: SessionMetadata;
  revision: number;
  displayTimezone: string;
  offline: boolean;
}

/**
 * Hiển thị chẩn đoán ERROR_DISABLED cạnh lịch sử bằng Event đã commit và kiểm quyền riêng.
 * Input
 * Param: props — phạm vi Rule, revision hiện tại và múi giờ hiển thị.
 */
export function RuleRateDiagnostic({ ruleId, workspaceId, session, revision, displayTimezone, offline }: RateDiagnosticProps) {
  const [event, setEvent] = useState<EventDto | null>(null);

  /** Đọc các Event gần đây khi Rule bị khóa hoặc revision đổi; dùng hộp thư nếu không có chẩn đoán trong trang. */
  useEffect(() => {
    if (offline) return;
    const controller = new AbortController();
    setEvent(null);
    void listEventsApi({ workspaceId, session, limit: 100, signal: controller.signal }).then(
      /** Lấy chẩn đoán gần nhất của chính Rule đã khóa trong danh sách giảm dần. */
      (page) => {
        if (controller.signal.aborted) return;
        setEvent(page.items.find(
          /** Không suy diễn từ Event của Rule hay loại nguồn khác. */
          (item) => item.ruleId === ruleId && item.eventType === 'RULE_RATE_LIMITED',
        ) ?? null);
      },
      /** Giữ hướng dẫn chung khi Event chưa khả dụng hoặc quyền đọc đã đổi. */
      () => {
        if (!controller.signal.aborted) setEvent(null);
      },
    );
    /** Hủy tải khi chuyển Rule hoặc đổi phạm vi phiên. */
    return () => controller.abort();
  }, [workspaceId, session, ruleId, revision, offline]);

  return (
    <div className="rule-inline-error" role="status">
      <p>Rule đang ở <strong>ERROR_DISABLED</strong>. Chủ Rule cần xác nhận đã kiểm tra trước khi bật lại.</p>
      {event ? (
        <p>
          <code>{event.eventType}</code> · {formatUtcLabel(event.createdAt, displayTimezone)} · {describeRuleRateLimit(event)}
          {' '}Xem các bước chưa gửi đã bị chặn trong lịch sử thực thi.
        </p>
      ) : <p>Kiểm tra hộp thư sự kiện và lý do các bước bị hủy trong lịch sử.</p>}
    </div>
  );
}
