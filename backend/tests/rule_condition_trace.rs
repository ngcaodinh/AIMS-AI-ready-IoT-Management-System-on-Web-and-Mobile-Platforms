//! Đối chiếu evaluator thật và projection condition trace v1.

use std::collections::BTreeMap;

use chrono::DateTime;
use iot_domain::rule_condition::{
    Condition, ConditionSnapshot, Equality, ExpectedConnectivity, Measurement, SampleValue,
    StreamBinding, ValuePredicate, evaluate_conditions,
};
use iot_postgres::ConditionTraceDocument;
use serde_json::Value;
use uuid::Uuid;

/// OR giữ cả nhánh UNKNOWN và dùng cùng khóa snapshot khi hai lá tham chiếu một stream.
#[test]
fn projects_dfs_trace_with_no_raw_measurements() {
    let evaluation_at = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let device_id = Uuid::from_u128(4);
    let fan = StreamBinding {
        device_id,
        stream: "fan".into(),
    };
    let absent = StreamBinding {
        device_id,
        stream: "absent".into(),
    };
    let sample = Measurement::Good {
        value: SampleValue::Boolean(true),
        observed_at: evaluation_at,
        received_at: evaluation_at,
    };
    let snapshot = ConditionSnapshot {
        evaluation_at,
        measurements: BTreeMap::from([(fan.clone(), sample)]),
        presence: BTreeMap::new(),
        local_times: BTreeMap::new(),
    };
    let matches_fan = Condition::Value(fan, ValuePredicate::Boolean(Equality::Eq, true));
    let condition = Condition::Or(vec![
        matches_fan.clone(),
        Condition::Value(absent, ValuePredicate::Boolean(Equality::Eq, true)),
        Condition::DeviceState(device_id, Equality::Ne, ExpectedConnectivity::Online),
        matches_fan,
    ]);
    let trace = evaluate_conditions(&condition, &snapshot).unwrap();
    let expected: Value = serde_json::from_str(include_str!(
        "../../contracts/fixtures/rule/condition-trace.v1.json"
    ))
    .unwrap();
    assert_eq!(
        serde_json::to_value(ConditionTraceDocument::from(trace)).unwrap(),
        expected["mixedOr"]
    );
}
