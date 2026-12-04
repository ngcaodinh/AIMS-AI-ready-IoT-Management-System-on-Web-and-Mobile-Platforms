//! Quyết định 016/018 dưới fence, sau xác thực actor, capability, body và key.

use crate::command_deadline::command_expiry_ms;

pub struct PersistedAdmission<'a, T> {
    pub digest: &'a [u8; 32],
    pub replay_until_ms: i64,
    pub original: &'a T,
}

/// Snapshot từ lock Workspace → Device → ActuatorState, không đọc trực tiếp từ client.
#[derive(Clone, Copy)]
pub struct AdmissionFacts {
    pub active: bool,
    pub maintenance: bool,
    pub online: bool,
    pub last_seen_ms: Option<i64>,
    pub clock_synced: bool,
    pub actuator_busy: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum AdmissionDecision<'a, T> {
    Replay(&'a T),
    Conflict,
    StateConflict,
    Maintenance,
    Offline,
    ClockUnsynced,
    Busy,
    Admit { expires_at_ms: i64 },
    ClockUnavailable,
}

/// Dùng snapshot đã khóa để ưu tiên replay 24 giờ, rồi chọn lỗi mới theo 016 §8.4.
#[must_use]
pub fn decide_admission<'a, T>(
    now_ms: i64,
    digest: &[u8; 32],
    persisted: Option<PersistedAdmission<'a, T>>,
    facts: AdmissionFacts,
) -> AdmissionDecision<'a, T> {
    if let Some(record) = persisted.filter(|record| now_ms < record.replay_until_ms) {
        return if record.digest == digest {
            AdmissionDecision::Replay(record.original)
        } else {
            AdmissionDecision::Conflict
        };
    }
    if !facts.active {
        return AdmissionDecision::StateConflict;
    }
    if facts.maintenance {
        return AdmissionDecision::Maintenance;
    }
    let heartbeat_fresh = facts
        .last_seen_ms
        .and_then(|seen| now_ms.checked_sub(seen))
        .is_some_and(|age| (0..=30_000).contains(&age));
    if !facts.online || !heartbeat_fresh {
        return AdmissionDecision::Offline;
    }
    if !facts.clock_synced {
        return AdmissionDecision::ClockUnsynced;
    }
    if facts.actuator_busy {
        return AdmissionDecision::Busy;
    }
    match command_expiry_ms(now_ms) {
        Some(expires_at_ms) => AdmissionDecision::Admit { expires_at_ms },
        None => AdmissionDecision::ClockUnavailable,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Replay đúng hash giữ admission gốc ngay khi runtime hiện tại bị chặn.
    #[test]
    fn current_fence_uses_replay_before_mutable_device_facts() {
        let hash = [1; 32];
        let record = || PersistedAdmission {
            digest: &hash,
            replay_until_ms: 100,
            original: &42,
        };
        let blocked = AdmissionFacts {
            active: false,
            maintenance: true,
            online: false,
            last_seen_ms: None,
            clock_synced: false,
            actuator_busy: true,
        };
        assert_eq!(
            decide_admission(99, &hash, Some(record()), blocked),
            AdmissionDecision::Replay(&42)
        );
        assert_eq!(
            decide_admission(99, &[2; 32], Some(record()), blocked),
            AdmissionDecision::Conflict
        );
        assert_eq!(
            decide_admission(100, &hash, Some(record()), blocked),
            AdmissionDecision::StateConflict
        );
    }

    /// Khóa biên heartbeat 30s và thứ tự maintenance, clock, busy trước TTL mới.
    #[test]
    fn mutable_guards_follow_contract_precedence() {
        let mut facts = AdmissionFacts {
            active: true,
            maintenance: true,
            online: true,
            last_seen_ms: Some(0),
            clock_synced: false,
            actuator_busy: true,
        };
        let classify = |at, facts| decide_admission::<()>(at, &[1; 32], None, facts);
        assert_eq!(classify(30_000, facts), AdmissionDecision::Maintenance);
        facts.maintenance = false;
        assert_eq!(classify(30_001, facts), AdmissionDecision::Offline);
        assert_eq!(classify(30_000, facts), AdmissionDecision::ClockUnsynced);
        facts.clock_synced = true;
        assert_eq!(classify(29_999, facts), AdmissionDecision::Busy);
        facts.actuator_busy = false;
        assert_eq!(
            classify(29_999, facts),
            AdmissionDecision::Admit {
                expires_at_ms: 39_999
            }
        );
    }
}
