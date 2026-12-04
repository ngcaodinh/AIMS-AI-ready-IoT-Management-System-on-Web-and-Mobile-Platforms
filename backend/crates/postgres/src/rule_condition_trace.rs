//! Projection JSON v1 của condition trace nội bộ, tách snapshot có giá trị mẫu.

use chrono::{DateTime, Utc};
use iot_domain::rule_condition::{
    ConditionKind, ConditionTrace, InputRef, TraceNode, TraceReason, Truth,
};
use serde::Serialize;
use uuid::Uuid;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConditionTraceDocument {
    trace_version: u8,
    evaluation_at: DateTime<Utc>,
    root_truth: &'static str,
    nodes: Vec<Node>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Node {
    path: String,
    kind: &'static str,
    truth: &'static str,
    reason_code: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    input_ref: Option<Input>,
}

#[derive(Serialize)]
#[serde(
    tag = "kind",
    rename_all = "SCREAMING_SNAKE_CASE",
    rename_all_fields = "camelCase"
)]
enum Input {
    Stream { device_id: Uuid, stream: String },
    Device { device_id: Uuid },
    Timezone { timezone: String },
}

impl From<ConditionTrace> for ConditionTraceDocument {
    /**
     * Đóng gói trace đã đánh giá thành document lưu cho RuleExecution của cùng version.
     * Input
     * Param: trace — kết quả của evaluator thuần đã giữ node theo DFS.
     * Output: trace v1 và khóa tham chiếu snapshot, không nhân bản giá trị mẫu.
     */
    fn from(trace: ConditionTrace) -> Self {
        Self {
            trace_version: 1,
            evaluation_at: trace.evaluation_at,
            root_truth: truth_code(trace.root_truth),
            nodes: trace.nodes.into_iter().map(Node::from).collect(),
        }
    }
}

impl From<TraceNode> for Node {
    /// Giữ JSON Pointer và lý do finite; group không có inputRef.
    fn from(node: TraceNode) -> Self {
        let kind = match node.kind {
            ConditionKind::And => "AND",
            ConditionKind::Or => "OR",
            ConditionKind::Value => "VALUE",
            ConditionKind::DeviceState => "DEVICE_STATE",
            ConditionKind::TimeWindow => "TIME_WINDOW",
        };
        let input_ref = node.input.map(|input| match input {
            InputRef::Stream(binding) => Input::Stream {
                device_id: binding.device_id,
                stream: binding.stream,
            },
            InputRef::Device(device_id) => Input::Device { device_id },
            InputRef::Timezone(timezone) => Input::Timezone { timezone },
        });
        Self {
            path: node.path,
            kind,
            truth: truth_code(node.truth),
            reason_code: reason_code(node.reason),
            input_ref,
        }
    }
}

/// Ánh xạ ba chân trị độc lập với format debug của enum domain.
fn truth_code(truth: Truth) -> &'static str {
    match truth {
        Truth::True => "TRUE",
        Truth::False => "FALSE",
        Truth::Unknown => "UNKNOWN",
    }
}

/// Giữ reason code hữu hạn, chỉ đổi khi version contract được cập nhật.
fn reason_code(reason: TraceReason) -> &'static str {
    match reason {
        TraceReason::AndFalse => "AND_FALSE",
        TraceReason::AndTrue => "AND_TRUE",
        TraceReason::AndUnknown => "AND_UNKNOWN",
        TraceReason::OrTrue => "OR_TRUE",
        TraceReason::OrFalse => "OR_FALSE",
        TraceReason::OrUnknown => "OR_UNKNOWN",
        TraceReason::EmptyConditionsTrue => "EMPTY_CONDITIONS_TRUE",
        TraceReason::ComparisonTrue => "COMPARISON_TRUE",
        TraceReason::ComparisonFalse => "COMPARISON_FALSE",
        TraceReason::Missing => "MISSING",
        TraceReason::NullValue => "NULL_VALUE",
        TraceReason::ClockUnsynced => "CLOCK_UNSYNCED",
        TraceReason::NotRuleEligible => "NOT_RULE_ELIGIBLE",
        TraceReason::FutureTimestamp => "FUTURE_TIMESTAMP",
        TraceReason::Stale => "STALE",
        TraceReason::PresenceUnknown => "PRESENCE_UNKNOWN",
        TraceReason::WindowInside => "WINDOW_INSIDE",
        TraceReason::WindowOutside => "WINDOW_OUTSIDE",
    }
}
