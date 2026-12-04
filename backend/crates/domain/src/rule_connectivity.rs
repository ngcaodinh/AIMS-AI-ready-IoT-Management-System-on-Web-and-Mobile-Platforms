//! Quyết định intake FEAT-TN-027 cho transition đã xác thực và commit.

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

use crate::rule_condition::Connectivity;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    OnlineToOffline,
    OfflineToOnline,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConnectivityTransition {
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub from: Connectivity,
    pub to: Connectivity,
    pub occurred_at: DateTime<Utc>,
    pub presence_version: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConnectivityFence {
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub current: Connectivity,
    pub presence_version: i64,
    /// Adapter xác nhận từ maintenance epoch lúc transition và guard hiện tại.
    pub planned_maintenance: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectivityDecision {
    Evaluate,
    DirectionMismatch,
    SkippedStaleTrigger,
    SkippedStateStale,
    SkippedMaintenance,
    Quarantined,
}

/**
 * Xác định transition có thể chuyển sang evaluator trước admission hay không.
 * Input
 * Param: expected — hướng của trigger đã pin.
 * Param: transition — sự kiện do journal/outbox đã commit cung cấp.
 * Param: fence — scope binding và trạng thái đọc dưới fence hiện hành.
 * Param: `processed_at` — đồng hồ server sau khi kiểm scope.
 * Output: quyết định intake; caller vẫn phải kiểm quyền và ghi receipt atomically.
 */
#[must_use]
pub fn evaluate_transition(
    expected: Direction,
    transition: ConnectivityTransition,
    fence: ConnectivityFence,
    processed_at: DateTime<Utc>,
) -> ConnectivityDecision {
    if (transition.workspace_id, transition.device_id) != (fence.workspace_id, fence.device_id)
        || transition.occurred_at > processed_at
        || transition.presence_version <= 0
        || fence.presence_version < transition.presence_version
        || (fence.presence_version == transition.presence_version && fence.current != transition.to)
    {
        return ConnectivityDecision::Quarantined;
    }
    let direction = match (transition.from, transition.to) {
        (Connectivity::Online, Connectivity::Offline) => Direction::OnlineToOffline,
        (Connectivity::Offline, Connectivity::Online) => Direction::OfflineToOnline,
        (Connectivity::Unknown, Connectivity::Online) => {
            return ConnectivityDecision::DirectionMismatch;
        }
        _ => return ConnectivityDecision::Quarantined,
    };
    if direction != expected {
        return ConnectivityDecision::DirectionMismatch;
    }
    if processed_at - transition.occurred_at > TimeDelta::seconds(30) {
        return ConnectivityDecision::SkippedStaleTrigger;
    }
    // Một version mới hơn có thể đã đổi trạng thái rồi quay lại; không mở lại trigger cũ.
    if fence.presence_version != transition.presence_version {
        return ConnectivityDecision::SkippedStateStale;
    }
    if fence.planned_maintenance {
        return ConnectivityDecision::SkippedMaintenance;
    }
    ConnectivityDecision::Evaluate
}
