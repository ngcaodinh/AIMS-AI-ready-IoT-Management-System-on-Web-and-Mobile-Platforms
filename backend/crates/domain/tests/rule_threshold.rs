use chrono::{DateTime, TimeDelta};
use iot_domain::{
    rule_condition::{Condition, ConditionSnapshot, NumericOperator, SampleValue, ValuePredicate},
    rule_dry_run::{
        PredictedGuard, PredictedOutcome, SimulationAction, ThresholdSimulationError, simulate,
        simulate_threshold,
    },
    rule_threshold::{
        CooldownAdmission, HoldReset, PendingThresholdEpisode, SampleOrder, SampleReading,
        SharedCooldown, ThresholdDecision, ThresholdGeneration, ThresholdPhase, ThresholdPolicy,
        ThresholdSample, ThresholdState,
    },
    template_value::DecimalLiteral,
};
use uuid::Uuid;

/// Dùng cùng transition runtime cho hold, re-arm và cooldown của từng lần dry-run.
#[test]
fn simulates_threshold_samples_in_logical_order() {
    let samples = [
        sample(0, "33"),
        sample(5, "33"),
        sample(10, "33"),
        sample(15, "33"),
        sample(20, "33"),
        sample(21, "30"),
        sample(22, "33"),
    ];
    let policy = policy(20);
    let clock = samples[6].order.received_at;
    let expected = vec![
        ThresholdDecision::HoldStarted,
        ThresholdDecision::HoldAdvanced,
        ThresholdDecision::HoldAdvanced,
        ThresholdDecision::HoldAdvanced,
        ThresholdDecision::Fired {
            first_sample: samples[0].order,
            last_sample: samples[4].order,
        },
        ThresholdDecision::Rearmed,
        ThresholdDecision::SkippedCooldown,
    ];
    for _ in 0..2 {
        assert_eq!(
            simulate_threshold(&policy, &samples, clock),
            Ok(expected.clone())
        );
    }
}

/// Giữ time ties theo thứ tự mẫu, từ chối timestamp lùi hoặc tương lai và chặn quá 1000.
#[test]
fn bounds_threshold_simulation_without_resorting_samples() {
    let policy = policy(20);
    let clock = sample(30, "33").order.received_at;
    assert_eq!(
        simulate_threshold(&policy, &[sample(10, "33"), sample(9, "33")], clock),
        Err(ThresholdSimulationError::InvalidSampleTime { index: 1 })
    );
    assert_eq!(
        simulate_threshold(&policy, &[sample(31, "33")], clock),
        Err(ThresholdSimulationError::InvalidSampleTime { index: 0 })
    );
    assert_eq!(
        simulate_threshold(&policy, &[sample(10, "33"), sample(10, "33")], clock),
        Ok(vec![
            ThresholdDecision::HoldStarted,
            ThresholdDecision::Duplicate
        ])
    );
    let samples = (0..1001).map(|_| sample(10, "33")).collect::<Vec<_>>();
    assert_eq!(
        simulate_threshold(&policy, &samples[..1000], clock)
            .unwrap()
            .len(),
        1000
    );
    assert_eq!(
        simulate_threshold(&policy, &samples, clock),
        Err(ThresholdSimulationError::TooManySamples)
    );
}

/// Hold đủ thời gian mới mở timeline và marker không dùng được phải reset trước khi xét IF.
#[test]
fn threshold_replay_drives_only_simulated_actions() {
    let policy = policy(20);
    let mut samples = [
        sample(0, "33"),
        sample(5, "33"),
        sample(10, "33"),
        sample(15, "33"),
        sample(20, "33"),
    ];
    let clock = samples[4].order.received_at;
    let snapshot = ConditionSnapshot {
        evaluation_at: clock,
        measurements: Default::default(),
        presence: Default::default(),
        local_times: Default::default(),
    };
    let actions = [
        SimulationAction::SetValue(PredictedGuard::<()>::Admit),
        SimulationAction::Wait(30),
        SimulationAction::Notify(PredictedGuard::Admit),
    ];
    let condition = Condition::And(vec![]);
    let deadline = clock + TimeDelta::seconds(900);
    let decisions = simulate_threshold(&policy, &samples, clock).unwrap();
    let result = simulate(
        &condition,
        &snapshot,
        matches!(decisions.last(), Some(ThresholdDecision::Fired { .. })),
        &actions,
        deadline,
        true,
    )
    .unwrap();
    let due = clock + TimeDelta::seconds(30);
    assert_eq!(result.action_timeline.len(), 3);
    assert_eq!(
        result.action_timeline[0].outcome,
        PredictedOutcome::WouldAdmit
    );
    assert_eq!(
        result.action_timeline[1].outcome,
        PredictedOutcome::WouldWait { until: due }
    );
    assert_eq!(result.action_timeline[2].planned_at, due);
    assert_eq!(snapshot.evaluation_at, clock);

    samples[2].reading = SampleReading::UnusableMarker;
    let decisions = simulate_threshold(&policy, &samples, clock).unwrap();
    assert_eq!(
        decisions[2],
        ThresholdDecision::HoldReset(HoldReset::Invalid)
    );
    let result = simulate(
        &condition,
        &snapshot,
        matches!(decisions.last(), Some(ThresholdDecision::Fired { .. })),
        &actions,
        deadline,
        true,
    )
    .unwrap();
    assert!(result.action_timeline.is_empty());
}

/// Tạo mẫu đã commit với receipt và đồng hồ đo kiểm soát được.
fn sample(seconds: i64, value: &str) -> ThresholdSample {
    let received_at = DateTime::from_timestamp(1_800_000_000 + seconds, 0).unwrap();
    ThresholdSample {
        order: SampleOrder {
            received_at,
            envelope_id: Uuid::from_u128(u128::try_from(seconds).unwrap() + 1),
            point_index: 0,
        },
        reading: SampleReading::Eligible {
            value: SampleValue::Number(DecimalLiteral::new(value).unwrap()),
            observed_at: received_at,
        },
    }
}

/// Cùng receivedAt vẫn có thứ tự envelope rồi point; replay không thay watermark hay hold.
#[test]
fn applies_stable_sample_order_and_duplicate_identity() {
    let policy = policy(20);
    let mut first = sample(0, "33");
    first.order.envelope_id = Uuid::from_u128(2);
    first.order.point_index = 1;
    let (holding, decision) = consume(armed(), &policy, &first);
    assert_eq!(decision, ThresholdDecision::HoldStarted);

    let mut tied_older = sample(0, "29");
    tied_older.order.point_index = 9;
    assert_eq!(
        consume(holding, &policy, &tied_older),
        (holding, ThresholdDecision::LateSample)
    );

    // Cùng envelope, comparator vẫn đọc pointIndex; DB chỉ có một điểm trên mỗi stream/envelope.
    let other_point = SampleOrder {
        point_index: 2,
        ..first.order
    };
    assert!(other_point > first.order);
    assert_ne!(other_point.key(), first.order.key());

    let mut next_envelope = sample(0, "33");
    next_envelope.order.envelope_id = Uuid::from_u128(3);
    let (holding, decision) = consume(holding, &policy, &next_envelope);
    assert_eq!(decision, ThresholdDecision::HoldAdvanced);
    assert_eq!(holding.last_seen_sample, Some(next_envelope.order));
    assert_eq!(
        holding.phase,
        ThresholdPhase::Holding {
            first_sample: first.order
        }
    );

    assert_eq!(
        consume(holding, &policy, &next_envelope),
        (holding, ThresholdDecision::Duplicate)
    );
}

/// 025 dùng UUID chữ thường chuẩn và pointIndex hệ 10, độc lập với clock và generation.
#[test]
fn encodes_canonical_threshold_trigger_id() {
    let version = Uuid::parse_str("AABBCCDD-1234-5678-9ABC-DEF012345678").unwrap();
    let mut order = sample(0, "33").order;
    order.envelope_id = Uuid::parse_str("BBAADDCC-4321-8765-CBA9-876543210FED").unwrap();
    let prefix =
        "threshold:v1:aabbccdd-1234-5678-9abc-def012345678:bbaaddcc-4321-8765-cba9-876543210fed";
    assert_eq!(
        order.key().threshold_trigger_id(version),
        format!("{prefix}:0")
    );
    order.point_index = 42;
    assert_eq!(
        order.key().threshold_trigger_id(version),
        format!("{prefix}:42")
    );
    order.received_at += TimeDelta::seconds(1);
    assert_eq!(
        order.key().threshold_trigger_id(version),
        format!("{prefix}:42")
    );
}

/// Chỉ episode pending khớp đủ scope/version/generation và stable key được dùng reservation.
#[test]
fn cooldown_exempts_only_the_matching_pending_episode() {
    let now = sample(0, "33").order.received_at;
    let current = ThresholdGeneration {
        workspace_id: Uuid::from_u128(101),
        rule_id: Uuid::from_u128(701),
        rule_version_id: Uuid::from_u128(810),
        generation: 7,
    };
    let fired = PendingThresholdEpisode {
        scope: current,
        stable_trigger_id: "fixture-firing-point".into(),
    };
    let deadline = now + TimeDelta::seconds(60);
    let cooldown = SharedCooldown::Until {
        deadline,
        owner: Some(fired.clone()),
    };
    let different_key = PendingThresholdEpisode {
        stable_trigger_id: "fixture-other-point".into(),
        ..fired.clone()
    };
    let different_scope = PendingThresholdEpisode {
        scope: ThresholdGeneration {
            workspace_id: Uuid::from_u128(102),
            ..current
        },
        ..fired.clone()
    };
    assert_eq!(
        cooldown.check_admission(current, Some(&fired), now),
        CooldownAdmission::OwnReservation
    );
    assert_eq!(
        cooldown.check_admission(current, None, now),
        CooldownAdmission::CoolingDown
    );
    assert_eq!(
        cooldown.check_admission(current, Some(&different_key), now),
        CooldownAdmission::CoolingDown
    );
    assert_eq!(
        cooldown.check_admission(current, Some(&different_scope), now),
        CooldownAdmission::StaleThreshold
    );
    assert_eq!(
        cooldown.check_admission(current, None, deadline),
        CooldownAdmission::Open
    );

    // Publish hoặc restart giữ khoảng nghỉ nhưng không grandfather admission của episode cũ.
    let restarted = ThresholdGeneration {
        generation: 8,
        ..current
    };
    let replaced = ThresholdGeneration {
        rule_version_id: Uuid::from_u128(811),
        ..restarted
    };
    assert_eq!(
        cooldown.check_admission(restarted, Some(&fired), deadline),
        CooldownAdmission::StaleThreshold
    );
    assert_eq!(
        SharedCooldown::Open.check_admission(replaced, Some(&fired), deadline),
        CooldownAdmission::StaleThreshold
    );
    assert_eq!(
        cooldown.check_admission(restarted, None, now),
        CooldownAdmission::CoolingDown
    );

    // Khi cooldown đã thuộc một admission khác, stable key cũ không mở lại lối bypass.
    let manual = SharedCooldown::Until {
        deadline: deadline + TimeDelta::seconds(5),
        owner: None,
    };
    assert_eq!(
        manual.check_admission(current, Some(&fired), deadline),
        CooldownAdmission::CoolingDown
    );
}

/// Khởi tạo ngưỡng GT32/clear LTE30 với cooldown 60 giây như fixture kế hoạch.
fn policy(hold_seconds: u16) -> ThresholdPolicy {
    ThresholdPolicy {
        trigger: ValuePredicate::Number(NumericOperator::Gt, DecimalLiteral::new("32").unwrap()),
        clear: ValuePredicate::Number(NumericOperator::Lte, DecimalLiteral::new("30").unwrap()),
        hold_seconds,
        cooldown_seconds: 60,
    }
}

/// Bắt đầu với ngưỡng đã bật, chưa có marker hay cooldown.
fn armed() -> ThresholdState {
    ThresholdState {
        phase: ThresholdPhase::Armed,
        last_seen_sample: None,
        cooldown_until: None,
    }
}

/// Áp marker đúng lúc receipt để test tập trung vào khoảng giữa các mẫu.
fn consume(
    state: ThresholdState,
    policy: &ThresholdPolicy,
    sample: &ThresholdSample,
) -> (ThresholdState, ThresholdDecision) {
    state
        .consume(policy, sample, sample.order.received_at)
        .unwrap()
}

/// Kiểm hold hoàn thành bằng mẫu thật ở biên 15 giây, duplicate không thay đổi state.
#[test]
fn hold_fires_on_fresh_sample_and_consumes_the_episode() {
    let policy = policy(30);
    let first = sample(0, "33");
    let (state, decision) = consume(armed(), &policy, &first);
    assert_eq!(decision, ThresholdDecision::HoldStarted);
    assert_eq!(
        consume(state, &policy, &first),
        (state, ThresholdDecision::Duplicate)
    );
    let middle = sample(15, "33");
    let (state, decision) = consume(state, &policy, &middle);
    assert_eq!(decision, ThresholdDecision::HoldAdvanced);
    let last = sample(30, "33");
    let (state, decision) = consume(state, &policy, &last);
    assert_eq!(
        decision,
        ThresholdDecision::Fired {
            first_sample: first.order,
            last_sample: last.order
        }
    );
    assert_eq!(state.phase, ThresholdPhase::Disarmed);
    assert_eq!(
        state.cooldown_until,
        Some(last.order.received_at + TimeDelta::seconds(60))
    );
    assert_eq!(
        consume(state, &policy, &sample(120, "33")).1,
        ThresholdDecision::NoTransition
    );
}

/// Kiểm gap, marker không hợp lệ, stale tại worker và restart đều ngắt hold chưa hoàn tất.
#[test]
fn discontinuities_reset_partial_hold_but_old_inputs_do_not() {
    let policy = policy(30);
    let (state, _) = consume(armed(), &policy, &sample(0, "33"));
    let (state, decision) = consume(state, &policy, &sample(16, "33"));
    assert_eq!(decision, ThresholdDecision::HoldReset(HoldReset::Gap));
    assert_eq!(
        consume(state, &policy, &sample(5, "29")),
        (state, ThresholdDecision::LateSample)
    );
    let mut history = sample(17, "29");
    history.reading = SampleReading::HistoryOnly;
    assert_eq!(
        consume(state, &policy, &history),
        (state, ThresholdDecision::Ineligible)
    );
    let mut invalid = sample(18, "33");
    invalid.reading = SampleReading::UnusableMarker;
    assert_eq!(
        consume(state, &policy, &invalid).1,
        ThresholdDecision::HoldReset(HoldReset::Invalid)
    );
    let delayed = sample(30, "33");
    assert_eq!(
        state
            .consume(
                &policy,
                &delayed,
                delayed.order.received_at + TimeDelta::milliseconds(15_001)
            )
            .unwrap()
            .1,
        ThresholdDecision::HoldReset(HoldReset::Invalid)
    );
    let (next, decision) = state.restart();
    assert_eq!(next.phase, ThresholdPhase::Armed);
    assert_eq!(next.last_seen_sample, state.last_seen_sample);
    assert_eq!(decision, ThresholdDecision::HoldReset(HoldReset::Restart));
}

/// Kiểm cạnh trong cooldown bị tiêu thụ và chỉ cạnh mới sau clear có thể tạo episode.
#[test]
fn cooldown_skip_requires_another_clear_and_rise() {
    let policy = policy(0);
    let (state, decision) = consume(armed(), &policy, &sample(0, "32"));
    assert_eq!(decision, ThresholdDecision::NoTransition);
    let (state, _) = consume(state, &policy, &sample(1, "33"));
    let (state, decision) = consume(state, &policy, &sample(10, "30"));
    assert_eq!(decision, ThresholdDecision::Rearmed);
    let (state, decision) = consume(state, &policy, &sample(60, "33"));
    assert_eq!(decision, ThresholdDecision::SkippedCooldown);
    let (state, decision) = consume(state, &policy, &sample(61, "33"));
    assert_eq!(decision, ThresholdDecision::NoTransition);
    let (state, _) = consume(state, &policy, &sample(62, "29"));
    assert!(matches!(
        consume(state, &policy, &sample(63, "33")).1,
        ThresholdDecision::Fired { .. }
    ));
}
