//! Test contract policy của FEAT031–038 qua module domain thật.

use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{
    event::{
        EventOperation, EventSeverity, EventSourcePolicy, EventState, ResolutionReason,
        render_rule_event_message,
    },
    rule_execution::{
        ActionDecision, CapacityDecision, ExecutionRateKind, FailurePolicy, TerminalExecution,
        execution_capacity, rate_bounds, terminal_execution,
    },
    rule_wait::{WaitDecision, check_wait, wait_due_at},
};
use uuid::Uuid;

/// Mốc cố định UTC cho test boundary, tránh phụ thuộc giờ hiện tại của máy.
fn instant() -> DateTime<Utc> {
    DateTime::from_timestamp(1_800_000_000, 0).unwrap()
}

/// Cho rule-busy đi trước workspace cap và chặn admission khi counter lệch ledger.
#[test]
fn capacity_precedence_and_drift() {
    assert_eq!(
        execution_capacity(true, 10, 10),
        CapacityDecision::SkippedBusy
    );
    assert_eq!(
        execution_capacity(false, 10, 10),
        CapacityDecision::SkippedWorkspaceCap
    );
    assert_eq!(
        execution_capacity(false, 9, 10),
        CapacityDecision::Reconciling
    );
    assert_eq!(execution_capacity(false, 9, 9), CapacityDecision::Available);
}

/// Lùi clock không mở cửa sổ mới; cận dưới trừ đúng 60 giây từ mốc đã pin.
#[test]
fn rolling_rate_window_uses_monotonic_admission_time() {
    let observed = instant();
    let prior = observed + TimeDelta::seconds(5);
    assert_eq!(
        rate_bounds(observed, Some(prior)),
        (prior - TimeDelta::seconds(60), prior)
    );
    assert_eq!(ExecutionRateKind::Execution.cap(), 5);
    assert_eq!(ExecutionRateKind::Command.cap(), 20);
}

/// WAIT lưu mốc tính từ entry; restart không tính lại và deadline tuyệt đối thắng due trùng.
#[test]
fn wait_uses_original_due_at_and_deadline() {
    let entered = instant();
    let due = wait_due_at(entered, 60).unwrap();
    assert_eq!(due, entered + TimeDelta::seconds(60));
    assert_eq!(check_wait(due, due, due), WaitDecision::CancelledDeadline);
    assert_eq!(
        check_wait(due, due + TimeDelta::seconds(1), entered),
        WaitDecision::Pending
    );
    assert_eq!(
        check_wait(due, due + TimeDelta::seconds(1), due),
        WaitDecision::Ready
    );
}

/// UNKNOWN chặn mọi successor; CONTINUE chỉ tiến qua failure đã biết hoặc hủy theo target.
#[test]
fn terminal_policy_keeps_causal_action() {
    use ActionDecision::{
        ExecutionCancelled, KnownFailure, PolicyPropagation, Succeeded, TargetCancelled, Unknown,
    };
    assert!(!Unknown.allows_successor(FailurePolicy::Continue));
    assert!(KnownFailure.allows_successor(FailurePolicy::Continue));
    assert!(!ExecutionCancelled.allows_successor(FailurePolicy::Continue));
    assert_eq!(
        terminal_execution(FailurePolicy::Stop, &[TargetCancelled, PolicyPropagation]),
        Some(TerminalExecution::Cancelled(0))
    );
    assert_eq!(
        terminal_execution(
            FailurePolicy::Continue,
            &[TargetCancelled, Succeeded, KnownFailure]
        ),
        Some(TerminalExecution::Partial(2))
    );
    assert_eq!(
        terminal_execution(
            FailurePolicy::Continue,
            &[Succeeded, ExecutionCancelled, Unknown]
        ),
        Some(TerminalExecution::NeedsAttention(2))
    );
}

/// Lý do resolve chuẩn hóa Unicode và chỉ một cạnh tiến; ACK một Event resolved là no-op.
#[test]
fn event_transition_is_first_write_and_reason_is_normalized() {
    let reason = ResolutionReason::parse("  cafe\u{301}  ").unwrap();
    assert_eq!(reason.as_str(), "café");
    assert!(ResolutionReason::parse("\u{2003}\t").is_none());
    assert!(ResolutionReason::parse(&"🌱".repeat(501)).is_none());
    assert_eq!(
        EventState::Open.next(&EventOperation::Acknowledge),
        Some(EventState::Acknowledged)
    );
    assert_eq!(
        EventState::Open.next(&EventOperation::Resolve(reason)),
        Some(EventState::Resolved)
    );
    assert_eq!(
        EventState::Resolved.next(&EventOperation::Acknowledge),
        None
    );
}

/// NOTIFY chỉ có message dùng WARNING như diagnostic, nhưng giữ riêng mã nguồn Event.
#[test]
fn notify_uses_producer_default_and_renders_frozen_message() {
    assert_eq!(
        EventSourcePolicy::RuleNotify.projection(),
        ("RULE_NOTIFICATION", EventSeverity::Warning)
    );
    assert_eq!(
        EventSourcePolicy::RuleRateLimited.projection(),
        ("RULE_RATE_LIMITED", EventSeverity::Warning)
    );
    let id = Uuid::from_u128(1);
    assert_eq!(
        render_rule_event_message("{{rule.name}}: {{execution.id}}", "{{literal}}", id).unwrap(),
        format!("{{{{literal}}}}: {id}")
    );
    assert!(render_rule_event_message("{{device.token}}", "Rule", id).is_err());
    assert!(render_rule_event_message("{{rule.name}}", &"x".repeat(501), id).is_err());
}
