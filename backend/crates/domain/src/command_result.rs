//! FEAT-TN-017/019: policy chuyển trạng thái dưới lock và so receipt trước khi ghi.

use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

/// FEAT019 stores a normalized reason separately from machine reason codes and device evidence.
#[must_use]
pub fn normalize_manual_resolution_reason(value: &str) -> Option<String> {
    let normalized: String = value.trim().nfc().collect();
    (!normalized.contains('\0') && (1..=1000).contains(&normalized.chars().count()))
        .then_some(normalized)
}

#[derive(Debug, PartialEq, Eq)]
pub struct ActuatorResultDecision {
    pub project_readback: bool,
    pub release_slot: bool,
}

/// So generation, intent và slot dưới ActuatorState fence trước khi ghi observation hay giải phóng lệnh.
#[must_use]
pub fn decide_actuator_result(
    command: Uuid,
    in_flight: Option<Uuid>,
    same_generation: bool,
    newer_intent: bool,
    fresh_readback: bool,
) -> ActuatorResultDecision {
    ActuatorResultDecision {
        project_readback: same_generation
            && !newer_intent
            && fresh_readback
            && in_flight.is_none_or(|owner| owner == command),
        release_slot: in_flight == Some(command),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommandState {
    Admitted,
    Dispatching,
    Dispatched,
    Accepted,
    Succeeded,
    Failed,
    TimedOut,
    ExpiredBeforeDispatch,
    Cancelled,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResultPhase {
    Accepted,
    TerminalSuccess,
    TerminalFailure,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResultDecision {
    Replay,
    ConflictingEvidence,
    Quarantine,
    IgnoreAcceptedAfterTerminal,
    RecordAcceptance,
    RecordTerminal(CommandState),
    RecordLate { timeout_first: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Resolution {
    Unresolved,
    AcknowledgedUnknown,
    DeviceConfirmedLate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AcknowledgeFailure {
    StaleRevision,
    NotUnknown,
    AlreadyResolved,
}

/**
 * Chọn xử lý packet authenticated đã khớp scope/boot/capability, dưới command/actuator fence.
 * Receipt hiện có theo phase ACCEPTED hoặc nhóm TERMINAL; cùng hash là replay ngay cả khi đã quá hạn.
 * durable_attempt chỉ true khi đã có dispatch intent có thể gửi, không lấy từ trạng thái client.
 */
#[must_use]
pub fn decide_result(
    state: CommandState,
    phase: ResultPhase,
    received_at_ms: i64,
    expires_at_ms: i64,
    durable_attempt: bool,
    stored_hash: Option<[u8; 32]>,
    body_hash: [u8; 32],
) -> ResultDecision {
    if let Some(hash) = stored_hash {
        return if hash == body_hash {
            ResultDecision::Replay
        } else {
            ResultDecision::ConflictingEvidence
        };
    }
    if !durable_attempt
        || matches!(
            state,
            CommandState::Admitted | CommandState::ExpiredBeforeDispatch | CommandState::Cancelled
        )
    {
        return ResultDecision::Quarantine;
    }
    let terminal = matches!(
        state,
        CommandState::Succeeded | CommandState::Failed | CommandState::TimedOut
    );
    if phase == ResultPhase::Accepted {
        return if terminal || received_at_ms >= expires_at_ms {
            ResultDecision::IgnoreAcceptedAfterTerminal
        } else {
            ResultDecision::RecordAcceptance
        };
    }
    if state == CommandState::TimedOut {
        return ResultDecision::RecordLate {
            timeout_first: false,
        };
    }
    if terminal {
        return ResultDecision::ConflictingEvidence;
    }
    if received_at_ms >= expires_at_ms {
        return ResultDecision::RecordLate {
            timeout_first: true,
        };
    }
    let next = if phase == ResultPhase::TerminalSuccess {
        CommandState::Succeeded
    } else {
        CommandState::Failed
    };
    ResultDecision::RecordTerminal(next)
}

/**
 * Kiểm CAS cho ACK mới sau khi caller đã auth và loại/replay idempotency.
 * Quyết định không sửa outcome UNKNOWN và không cấp quyền dispatch.
 */
pub fn acknowledge_unknown(
    state: CommandState,
    resolution: Resolution,
    current_revision: u64,
    expected_revision: u64,
) -> Result<Resolution, AcknowledgeFailure> {
    if current_revision != expected_revision {
        return Err(AcknowledgeFailure::StaleRevision);
    }
    if state != CommandState::TimedOut {
        return Err(AcknowledgeFailure::NotUnknown);
    }
    if resolution != Resolution::Unresolved {
        return Err(AcknowledgeFailure::AlreadyResolved);
    }
    Ok(Resolution::AcknowledgedUnknown)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Bằng chứng muộn vẫn thuộc command cũ và không xóa slot hoặc output của command mới.
    #[test]
    fn late_result_cannot_rewrite_new_actuator_owner() {
        let old = Uuid::from_u128(1);
        let new = Uuid::from_u128(2);
        assert_eq!(
            decide_actuator_result(old, Some(new), true, true, true),
            ActuatorResultDecision {
                project_readback: false,
                release_slot: false
            }
        );
        assert_eq!(
            decide_actuator_result(old, Some(old), false, false, true),
            ActuatorResultDecision {
                project_readback: false,
                release_slot: true
            }
        );
        assert_eq!(
            decide_actuator_result(old, None, true, false, true),
            ActuatorResultDecision {
                project_readback: true,
                release_slot: false
            }
        );
    }

    /// Replay thắng age check, conflict không sửa ledger và terminal trước PUBACK được nhận sau durable intent.
    #[test]
    fn preserves_terminal_and_late_evidence_precedence() {
        let hash = [7; 32];
        let decision = |state, phase, at, attempt, old| {
            decide_result(state, phase, at, 100, attempt, old, hash)
        };
        assert_eq!(
            decision(
                CommandState::TimedOut,
                ResultPhase::TerminalSuccess,
                120,
                true,
                Some(hash)
            ),
            ResultDecision::Replay
        );
        assert_eq!(
            decision(
                CommandState::TimedOut,
                ResultPhase::TerminalFailure,
                120,
                true,
                Some([8; 32])
            ),
            ResultDecision::ConflictingEvidence
        );
        assert_eq!(
            decision(
                CommandState::Admitted,
                ResultPhase::TerminalSuccess,
                80,
                false,
                None
            ),
            ResultDecision::Quarantine
        );
        assert_eq!(
            decision(
                CommandState::Dispatching,
                ResultPhase::TerminalSuccess,
                99,
                true,
                None
            ),
            ResultDecision::RecordTerminal(CommandState::Succeeded)
        );
        assert_eq!(
            decision(
                CommandState::Dispatched,
                ResultPhase::TerminalSuccess,
                100,
                true,
                None
            ),
            ResultDecision::RecordLate {
                timeout_first: true
            }
        );
        assert_eq!(
            decision(
                CommandState::TimedOut,
                ResultPhase::TerminalSuccess,
                99,
                true,
                None
            ),
            ResultDecision::RecordLate {
                timeout_first: false
            }
        );
        assert_eq!(
            decision(
                CommandState::Succeeded,
                ResultPhase::Accepted,
                99,
                true,
                None
            ),
            ResultDecision::IgnoreAcceptedAfterTerminal
        );
    }

    /// Revision stale được báo trước state; ACK mới chỉ chuyển resolution của UNKNOWN chưa giải quyết.
    #[test]
    fn acknowledgement_only_resolves_current_unknown() {
        assert_eq!(
            acknowledge_unknown(CommandState::Succeeded, Resolution::Unresolved, 4, 3),
            Err(AcknowledgeFailure::StaleRevision)
        );
        assert_eq!(
            acknowledge_unknown(CommandState::Succeeded, Resolution::Unresolved, 4, 4),
            Err(AcknowledgeFailure::NotUnknown)
        );
        assert_eq!(
            acknowledge_unknown(
                CommandState::TimedOut,
                Resolution::DeviceConfirmedLate,
                4,
                4
            ),
            Err(AcknowledgeFailure::AlreadyResolved)
        );
        assert_eq!(
            acknowledge_unknown(CommandState::TimedOut, Resolution::Unresolved, 4, 4),
            Ok(Resolution::AcknowledgedUnknown)
        );
    }
}
