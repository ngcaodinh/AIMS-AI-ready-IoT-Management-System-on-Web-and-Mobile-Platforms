//! Chính sách quyết định và kết thúc execution theo FEAT-TN-032/034/036.

use chrono::{DateTime, TimeDelta, Utc};

/// Giới hạn số execution đang RUNNING hoặc WAITING của một workspace theo FEAT032.
pub const WORKSPACE_EXECUTION_CAP: i64 = 10;
/// Cửa sổ trượt theo đồng hồ server, tính bằng giây theo FEAT036.
pub const RATE_WINDOW: TimeDelta = TimeDelta::seconds(60);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExecutionRateKind {
    Execution,
    Command,
}

impl ExecutionRateKind {
    /// Trả loại admission giao với rate ledger, không dùng cho manual hoặc integration command.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Execution => "EXECUTION",
            Self::Command => "COMMAND",
        }
    }

    /// Trả số lượt admission tối đa của loại này trong cửa sổ FEAT036.
    #[must_use]
    pub const fn cap(self) -> i64 {
        match self {
            Self::Execution => 5,
            Self::Command => 20,
        }
    }
}

/**
 * Chọn thời điểm đếm sau khi lấy khóa rule để đồng hồ lùi không mở quota.
 * Input: observed_at là giờ DB dưới khóa; last_admitted_at là mốc mới nhất của rule.
 * Output: cận dưới loại trừ và cận trên bao gồm của cửa sổ theo UTC.
 */
#[must_use]
pub fn rate_bounds(
    observed_at: DateTime<Utc>,
    last_admitted_at: Option<DateTime<Utc>>,
) -> (DateTime<Utc>, DateTime<Utc>) {
    let upper = observed_at.max(last_admitted_at.unwrap_or(observed_at));
    (upper - RATE_WINDOW, upper)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CapacityDecision {
    Available,
    SkippedBusy,
    SkippedWorkspaceCap,
    Reconciling,
}

/**
 * Phân loại quota dưới khóa workspace sau bước dedupe; không dùng counter lệch làm authority.
 * Input: rule_busy là trạng thái active của rule; recorded và actual là counter và số row active.
 * Output: quyền tiếp tục kiểm admission, lý do skip, hoặc yêu cầu reconcile trước khi thử lại.
 */
#[must_use]
pub const fn execution_capacity(rule_busy: bool, recorded: i64, actual: i64) -> CapacityDecision {
    if recorded != actual || actual < 0 || actual > WORKSPACE_EXECUTION_CAP {
        CapacityDecision::Reconciling
    } else if rule_busy {
        CapacityDecision::SkippedBusy
    } else if actual == WORKSPACE_EXECUTION_CAP {
        CapacityDecision::SkippedWorkspaceCap
    } else {
        CapacityDecision::Available
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailurePolicy {
    Stop,
    Continue,
}

/// Phân loại đã được ghi bền vững cho một action, độc lập với trạng thái Command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionDecision {
    Succeeded,
    KnownFailure,
    TargetCancelled,
    ExecutionCancelled,
    Unknown,
    PolicyPropagation,
}

impl ActionDecision {
    /// Xác định kết quả nào cho phép xét bước kế dưới guard mới của FEAT031.
    #[must_use]
    pub const fn allows_successor(self, policy: FailurePolicy) -> bool {
        match self {
            Self::Succeeded => true,
            Self::KnownFailure | Self::TargetCancelled => matches!(policy, FailurePolicy::Continue),
            Self::ExecutionCancelled | Self::Unknown | Self::PolicyPropagation => false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TerminalExecution {
    Succeeded,
    Partial(usize),
    Failed(usize),
    Cancelled(usize),
    NeedsAttention(usize),
}

/**
 * Chọn trạng thái cuối và vị trí nguyên nhân trên timeline đã quyết định theo FEAT034.
 * Input: policy pin lúc admission; actions theo index, gồm các bước hủy do lan truyền nếu có.
 * Output: trạng thái cuối có index nguyên nhân; timeline rỗng hoặc chỉ có lan truyền bị từ chối.
 */
#[must_use]
pub fn terminal_execution(
    policy: FailurePolicy,
    actions: &[ActionDecision],
) -> Option<TerminalExecution> {
    use ActionDecision::{ExecutionCancelled, KnownFailure, Succeeded, TargetCancelled, Unknown};

    let first = |decision| actions.iter().position(|current| *current == decision);
    if let Some(index) = first(Unknown) {
        return Some(TerminalExecution::NeedsAttention(index));
    }
    if let Some(index) = first(ExecutionCancelled) {
        return Some(TerminalExecution::Cancelled(index));
    }
    if policy == FailurePolicy::Stop {
        // Bước STOP đầu tiên là nguyên nhân; các bước bị hủy theo policy không được tham gia.
        if let Some((index, result)) = actions
            .iter()
            .enumerate()
            .find(|(_, result)| matches!(result, KnownFailure | TargetCancelled))
        {
            return Some(if *result == KnownFailure {
                TerminalExecution::Failed(index)
            } else {
                TerminalExecution::Cancelled(index)
            });
        }
    }

    let has_success = first(Succeeded).is_some();
    if let Some(index) = first(KnownFailure) {
        return Some(if has_success {
            TerminalExecution::Partial(index)
        } else {
            TerminalExecution::Failed(index)
        });
    }
    if let Some(index) = first(TargetCancelled) {
        return Some(if has_success {
            TerminalExecution::Partial(index)
        } else {
            TerminalExecution::Cancelled(index)
        });
    }
    (!actions.is_empty() && actions.iter().all(|action| *action == Succeeded))
        .then_some(TerminalExecution::Succeeded)
}
