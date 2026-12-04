//! Điều kiện thuần dùng chung cho thực thi và mô phỏng FEAT-TN-024.

use std::{cmp::Ordering, collections::BTreeMap};

use chrono::{DateTime, Datelike, NaiveDateTime, NaiveTime, TimeDelta, Utc, Weekday};
use uuid::Uuid;

use crate::template_value::DecimalLiteral;

/// Tuổi tối đa của mẫu đủ điều kiện, tính từ thời điểm đo.
pub(crate) const SAMPLE_FRESHNESS: TimeDelta = TimeDelta::seconds(15);

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct StreamBinding {
    pub device_id: Uuid,
    pub stream: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Truth {
    False,
    Unknown,
    True,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Equality {
    Eq,
    Ne,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NumericOperator {
    Eq,
    Ne,
    Gt,
    Gte,
    Lt,
    Lte,
}

impl NumericOperator {
    /**
     * Áp toán tử lên thứ tự decimal để dùng chung với ngưỡng trigger.
     * Input
     * Param: self — toán tử NUMBER từ điều kiện đã kiểm tra.
     * Param: ordering — thứ tự của số đo so với literal.
     * Output: số đo thỏa toán tử hay không.
     */
    pub(crate) fn matches(self, ordering: Ordering) -> bool {
        match self {
            Self::Eq => ordering.is_eq(),
            Self::Ne => !ordering.is_eq(),
            Self::Gt => ordering.is_gt(),
            Self::Gte => !ordering.is_lt(),
            Self::Lt => ordering.is_lt(),
            Self::Lte => !ordering.is_gt(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ValuePredicate {
    Number(NumericOperator, DecimalLiteral),
    Boolean(Equality, bool),
    Enum(Equality, EnumValue),
}

impl ValuePredicate {
    /**
     * So sánh mẫu theo kiểu stream đã pin để điều kiện và ngưỡng không lệch nghĩa.
     * Input
     * Param: self — toán tử và literal đã kiểm tra.
     * Param: value — giá trị mẫu từ nguồn đã pin.
     * Output: mẫu có thỏa predicate hay không.
     * # Errors
     * kiểu mẫu không khớp kiểu predicate.
     */
    pub(crate) fn matches(&self, value: &SampleValue) -> Result<bool, EvaluationError> {
        match (self, value) {
            (Self::Number(op, literal), SampleValue::Number(value)) => {
                Ok(op.matches(value.numeric_cmp(literal)))
            }
            (Self::Boolean(op, literal), SampleValue::Boolean(value)) => {
                Ok((value == literal) == (*op == Equality::Eq))
            }
            (Self::Enum(op, literal), SampleValue::Enum(value)) => {
                Ok((value == literal) == (*op == Equality::Eq))
            }
            _ => Err(EvaluationError::ValueTypeMismatch),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EnumValue {
    Text(String),
    Number(DecimalLiteral),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SampleValue {
    Number(DecimalLiteral),
    Boolean(bool),
    Enum(EnumValue),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Measurement {
    Null,
    ClockUnsynced,
    NotRuleEligible,
    Good {
        value: SampleValue,
        observed_at: DateTime<Utc>,
        received_at: DateTime<Utc>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Connectivity {
    Online,
    Offline,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExpectedConnectivity {
    Online,
    Offline,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Presence {
    pub connectivity: Connectivity,
    pub last_seen: Option<DateTime<Utc>>,
    pub trusted: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Condition {
    And(Vec<Condition>),
    Or(Vec<Condition>),
    Value(StreamBinding, ValuePredicate),
    DeviceState(Uuid, Equality, ExpectedConnectivity),
    TimeWindow {
        timezone: String,
        start: NaiveTime,
        end: NaiveTime,
        weekdays: Vec<Weekday>,
    },
}

/// Đầu vào đã chốt cùng một lần đọc, sau khi xác minh scope và pin.
pub struct ConditionSnapshot {
    pub evaluation_at: DateTime<Utc>,
    /// Loader chọn marker mới nhất, kể cả khi marker không đủ điều kiện.
    pub measurements: BTreeMap<StreamBinding, Measurement>,
    pub presence: BTreeMap<Uuid, Presence>,
    /// Adapter chuyển cùng `evaluation_at` sang mỗi múi giờ IANA đã pin.
    pub local_times: BTreeMap<String, NaiveDateTime>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TraceReason {
    AndFalse,
    AndTrue,
    AndUnknown,
    OrTrue,
    OrFalse,
    OrUnknown,
    EmptyConditionsTrue,
    ComparisonTrue,
    ComparisonFalse,
    Missing,
    NullValue,
    ClockUnsynced,
    NotRuleEligible,
    FutureTimestamp,
    Stale,
    PresenceUnknown,
    WindowInside,
    WindowOutside,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InputRef {
    Stream(StreamBinding),
    Device(Uuid),
    Timezone(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConditionKind {
    And,
    Or,
    Value,
    DeviceState,
    TimeWindow,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TraceNode {
    pub path: String,
    pub kind: ConditionKind,
    pub truth: Truth,
    pub reason: TraceReason,
    pub input: Option<InputRef>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConditionTrace {
    pub evaluation_at: DateTime<Utc>,
    pub root_truth: Truth,
    pub nodes: Vec<TraceNode>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EvaluationError {
    InvalidTree,
    ValueTypeMismatch,
    MissingLocalTime,
}

/**
 * Đánh giá một cây điều kiện trên snapshot bất biến; trace giữ cả nhánh không quyết định kết quả.
 * Input
 * Param: root — nhóm gốc của revision đã pin.
 * Param: snapshot — dữ liệu đã kiểm quyền, marker và đồng hồ của cùng lần đánh giá.
 * Output: kết quả gốc và trace DFS theo JSON Pointer, không thực hiện action.
 * # Errors
 * cấu trúc AST sai, snapshot lệch kiểu hoặc thiếu chuyển đổi múi giờ.
 */
pub fn evaluate_conditions(
    root: &Condition,
    snapshot: &ConditionSnapshot,
) -> Result<ConditionTrace, EvaluationError> {
    if !matches!(root, Condition::And(_) | Condition::Or(_)) {
        return Err(EvaluationError::InvalidTree);
    }
    let mut nodes = Vec::new();
    let mut leaves = 0;
    let root_truth = evaluate_node(
        root,
        snapshot,
        "/conditions".into(),
        0,
        &mut leaves,
        &mut nodes,
    )?;
    Ok(ConditionTrace {
        evaluation_at: snapshot.evaluation_at,
        root_truth,
        nodes,
    })
}

/**
 * Duyệt trong giới hạn FEAT-TN-023 để tạo trace trước khi trả kết quả cho nhóm cha.
 * Input
 * Param: node — nút đang thăm.
 * Param: snapshot — nguồn đầu vào chung cho toàn cây.
 * Param: path — JSON Pointer đến nút.
 * Param: `parent_groups` — số nhóm tổ tiên.
 * Param: leaves — bộ đếm số lá đã đọc.
 * Param: nodes — danh sách trace theo thứ tự DFS.
 * Output: kết quả của nút.
 * # Errors
 * AST sai giới hạn hoặc dữ liệu snapshot không nhất quán.
 */
fn evaluate_node(
    node: &Condition,
    snapshot: &ConditionSnapshot,
    path: String,
    parent_groups: usize,
    leaves: &mut usize,
    nodes: &mut Vec<TraceNode>,
) -> Result<Truth, EvaluationError> {
    let (kind, truth, reason, input) = match node {
        Condition::And(children) | Condition::Or(children) => {
            return evaluate_group(
                matches!(node, Condition::And(_)),
                children,
                snapshot,
                &path,
                parent_groups,
                leaves,
                nodes,
            );
        }
        Condition::Value(binding, predicate) => {
            let (truth, reason) = evaluate_value(
                predicate,
                snapshot.measurements.get(binding),
                snapshot.evaluation_at,
            )?;
            (
                ConditionKind::Value,
                truth,
                reason,
                InputRef::Stream(binding.clone()),
            )
        }
        Condition::DeviceState(device_id, operator, expected) => {
            let effective = snapshot
                .presence
                .get(device_id)
                .map_or(Connectivity::Unknown, |presence| {
                    effective_connectivity(*presence, snapshot.evaluation_at)
                });
            let (truth, reason) = match (effective, expected) {
                (Connectivity::Unknown, _) => (Truth::Unknown, TraceReason::PresenceUnknown),
                (Connectivity::Online, ExpectedConnectivity::Online)
                | (Connectivity::Offline, ExpectedConnectivity::Offline) => {
                    comparison(*operator == Equality::Eq)
                }
                _ => comparison(*operator == Equality::Ne),
            };
            (
                ConditionKind::DeviceState,
                truth,
                reason,
                InputRef::Device(*device_id),
            )
        }
        Condition::TimeWindow {
            timezone,
            start,
            end,
            weekdays,
        } => {
            if weekdays.is_empty() || start == end {
                return Err(EvaluationError::InvalidTree);
            }
            let local = snapshot
                .local_times
                .get(timezone)
                .ok_or(EvaluationError::MissingLocalTime)?;
            let (clock, weekday) = (local.time(), local.weekday());
            // Phần sau nửa đêm thuộc weekday bắt đầu cửa sổ.
            let inside = if start < end {
                weekdays.contains(&weekday) && (*start..*end).contains(&clock)
            } else {
                (clock >= *start && weekdays.contains(&weekday))
                    || (clock < *end && weekdays.contains(&weekday.pred()))
            };
            let (truth, reason) = if inside {
                (Truth::True, TraceReason::WindowInside)
            } else {
                (Truth::False, TraceReason::WindowOutside)
            };
            (
                ConditionKind::TimeWindow,
                truth,
                reason,
                InputRef::Timezone(timezone.clone()),
            )
        }
    };
    *leaves += 1;
    if *leaves > 8 {
        return Err(EvaluationError::InvalidTree);
    }
    nodes.push(TraceNode {
        path,
        kind,
        truth,
        reason,
        input: Some(input),
    });
    Ok(truth)
}

/**
 * Gộp nhóm theo bảng ba trị sau khi ghi trace đầy đủ của từng nút con.
 * Input
 * Param: and — true cho AND, false cho OR.
 * Param: children — các nút con theo thứ tự của revision.
 * Param: snapshot — nguồn đã chốt cho mọi nhánh.
 * Param: path — JSON Pointer của nhóm.
 * Param: `parent_groups` — chiều sâu trước nhóm hiện tại.
 * Param: leaves — bộ đếm số lá đã thăm.
 * Param: nodes — trace DFS đang được điền.
 * Output: chân trị ba giá trị của nhóm.
 * # Errors
 * AST vượt giới hạn hoặc đầu vào của nút con không nhất quán.
 */
fn evaluate_group(
    and: bool,
    children: &[Condition],
    snapshot: &ConditionSnapshot,
    path: &str,
    parent_groups: usize,
    leaves: &mut usize,
    nodes: &mut Vec<TraceNode>,
) -> Result<Truth, EvaluationError> {
    let index = nodes.len();
    if parent_groups >= 2 || (children.is_empty() && !(and && parent_groups == 0)) {
        return Err(EvaluationError::InvalidTree);
    }
    let kind = if and {
        ConditionKind::And
    } else {
        ConditionKind::Or
    };
    let mut truth = if and { Truth::True } else { Truth::False };
    // Đặt trace nhóm trước các lá, nhưng vẫn duyệt đủ để không che lỗi hoặc UNKNOWN.
    nodes.push(TraceNode {
        path: path.to_owned(),
        kind,
        truth,
        reason: TraceReason::EmptyConditionsTrue,
        input: None,
    });
    for (child_index, child) in children.iter().enumerate() {
        let child_truth = evaluate_node(
            child,
            snapshot,
            format!("{path}/children/{child_index}"),
            parent_groups + 1,
            leaves,
            nodes,
        )?;
        truth = if and {
            truth.min_truth(child_truth)
        } else {
            truth.max_truth(child_truth)
        };
    }
    let reason = match (and, truth) {
        (true, Truth::True) if children.is_empty() => TraceReason::EmptyConditionsTrue,
        (true, Truth::True) => TraceReason::AndTrue,
        (true, Truth::False) => TraceReason::AndFalse,
        (true, Truth::Unknown) => TraceReason::AndUnknown,
        (false, Truth::True) => TraceReason::OrTrue,
        (false, Truth::False) => TraceReason::OrFalse,
        (false, Truth::Unknown) => TraceReason::OrUnknown,
    };
    nodes[index].truth = truth;
    nodes[index].reason = reason;
    Ok(truth)
}

impl Truth {
    /// Gộp hai vế AND theo bảng ba trị với FALSE quyết định.
    fn min_truth(self, other: Self) -> Self {
        match (self, other) {
            (Self::False, _) | (_, Self::False) => Self::False,
            (Self::True, Self::True) => Self::True,
            _ => Self::Unknown,
        }
    }

    /// Gộp hai vế OR theo bảng ba trị với TRUE quyết định.
    fn max_truth(self, other: Self) -> Self {
        match (self, other) {
            (Self::True, _) | (_, Self::True) => Self::True,
            (Self::False, Self::False) => Self::False,
            _ => Self::Unknown,
        }
    }
}

/**
 * Tính connectivity hiệu lực trên snapshot, kể cả khi watchdog chưa ghi OFFLINE.
 * Input
 * Param: presence — trạng thái lưu và bằng chứng thời điểm nhận cuối.
 * Param: `evaluation_at` — thời điểm đã chốt cho cả lần đánh giá.
 * Output: connectivity hiện tại hoặc UNKNOWN nếu nguồn không đáng tin.
 */
pub(crate) fn effective_connectivity(
    presence: Presence,
    evaluation_at: DateTime<Utc>,
) -> Connectivity {
    if !presence.trusted || presence.last_seen.is_some_and(|time| time > evaluation_at) {
        return Connectivity::Unknown;
    }
    match (presence.connectivity, presence.last_seen) {
        (Connectivity::Online, None) => Connectivity::Unknown,
        (Connectivity::Online, Some(last_seen))
            if evaluation_at - last_seen > TimeDelta::seconds(30) =>
        {
            Connectivity::Offline
        }
        (connectivity, _) => connectivity,
    }
}

/**
 * Kiểm cả kiểu và độ mới của marker VALUE, giữ lý do UNKNOWN thay vì fallback.
 * Input
 * Param: predicate — phép so sánh đã pin cho stream.
 * Param: measurement — marker mới nhất hoặc None nếu stream chưa có mẫu.
 * Param: `evaluation_at` — đồng hồ cố định cho toàn cây.
 * Output: bảng ba trị cùng lý do cho trace.
 * # Errors
 * kiểu dữ liệu không khớp literal đã pin, kể cả khi mẫu cũ.
 */
fn evaluate_value(
    predicate: &ValuePredicate,
    measurement: Option<&Measurement>,
    evaluation_at: DateTime<Utc>,
) -> Result<(Truth, TraceReason), EvaluationError> {
    let (value, observed_at, received_at) = match measurement {
        None => return Ok((Truth::Unknown, TraceReason::Missing)),
        Some(Measurement::Null) => return Ok((Truth::Unknown, TraceReason::NullValue)),
        Some(Measurement::ClockUnsynced) => {
            return Ok((Truth::Unknown, TraceReason::ClockUnsynced));
        }
        Some(Measurement::NotRuleEligible) => {
            return Ok((Truth::Unknown, TraceReason::NotRuleEligible));
        }
        Some(Measurement::Good {
            value,
            observed_at,
            received_at,
        }) => (value, *observed_at, *received_at),
    };
    let matched = predicate.matches(value)?;
    if observed_at > evaluation_at || received_at > evaluation_at {
        return Ok((Truth::Unknown, TraceReason::FutureTimestamp));
    }
    if evaluation_at - observed_at > SAMPLE_FRESHNESS {
        return Ok((Truth::Unknown, TraceReason::Stale));
    }
    Ok(comparison(matched))
}

/// Gắn kết quả so sánh xác định với mã lý do chung cho trace.
fn comparison(matched: bool) -> (Truth, TraceReason) {
    if matched {
        (Truth::True, TraceReason::ComparisonTrue)
    } else {
        (Truth::False, TraceReason::ComparisonFalse)
    }
}
