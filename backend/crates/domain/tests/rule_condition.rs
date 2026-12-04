use std::collections::BTreeMap;

use chrono::{DateTime, NaiveDate, NaiveTime, TimeDelta, Utc, Weekday};
use iot_domain::{
    rule_condition::{
        Condition, ConditionSnapshot, Connectivity, Equality, EvaluationError,
        ExpectedConnectivity, Measurement, NumericOperator, Presence, SampleValue, StreamBinding,
        TraceReason, Truth, ValuePredicate, evaluate_conditions,
    },
    template_value::DecimalLiteral,
};
use uuid::Uuid;

/// Chuẩn bị cùng một đồng hồ để các test xác định được biên freshness và presence.
fn snapshot() -> ConditionSnapshot {
    ConditionSnapshot {
        evaluation_at: DateTime::<Utc>::from_timestamp(1_800_000_000, 0).unwrap(),
        measurements: BTreeMap::new(),
        presence: BTreeMap::new(),
        local_times: BTreeMap::new(),
    }
}

/// Kiểm đủ chín tổ hợp cho mỗi nhóm, giữ trace DFS dù một vế đã quyết định kết quả.
#[test]
fn evaluates_all_three_valued_pairs_without_skipping_nodes() {
    let truths = [Truth::False, Truth::Unknown, Truth::True];
    let and = [[0, 0, 0], [0, 1, 1], [0, 1, 2]];
    let or = [[0, 1, 2], [1, 1, 2], [2, 2, 2]];
    for left in 0..3 {
        for right in 0..3 {
            let mut snapshot = snapshot();
            let mut leaves = Vec::new();
            for (slot, index) in [left, right].into_iter().enumerate() {
                let binding = StreamBinding {
                    device_id: Uuid::nil(),
                    stream: slot.to_string(),
                };
                if index != 1 {
                    snapshot.measurements.insert(
                        binding.clone(),
                        Measurement::Good {
                            value: SampleValue::Boolean(index == 2),
                            observed_at: snapshot.evaluation_at,
                            received_at: snapshot.evaluation_at,
                        },
                    );
                }
                leaves.push(Condition::Value(
                    binding,
                    ValuePredicate::Boolean(Equality::Eq, true),
                ));
            }
            for (condition, expected) in [
                (Condition::And(leaves.clone()), and[left][right]),
                (Condition::Or(leaves), or[left][right]),
            ] {
                let trace = evaluate_conditions(&condition, &snapshot).unwrap();
                assert_eq!(trace.root_truth, truths[expected]);
                assert_eq!(trace.nodes.len(), 3);
                assert_eq!(trace.nodes[0].path, "/conditions");
                assert_eq!(trace.nodes[1].path, "/conditions/children/0");
                assert_eq!(trace.nodes[1].truth, truths[left]);
                assert_eq!(trace.nodes[2].truth, truths[right]);
            }
        }
    }
}

/// Kiểm decimal chính xác, tuổi mẫu bao gồm 15 giây và NULL không làm NE thành TRUE.
#[test]
fn respects_exact_decimal_and_freshness_boundaries() {
    let mut snapshot = snapshot();
    let binding = StreamBinding {
        device_id: Uuid::nil(),
        stream: "temperature".into(),
    };
    let high = DecimalLiteral::new("100.00000000000000001").unwrap();
    let threshold = DecimalLiteral::new("1e2").unwrap();
    assert!(high.numeric_cmp(&threshold).is_gt());
    assert!(
        DecimalLiteral::new("-0.10")
            .unwrap()
            .numeric_cmp(&DecimalLiteral::new("-0.09").unwrap())
            .is_lt()
    );
    assert!(
        DecimalLiteral::new("0")
            .unwrap()
            .numeric_cmp(&threshold)
            .is_lt()
    );
    let condition = Condition::And(vec![Condition::Value(
        binding.clone(),
        ValuePredicate::Number(NumericOperator::Ne, threshold),
    )]);
    for (age, expected) in [
        (TimeDelta::seconds(15), TraceReason::ComparisonTrue),
        (TimeDelta::milliseconds(15_001), TraceReason::Stale),
        (TimeDelta::milliseconds(-1), TraceReason::FutureTimestamp),
    ] {
        snapshot.measurements.insert(
            binding.clone(),
            Measurement::Good {
                value: SampleValue::Number(high.clone()),
                observed_at: snapshot.evaluation_at - age,
                received_at: snapshot.evaluation_at,
            },
        );
        assert_eq!(
            evaluate_conditions(&condition, &snapshot).unwrap().nodes[1].reason,
            expected
        );
    }
    snapshot.measurements.insert(binding, Measurement::Null);
    let trace = evaluate_conditions(&condition, &snapshot).unwrap();
    assert_eq!(trace.root_truth, Truth::Unknown);
    assert_eq!(trace.nodes[1].reason, TraceReason::NullValue);
}

/// Bảo vệ biên watchdog 30 giây và ngày bắt đầu cửa sổ qua nửa đêm.
#[test]
fn handles_presence_lag_and_cross_midnight() {
    let mut snapshot = snapshot();
    let device = Uuid::nil();
    let device_state = Condition::DeviceState(device, Equality::Eq, ExpectedConnectivity::Offline);
    let timezone = "Asia/Bangkok".to_owned();
    let window = Condition::TimeWindow {
        timezone: timezone.clone(),
        start: NaiveTime::from_hms_opt(22, 0, 0).unwrap(),
        end: NaiveTime::from_hms_opt(2, 0, 0).unwrap(),
        weekdays: vec![Weekday::Mon],
    };
    let conditions = Condition::And(vec![device_state, window]);
    let tuesday = NaiveDate::from_ymd_opt(2026, 12, 1).unwrap();
    snapshot
        .local_times
        .insert(timezone.clone(), tuesday.and_hms_opt(1, 0, 0).unwrap());
    for (age, expected) in [
        (30_000, Truth::False),
        (30_001, Truth::True),
        (-1, Truth::Unknown),
    ] {
        snapshot.presence.insert(
            device,
            Presence {
                connectivity: Connectivity::Online,
                last_seen: Some(snapshot.evaluation_at - TimeDelta::milliseconds(age)),
                trusted: true,
            },
        );
        let trace = evaluate_conditions(&conditions, &snapshot).unwrap();
        assert_eq!(trace.nodes[1].truth, expected);
        assert_eq!(trace.nodes[2].truth, Truth::True);
    }
    snapshot
        .local_times
        .insert(timezone, tuesday.and_hms_opt(2, 0, 0).unwrap());
    assert_eq!(
        evaluate_conditions(&conditions, &snapshot).unwrap().nodes[2].truth,
        Truth::False
    );
}

/// Chặn cây lỗi và lệch pin kể cả khi nhánh OR khác đã cho TRUE.
#[test]
fn rejects_invalid_tree_and_mismatched_input() {
    let mut snapshot = snapshot();
    let binding = StreamBinding {
        device_id: Uuid::nil(),
        stream: "temperature".into(),
    };
    snapshot.measurements.insert(
        binding.clone(),
        Measurement::Good {
            value: SampleValue::Boolean(true),
            observed_at: snapshot.evaluation_at,
            received_at: snapshot.evaluation_at,
        },
    );
    let condition = Condition::Or(vec![
        Condition::Value(binding.clone(), ValuePredicate::Boolean(Equality::Eq, true)),
        Condition::Value(
            binding,
            ValuePredicate::Number(NumericOperator::Eq, DecimalLiteral::new("0").unwrap()),
        ),
    ]);
    assert_eq!(
        evaluate_conditions(&condition, &snapshot),
        Err(EvaluationError::ValueTypeMismatch)
    );
    assert_eq!(
        evaluate_conditions(&Condition::Or(vec![]), &snapshot),
        Err(EvaluationError::InvalidTree)
    );
    assert_eq!(
        evaluate_conditions(&Condition::And(vec![]), &snapshot)
            .unwrap()
            .root_truth,
        Truth::True
    );
}
