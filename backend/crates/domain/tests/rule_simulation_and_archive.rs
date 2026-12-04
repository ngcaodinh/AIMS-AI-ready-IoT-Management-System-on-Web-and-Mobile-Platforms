use chrono::{DateTime, TimeDelta};
use iot_domain::{
    command_result::{CommandState, Resolution},
    device_archive::{
        ArchiveBlock, ArchiveCommandOutcome, ArchiveEvidence, ArchiveLifecycle, RevocationProof,
        check_archive, command_blocks_archive, revocation_attempt_at,
    },
    rule_condition::{
        Condition, ConditionSnapshot, Connectivity, Equality, ExpectedConnectivity, Presence,
        evaluate_conditions,
    },
    rule_dry_run::{
        PredictedGuard, PredictedOutcome, SimulationAction, project_timeline, simulate,
    },
};
use uuid::Uuid;

/// Mô phỏng giữ nguyên trace của evaluator và chỉ dựng timeline dưới hai điều kiện gate.
#[test]
fn uses_runtime_trace_and_projects_only_eligible_actions() {
    let clock = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let snapshot = ConditionSnapshot {
        evaluation_at: clock,
        measurements: Default::default(),
        presence: [(
            Uuid::from_u128(1),
            Presence {
                connectivity: Connectivity::Offline,
                last_seen: Some(clock),
                trusted: true,
            },
        )]
        .into(),
        local_times: Default::default(),
    };
    let cases = [
        (Condition::And(vec![]), true, 1),
        (
            Condition::And(vec![Condition::DeviceState(
                Uuid::from_u128(1),
                Equality::Eq,
                ExpectedConnectivity::Online,
            )]),
            true,
            0,
        ),
        (
            Condition::And(vec![Condition::DeviceState(
                Uuid::from_u128(2),
                Equality::Eq,
                ExpectedConnectivity::Online,
            )]),
            true,
            0,
        ),
        (Condition::And(vec![]), false, 0),
    ];
    for (conditions, eligible, expected_steps) in cases {
        let actions = [SimulationAction::<()>::Wait(5)];
        let deadline = clock + TimeDelta::seconds(900);
        let result = simulate(&conditions, &snapshot, eligible, &actions, deadline, true).unwrap();
        assert_eq!(
            result.condition_trace,
            evaluate_conditions(&conditions, &snapshot).unwrap()
        );
        assert_eq!(result.action_timeline.len(), expected_steps);
        assert_eq!(
            result,
            simulate(&conditions, &snapshot, eligible, &actions, deadline, true).unwrap()
        );
    }
}

/// Archive chỉ dùng resolution làm bằng chứng settle UNKNOWN; retry giữ mốc batch gốc.
#[test]
fn distinguishes_resolved_unknown_and_bounds_the_revocation_batch() {
    use ArchiveCommandOutcome::{Known, Pending, Unknown};
    use CommandState::{Accepted, Succeeded, TimedOut};
    assert!(command_blocks_archive(Accepted, Known));
    assert!(command_blocks_archive(Succeeded, Pending));
    assert!(command_blocks_archive(TimedOut, Unknown(None)));
    assert!(command_blocks_archive(
        TimedOut,
        Unknown(Some(Resolution::Unresolved))
    ));
    assert!(!command_blocks_archive(
        TimedOut,
        Unknown(Some(Resolution::AcknowledgedUnknown))
    ));
    assert!(!command_blocks_archive(
        TimedOut,
        Unknown(Some(Resolution::DeviceConfirmedLate))
    ));
    let start = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    for (index, seconds) in [0, 30, 120, 600, 1800, 3600].into_iter().enumerate() {
        assert_eq!(
            revocation_attempt_at(start, index),
            Some(start + TimeDelta::seconds(seconds))
        );
    }
    assert_eq!(revocation_attempt_at(start, 6), None);
}

/// WAIT chỉ tăng đồng hồ timeline; cả lần lặp và deadline đều có kết quả xác định.
#[test]
fn simulates_wait_and_does_not_project_past_deadline() {
    let start = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let actions: [SimulationAction<()>; 3] = [
        SimulationAction::SetValue(PredictedGuard::Admit),
        SimulationAction::Wait(30),
        SimulationAction::Notify(PredictedGuard::Admit),
    ];
    let due = start + TimeDelta::seconds(30);
    let deadline = start + TimeDelta::seconds(900);
    let trace = project_timeline(&actions, start, deadline, true).unwrap();
    assert_eq!(trace[1].outcome, PredictedOutcome::WouldWait { until: due });
    assert_eq!(trace[2].planned_at, due);
    assert_eq!(
        trace,
        project_timeline(&actions, start, deadline, true).unwrap()
    );
    let short = project_timeline(&actions, start, due, true).unwrap();
    assert_eq!(short.len(), 2);
    assert_eq!(short[1].outcome, PredictedOutcome::WouldSkipDeadline);
}

/// Kiểm STOP/CONTINUE dùng reason từ guard mô phỏng và không suy outcome vật lý.
#[test]
fn simulates_policy_after_known_failure() {
    let start = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let actions = [
        SimulationAction::SetValue(PredictedGuard::Fail("DEVICE_OFFLINE")),
        SimulationAction::Notify(PredictedGuard::Admit),
    ];
    let deadline = start + TimeDelta::seconds(900);
    let stopped = project_timeline(&actions, start, deadline, true).unwrap();
    assert_eq!(stopped.len(), 1);
    assert_eq!(
        stopped[0].outcome,
        PredictedOutcome::WouldFail("DEVICE_OFFLINE")
    );
    let continued = project_timeline(&actions, start, deadline, false).unwrap();
    assert_eq!(continued[1].outcome, PredictedOutcome::WouldAdmit);
}

/// Không archive khi broker revoke, Command hoặc OTA còn thiếu bằng chứng settle.
#[test]
fn archive_waits_for_revocation_and_independent_recovery_fences() {
    let mut evidence = ArchiveEvidence {
        lifecycle: ArchiveLifecycle::Suspended,
        revocation: RevocationProof::Pending,
        unsettled_command: true,
        unsettled_ota: true,
        open_device_operation: false,
    };
    assert_eq!(
        check_archive(&evidence),
        Err(ArchiveBlock::RevocationPending)
    );
    evidence.revocation = RevocationProof::Confirmed;
    assert_eq!(check_archive(&evidence), Err(ArchiveBlock::DeviceBusy));
    evidence.unsettled_command = false;
    assert_eq!(check_archive(&evidence), Err(ArchiveBlock::DeviceBusy));
    evidence.unsettled_ota = false;
    assert_eq!(check_archive(&evidence), Ok(()));
    evidence.lifecycle = ArchiveLifecycle::Active;
    assert_eq!(
        check_archive(&evidence),
        Err(ArchiveBlock::LifecycleConflict)
    );
}
