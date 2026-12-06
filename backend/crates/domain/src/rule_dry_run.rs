//! Chiếu timeline dry-run FEAT-TN-029 mà không nhận port persistence hoặc dispatch.

use chrono::{DateTime, Utc};

use crate::rule_condition::{
    Condition, ConditionSnapshot, ConditionTrace, EvaluationError, Truth, evaluate_conditions,
};
use crate::rule_threshold::{
    ThresholdDecision, ThresholdError, ThresholdPhase, ThresholdPolicy, ThresholdSample,
    ThresholdState,
};
use crate::rule_wait::{WaitDecision, WaitError, check_wait, wait_due_at};

/// Kết quả guard trên dữ liệu mô phỏng đã authorize, chưa có side effect.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PredictedGuard<R> {
    Admit,
    Skip(R),
    Fail(R),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SimulationAction<R> {
    SetValue(PredictedGuard<R>),
    Wait(u16),
    Notify(PredictedGuard<R>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PredictedOutcome<R> {
    WouldAdmit,
    WouldSkip(R),
    WouldFail(R),
    WouldWait { until: DateTime<Utc> },
    WouldSkipDeadline,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TimelineStep<R> {
    pub index: usize,
    pub planned_at: DateTime<Utc>,
    pub outcome: PredictedOutcome<R>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct SimulationResult<R> {
    pub condition_trace: ConditionTrace,
    pub action_timeline: Vec<TimelineStep<R>>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SimulationError {
    Condition(EvaluationError),
    Timeline(WaitError),
}

#[derive(Debug, PartialEq, Eq)]
pub enum ThresholdSimulationError {
    TooManySamples,
    InvalidSampleTime { index: usize },
    Transition(ThresholdError),
    Cancelled,
}

/**
 * Chạy lại hold, clear và cooldown bằng FEAT025 trên state mới của chính lần mô phỏng.
 * Mỗi bước dùng đồng hồ tại receivedAt để giữ nghĩa freshness của evaluator runtime.
 * Param: policy — predicate và thời lượng từ draft/version đã xác minh.
 * Param: samples — điểm đã chuẩn hóa kiểu/quality và kiểm binding, theo thứ tự gửi.
 * Param: simulated_at — mốc cuối của kịch bản, không nhận điểm sau mốc này.
 * Output: một quyết định FEAT025 cho mỗi điểm theo đúng thứ tự đầu vào.
 * Errors: quá 1000 điểm, điểm lùi thời gian hoặc vượt clock, hay lỗi predicate.
 */
pub fn simulate_threshold(
    policy: &ThresholdPolicy,
    samples: &[ThresholdSample],
    simulated_at: DateTime<Utc>,
) -> Result<Vec<ThresholdDecision>, ThresholdSimulationError> {
    simulate_threshold_until(policy, samples, simulated_at, || false)
}

/**
 * Dùng cùng transition FEAT025 với checkpoint hủy theo budget của request.
 * Input
 * Param: policy — ngưỡng/hold/cooldown đã validate.
 * Param: samples — các điểm đã chuẩn hóa theo thứ tự nhận.
 * Param: simulated_at — mốc logic cuối của kịch bản.
 * Param: cancelled — kiểm deadline hoặc disconnect trước mỗi điểm.
 * Output: toàn bộ quyết định theo thứ tự mẫu; khi hủy không trả trace từng phần.
 */
pub fn simulate_threshold_until(
    policy: &ThresholdPolicy,
    samples: &[ThresholdSample],
    simulated_at: DateTime<Utc>,
    mut cancelled: impl FnMut() -> bool,
) -> Result<Vec<ThresholdDecision>, ThresholdSimulationError> {
    // FEAT029 giới hạn công việc kể cả khi caller chưa có HTTP body limit.
    if samples.len() > 1000 {
        return Err(ThresholdSimulationError::TooManySamples);
    }
    let mut state = ThresholdState {
        phase: ThresholdPhase::Armed,
        last_seen_sample: None,
        cooldown_until: None,
    };
    let mut previous_at = None;
    let mut decisions = Vec::with_capacity(samples.len());
    for (index, sample) in samples.iter().enumerate() {
        if cancelled() {
            return Err(ThresholdSimulationError::Cancelled);
        }
        let received_at = sample.order.received_at;
        if received_at > simulated_at || previous_at.is_some_and(|at| received_at < at) {
            return Err(ThresholdSimulationError::InvalidSampleTime { index });
        }
        previous_at = Some(received_at);
        let (next, decision) = state
            .consume(policy, sample, received_at)
            .map_err(ThresholdSimulationError::Transition)?;
        state = next;
        decisions.push(decision);
    }
    Ok(decisions)
}

/**
 * Dùng evaluator runtime trên snapshot mô phỏng; timeline chỉ có khi trigger đủ điều kiện và IF TRUE.
 * Input: AST, snapshot, kết quả trigger đã chuẩn hóa và các action dự báo từ cùng kịch bản.
 * Output: trace đầy đủ và timeline dùng đúng đồng hồ snapshot, không dùng port ghi hoặc dispatch.
 * # Errors
 * AST, snapshot hoặc cấu hình WAIT không hợp lệ.
 */
pub fn simulate<R: Copy>(
    conditions: &Condition,
    snapshot: &ConditionSnapshot,
    trigger_eligible: bool,
    actions: &[SimulationAction<R>],
    deadline: DateTime<Utc>,
    stop_on_failure: bool,
) -> Result<SimulationResult<R>, SimulationError> {
    let condition_trace =
        evaluate_conditions(conditions, snapshot).map_err(SimulationError::Condition)?;
    let action_timeline = if trigger_eligible && condition_trace.root_truth == Truth::True {
        project_timeline(actions, snapshot.evaluation_at, deadline, stop_on_failure)
            .map_err(SimulationError::Timeline)?
    } else {
        Vec::new()
    };
    Ok(SimulationResult {
        condition_trace,
        action_timeline,
    })
}

/**
 * Chiếu các bước đã qua evaluator và guard mô phỏng lên đồng hồ riêng của request.
 * Input
 * Param: actions — kịch bản đã authorize/validate, với guard từ snapshot mô phỏng.
 * Param: `started_at` — mốc bắt đầu mô phỏng đã pin cho request.
 * Param: deadline — deadline tuyệt đối đã tính theo policy của revision.
 * Param: `stop_on_failure` — policy STOP dừng sau lỗi dự báo; CONTINUE xét bước tiếp.
 * Output: timeline dự báo theo index, dừng nếu WAIT đụng deadline hoặc lỗi STOP.
 * # Errors
 * duration hoặc timestamp WAIT không hợp lệ.
 */
pub fn project_timeline<R: Copy>(
    actions: &[SimulationAction<R>],
    started_at: DateTime<Utc>,
    deadline: DateTime<Utc>,
    stop_on_failure: bool,
) -> Result<Vec<TimelineStep<R>>, WaitError> {
    let mut timeline = Vec::with_capacity(actions.len());
    let mut planned_at = started_at;
    for (index, action) in actions.iter().enumerate() {
        let outcome = if planned_at >= deadline {
            PredictedOutcome::WouldSkipDeadline
        } else {
            match *action {
                SimulationAction::SetValue(guard) | SimulationAction::Notify(guard) => {
                    match guard {
                        PredictedGuard::Admit => PredictedOutcome::WouldAdmit,
                        PredictedGuard::Skip(reason) => PredictedOutcome::WouldSkip(reason),
                        PredictedGuard::Fail(reason) => PredictedOutcome::WouldFail(reason),
                    }
                }
                SimulationAction::Wait(seconds) => {
                    let until = wait_due_at(planned_at, seconds)?;
                    if check_wait(until, deadline, until) == WaitDecision::CancelledDeadline {
                        PredictedOutcome::WouldSkipDeadline
                    } else {
                        PredictedOutcome::WouldWait { until }
                    }
                }
            }
        };
        timeline.push(TimelineStep {
            index,
            planned_at,
            outcome,
        });
        match outcome {
            PredictedOutcome::WouldWait { until } => planned_at = until,
            PredictedOutcome::WouldSkipDeadline => break,
            PredictedOutcome::WouldFail(_) if stop_on_failure => break,
            _ => {}
        }
    }
    Ok(timeline)
}
