//! FEAT-033: quyết định ưu tiên trên snapshot của cùng actuator đã khóa.

use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::command_admission::{
    AdmissionDecision, AdmissionFacts, PersistedAdmission, decide_admission,
};

/// Thứ tự phục vụ cố định của hàng automation trước tie-break thời gian và ID.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub enum AutomationPriority {
    High,
    Normal,
    Low,
}

/// Khóa sort tăng dần, lấy thời gian và ID đã lưu cho cùng actuator.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub struct AutomationOrder {
    pub priority: AutomationPriority,
    pub created_at: DateTime<Utc>,
    pub job_id: Uuid,
}

/// Tình trạng lệnh đang chiếm slot theo ledger đã khóa.
#[derive(Clone, Copy)]
pub enum ActuatorOccupancy {
    Idle,
    AutomationAdmitted(Uuid),
    InFlight,
}

/// Kết quả admission và thay đổi phải stage trong cùng transaction.
#[derive(Debug, PartialEq, Eq)]
pub enum ManualAdmission<'a, T> {
    Unchanged(AdmissionDecision<'a, T>),
    Admit {
        expires_at_ms: i64,
        manual_epoch: i64,
        cancel_pending_command_id: Option<Uuid>,
    },
    EpochExhausted,
}

/// Param: facts — guard 016 đã khóa, gồm cả unresolved actuator ngoài command đang giữ slot.
/// Param: occupancy — chỉ ADMITTED automation có thể hủy; DISPATCHING và lệnh đang chờ khác giữ slot.
/// Param: manual_epoch — epoch hiện hành từ ActuatorState; caller stage quyết định cùng intent/outbox.
#[must_use]
pub fn decide_manual_admission<'a, T>(
    now_ms: i64,
    digest: &[u8; 32],
    persisted: Option<PersistedAdmission<'a, T>>,
    mut facts: AdmissionFacts,
    occupancy: ActuatorOccupancy,
    manual_epoch: i64,
) -> ManualAdmission<'a, T> {
    facts.actuator_busy |= matches!(occupancy, ActuatorOccupancy::InFlight);
    let admission = decide_admission(now_ms, digest, persisted, facts);
    let AdmissionDecision::Admit { expires_at_ms } = admission else {
        return ManualAdmission::Unchanged(admission);
    };
    let Some(manual_epoch) = manual_epoch.checked_add(1).filter(|_| manual_epoch >= 0) else {
        return ManualAdmission::EpochExhausted;
    };
    ManualAdmission::Admit {
        expires_at_ms,
        manual_epoch,
        cancel_pending_command_id: match occupancy {
            ActuatorOccupancy::AutomationAdmitted(command_id) => Some(command_id),
            _ => None,
        },
    }
}

/// Kiểm snapshot epoch bất biến của target, kể cả sau WAIT và trước khi cancel worker chạy.
/// Các guard khác và claim DISPATCHING vẫn phải hoàn tất trong transaction.
#[must_use]
pub fn automation_epoch_matches(expected: i64, current: i64) -> bool {
    expected >= 0 && current == expected
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Output: guard 016 hợp lệ cho một yêu cầu mới trong fixture.
    fn ready() -> AdmissionFacts {
        AdmissionFacts {
            active: true,
            maintenance: false,
            online: true,
            last_seen_ms: Some(1_000),
            clock_synced: true,
            actuator_busy: false,
        }
    }

    /// Khi manual thắng trước final claim, chỉ epoch target thay đổi và intent cũ bị hủy.
    #[test]
    fn manual_before_dispatching_fences_target() {
        let command = Uuid::from_u128(7);
        assert_eq!(
            decide_manual_admission::<()>(
                1_000,
                &[0; 32],
                None,
                ready(),
                ActuatorOccupancy::AutomationAdmitted(command),
                6
            ),
            ManualAdmission::Admit {
                expires_at_ms: 11_000,
                manual_epoch: 7,
                cancel_pending_command_id: Some(command)
            }
        );
        assert!(!automation_epoch_matches(6, 7));
        assert!(automation_epoch_matches(3, 3));
    }

    /// Khi DISPATCHING thắng, replay giữ response gốc và guard OFFLINE vẫn đứng trước BUSY.
    #[test]
    fn dispatching_wins_without_changing_replay_or_guard_precedence() {
        let digest = [0; 32];
        assert_eq!(
            decide_manual_admission::<()>(
                1_000,
                &digest,
                None,
                ready(),
                ActuatorOccupancy::InFlight,
                6
            ),
            ManualAdmission::Unchanged(AdmissionDecision::Busy)
        );
        let mut offline = ready();
        offline.online = false;
        assert_eq!(
            decide_manual_admission::<()>(
                1_000,
                &digest,
                None,
                offline,
                ActuatorOccupancy::InFlight,
                6
            ),
            ManualAdmission::Unchanged(AdmissionDecision::Offline)
        );
        assert_eq!(
            decide_manual_admission(
                1_000,
                &digest,
                Some(PersistedAdmission {
                    digest: &digest,
                    replay_until_ms: 2_000,
                    original: &7
                }),
                offline,
                ActuatorOccupancy::InFlight,
                6
            ),
            ManualAdmission::Unchanged(AdmissionDecision::Replay(&7))
        );
        assert_eq!(
            decide_manual_admission::<()>(
                1_000,
                &digest,
                None,
                ready(),
                ActuatorOccupancy::Idle,
                i64::MAX
            ),
            ManualAdmission::EpochExhausted
        );
    }

    /// Priority luôn đứng trước UTC timestamp, rồi UUID giữ thứ tự ổn định khi hòa.
    #[test]
    fn automation_order_is_priority_then_creation_then_uuid() {
        let entry = |priority, ms, id| AutomationOrder {
            priority,
            created_at: DateTime::from_timestamp_millis(ms).unwrap(),
            job_id: Uuid::from_u128(id),
        };
        let high_first = entry(AutomationPriority::High, 30, 2);
        let high_second = entry(AutomationPriority::High, 30, 3);
        let high_third = entry(AutomationPriority::High, 31, 1);
        let normal = entry(AutomationPriority::Normal, 20, 1);
        let low = entry(AutomationPriority::Low, 10, 1);
        let mut queue = [low, high_third, high_second, normal, high_first];
        queue.sort();
        assert_eq!(queue, [high_first, high_second, high_third, normal, low]);
    }
}
