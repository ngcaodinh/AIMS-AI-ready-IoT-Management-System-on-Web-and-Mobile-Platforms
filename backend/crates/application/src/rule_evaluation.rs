//! FEAT-TN-024: một decision, snapshot và receipt dưới scope của owner thực sự.

use chrono::{DateTime, Utc};
use iot_domain::rule_condition::{
    Condition, ConditionSnapshot, ConditionTrace, Truth, evaluate_conditions,
};
use uuid::Uuid;

use crate::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
};

/// Intake nội bộ cung cấp identity đã chốt từ source commit; không lấy các field này từ HTTP.
pub struct RuleTriggerIntake {
    pub workspace_id: Uuid,
    pub rule_id: Uuid,
    pub rule_version_id: Uuid,
    pub generation: i64,
    pub stable_trigger_id: String,
    pub intake_expires_at: DateTime<Utc>,
}

pub struct RuleEvaluationFence {
    pub owner: Uuid,
    pub is_admin: bool,
    pub current: bool,
}

pub struct RuleEvaluationFrame<E> {
    pub conditions: Condition,
    pub snapshot: ConditionSnapshot,
    pub evidence: E,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReceiptDecision {
    NoMatch,
    Admitted,
    Suppressed,
    Rejected,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RuleDecisionReceipt {
    pub decision: ReceiptDecision,
    pub execution_id: Option<Uuid>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleEvaluationOutcome {
    RecordedNoMatch(Uuid),
    Replay(RuleDecisionReceipt),
    StaleIntake,
    /// Root TRUE phải được chuyển vào coordinator cùng transaction mới với các guard hiện hành.
    RequiresAdmission,
}

pub trait RuleEvaluationTransaction: IdentityTransaction {
    type Evidence: Send;

    /// Khóa owner hiện hành, workspace/membership và rule/runtime trước đọc receipt hoặc binding.
    fn lock_evaluation_rule(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> impl Future<Output = Result<RuleEvaluationFence, ApplicationError>> + Send;

    /// Đọc decision đã commit theo identity gốc, không cần đọc latest trên đường replay.
    fn evaluation_receipt(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> impl Future<Output = Result<Option<RuleDecisionReceipt>, ApplicationError>> + Send;

    /// Đọc clock server dưới fence để loại trigger đã hết quyền/thời hạn trước snapshot.
    fn evaluation_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Khóa Device theo UUID, xác minh toàn bộ pin và chụp clock/snapshot nhất quán.
    fn evaluation_snapshot(
        &mut self,
        intake: &RuleTriggerIntake,
        fence: &RuleEvaluationFence,
    ) -> impl Future<Output = Result<RuleEvaluationFrame<Self::Evidence>, ApplicationError>> + Send;

    /// Stage terminal NO_MATCH, bản sao evidence và receipt; không chạm quota/ActionJob.
    fn stage_no_match(
        &mut self,
        intake: &RuleTriggerIntake,
        fence: &RuleEvaluationFence,
        trace: ConditionTrace,
        evidence: Self::Evidence,
    ) -> impl Future<Output = Result<Uuid, ApplicationError>> + Send;

    /// Kết thúc ngay transaction không có decision để nhả khóa dưới protocol của adapter.
    fn rollback_evaluation(self) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

pub struct RuleEvaluationService<S> {
    store: S,
}

impl<S: IdentityStore<Transaction: RuleEvaluationTransaction>> RuleEvaluationService<S> {
    /// Dùng cùng store cho IAM fence, snapshot và terminal commit.
    #[must_use]
    pub const fn new(store: S) -> Self {
        Self { store }
    }

    /**
     * Hoàn tất quyết định FALSE/UNKNOWN từ source đã commit; TRUE không cấp dispatch.
     * Input
     * Param: self — service có quyền do composition của worker cung cấp.
     * Param: intake — identity và hạn intake đã xác thực ở source.
     * Output: outcome terminal đã commit, replay, stale hoặc cần admission có guard.
     * # Errors
     * Scope/authority bị thu hồi, immutable data sai hoặc lỗi DB; không giả thành NO_MATCH.
     */
    pub async fn evaluate(
        &self,
        intake: &RuleTriggerIntake,
    ) -> Result<RuleEvaluationOutcome, ApplicationError> {
        if intake.generation <= 0
            || intake.stable_trigger_id.is_empty()
            || intake.stable_trigger_id.contains('\0')
        {
            return Err(ApplicationError::InvalidInput);
        }
        let mut tx = self.store.begin().await?;
        let result = Self::evaluate_locked(&mut tx, intake).await;
        match result {
            Ok(
                outcome @ (RuleEvaluationOutcome::RecordedNoMatch(_)
                | RuleEvaluationOutcome::Replay(_)),
            ) => {
                tx.commit().await?;
                Ok(outcome)
            }
            result => {
                // Không dựa vào Drop để trả khóa: driver có thể đợi lần flush kế tiếp.
                tx.rollback_evaluation().await?;
                result
            }
        }
    }

    /**
     * Stage quyết định dưới transaction đang giữ authority, để caller xác nhận sau ACK.
     * Input: tx giữ các khóa; intake chứa stable ID/TTL đã xác thực từ source.
     * Output: verdict để caller chọn commit hoặc rollback rõ ràng.
     * # Errors
     * Scope, immutable data hoặc storage không hợp lệ.
     */
    async fn evaluate_locked(
        tx: &mut S::Transaction,
        intake: &RuleTriggerIntake,
    ) -> Result<RuleEvaluationOutcome, ApplicationError> {
        let fence = tx.lock_evaluation_rule(intake).await?;
        if let Some(receipt) = tx.evaluation_receipt(intake).await? {
            return Ok(RuleEvaluationOutcome::Replay(receipt));
        }
        if !fence.current || tx.evaluation_now().await? >= intake.intake_expires_at {
            return Ok(RuleEvaluationOutcome::StaleIntake);
        }
        let frame = tx.evaluation_snapshot(intake, &fence).await?;
        // Không tạo decision nếu trigger hết hạn trong lúc chờ Device/runtime.
        if frame.snapshot.evaluation_at >= intake.intake_expires_at {
            return Ok(RuleEvaluationOutcome::StaleIntake);
        }
        let trace = evaluate_conditions(&frame.conditions, &frame.snapshot)
            .map_err(|_| ApplicationError::Unavailable)?;
        if trace.root_truth == Truth::True {
            return Ok(RuleEvaluationOutcome::RequiresAdmission);
        }
        let id = tx
            .stage_no_match(intake, &fence, trace, frame.evidence)
            .await?;
        Ok(RuleEvaluationOutcome::RecordedNoMatch(id))
    }
}
