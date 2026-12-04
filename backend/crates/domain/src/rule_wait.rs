//! Đồng hồ WAIT dùng chung cho job FEAT-TN-028 và dự báo FEAT-TN-029.

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WaitError {
    InvalidDuration,
    TimestampOverflow,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WaitDecision {
    Pending,
    Ready,
    CancelledDeadline,
}

/// Cùng identity và generation của job WAITING trước và sau khi worker giữ fence DB.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WaitClaim {
    pub workspace_id: Uuid,
    pub execution_id: Uuid,
    pub action_index: u8,
    pub rule_generation: i64,
    pub lease_generation: i64,
}

pub struct LockedWait {
    pub claim: WaitClaim,
    pub due_at: DateTime<Utc>,
    pub deadline: DateTime<Utc>,
    pub lease_until: DateTime<Utc>,
    /// Cùng scope, predecessor hợp lệ và quyền/current version đã kiểm lại dưới khóa.
    pub execution_permitted: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WaitCompletion {
    ObsoleteClaim,
    CancelledGuard,
    Timing(WaitDecision),
}

/**
 * Kiểm lease và guard hiện hành trước khi tiến WAIT theo dueAt bền vững.
 * Input
 * Param: claim — scope và epoch đã cấp trước đó cho worker.
 * Param: locked — dữ liệu job WAITING, execution và quyền đã đọc cùng fence hiện hành.
 * Param: checked_at — clock server sau khi lấy khóa, dùng chung cho lease và deadline.
 * Output: claim lỗi thời là no-op, quyền mất chặn execution, hoặc kết quả kiểm thời gian.
 */
#[must_use]
pub fn check_wait_completion(
    claim: WaitClaim,
    locked: &LockedWait,
    checked_at: DateTime<Utc>,
) -> WaitCompletion {
    if claim != locked.claim
        || claim.lease_generation <= 0
        || claim.rule_generation <= 0
        || checked_at >= locked.lease_until
    {
        return WaitCompletion::ObsoleteClaim;
    }
    if !locked.execution_permitted {
        return WaitCompletion::CancelledGuard;
    }
    WaitCompletion::Timing(check_wait(locked.due_at, locked.deadline, checked_at))
}

/**
 * Tính thời điểm đến hạn để lưu khi action vào WAITING hoặc chiếu trên đồng hồ dry-run.
 * Input
 * Param: `entered_at` — thời điểm WAIT bắt đầu sau khi predecessor đã quyết định.
 * Param: seconds — thời lượng đã pin cho action.
 * Output: `dueAt` gốc; execution deadline vẫn được kiểm riêng.
 * # Errors
 * thời lượng ngoài 5–600 giây hoặc timestamp vượt miền.
 */
pub fn wait_due_at(entered_at: DateTime<Utc>, seconds: u16) -> Result<DateTime<Utc>, WaitError> {
    if !(5..=600).contains(&seconds) {
        return Err(WaitError::InvalidDuration);
    }
    entered_at
        .checked_add_signed(TimeDelta::seconds(i64::from(seconds)))
        .ok_or(WaitError::TimestampOverflow)
}

/**
 * Kiểm hạn WAIT từ các instant đã lưu, ưu tiên deadline tuyệt đối khi hai hạn trùng nhau.
 * Input
 * Param: `due_at` — hạn gốc lúc vào WAITING.
 * Param: `execution_deadline` — mốc tuyệt đối đã pin khi admission.
 * Param: `checked_at` — đồng hồ server dưới lease hiện hành hoặc đồng hồ mô phỏng.
 * Output: tiếp tục chờ, đủ thời điểm thử qua guard, hoặc hủy vì deadline.
 */
#[must_use]
pub fn check_wait(
    due_at: DateTime<Utc>,
    execution_deadline: DateTime<Utc>,
    checked_at: DateTime<Utc>,
) -> WaitDecision {
    if checked_at >= execution_deadline {
        WaitDecision::CancelledDeadline
    } else if checked_at >= due_at {
        WaitDecision::Ready
    } else {
        WaitDecision::Pending
    }
}
