//! PG transaction 024 dùng canonical tables cho authority, decision và evidence.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::WorkspaceTransaction,
    rule_evaluation::{
        ReceiptDecision, RuleDecisionReceipt, RuleEvaluationFence, RuleEvaluationFrame,
        RuleEvaluationTransaction, RuleTriggerIntake,
    },
};
use iot_domain::{
    rule_condition::{ConditionTrace, Truth},
    workspace::WorkspaceRole,
};
use sqlx::{Row, types::Json};
use uuid::Uuid;

use crate::{
    ConditionTraceDocument, PgUnitOfWork, rule_runtime::PendingExecutionCapacity, storage_error,
};

pub(crate) mod dry_run;
mod snapshot;
pub use snapshot::compile_predicate;
use snapshot::read_frame;
pub(crate) use snapshot::{Evidence, parse_value};

impl PgUnitOfWork {
    /// Giữ User/Workspace/Membership trước quota, rồi mới giữ Rule/RuleRuntime cho admission.
    pub(crate) async fn lock_rule_admission(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> Result<(RuleEvaluationFence, PendingExecutionCapacity), ApplicationError> {
        let (owner, role) = self.lock_evaluation_owner(intake).await?;
        let quota = self.lock_execution_capacity(intake.workspace_id).await?;
        let fence = self
            .read_locked_evaluation_rule(intake, owner, role)
            .await?;
        Ok((fence, quota))
    }

    /// Tìm owner từ Rule đã lưu, giữ account và quyền workspace hiện hành trước mọi receipt.
    async fn lock_evaluation_owner(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> Result<(Uuid, WorkspaceRole), ApplicationError> {
        // Resolve owner trước lock chỉ để biết User nào phải khóa; không dùng kết quả làm authority.
        let owner: Uuid = sqlx::query_scalar(
            "SELECT owner_user_id FROM rules WHERE workspace_id=$1 AND rule_id=$2",
        )
        .bind(intake.workspace_id)
        .bind(intake.rule_id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?
        .ok_or(ApplicationError::Forbidden)?;
        let active: Option<bool> = sqlx::query_scalar(
            "SELECT account_status='ACTIVE' AND NOT must_change_password
            FROM users WHERE user_id=$1 FOR SHARE",
        )
        .bind(owner)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if active != Some(true) {
            return Err(ApplicationError::Forbidden);
        }
        let authority = self.lock_workspace(intake.workspace_id, owner).await?;
        if !authority.workspace_active || !authority.membership_active || !authority.grant_active {
            return Err(ApplicationError::Forbidden);
        }
        Ok((owner, authority.role))
    }

    /// Kiểm Rule và runtime dưới Workspace đang giữ, sau quota nếu caller admission.
    pub(crate) async fn read_locked_evaluation_rule(
        &mut self,
        intake: &RuleTriggerIntake,
        owner: Uuid,
        role: WorkspaceRole,
    ) -> Result<RuleEvaluationFence, ApplicationError> {
        // Khóa runtime trước aggregate để cùng thứ tự với fence của enable/disable.
        let runtime: Option<(i64, Option<Uuid>)> = sqlx::query_as(
            "SELECT active_generation,current_rule_version_id FROM rule_runtime
             WHERE workspace_id=$1 AND rule_id=$2 FOR SHARE",
        )
        .bind(intake.workspace_id)
        .bind(intake.rule_id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        // Kiểm lại owner và con trỏ trong Rule đã khóa trước khi dùng runtime vừa đọc.
        let current_rule: Option<(bool, Option<Uuid>)> = sqlx::query_as(
            "SELECT lifecycle_status='ENABLED',active_rule_version_id
             FROM rules WHERE workspace_id=$1 AND rule_id=$2 AND owner_user_id=$3 FOR SHARE",
        )
        .bind(intake.workspace_id)
        .bind(intake.rule_id)
        .bind(owner)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let Some((enabled, version)) = current_rule else {
            return Err(ApplicationError::Forbidden);
        };
        Ok(RuleEvaluationFence {
            owner,
            is_admin: role == WorkspaceRole::Admin,
            current: enabled
                && version == Some(intake.rule_version_id)
                && runtime == Some((intake.generation, Some(intake.rule_version_id))),
        })
    }
}

impl RuleEvaluationTransaction for PgUnitOfWork {
    type Evidence = Evidence;

    /// Dẫn owner từ rule đã lưu; khóa User → workspace/current membership → rule/runtime và kiểm lại owner.
    async fn lock_evaluation_rule(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> Result<RuleEvaluationFence, ApplicationError> {
        let (owner, role) = self.lock_evaluation_owner(intake).await?;
        self.read_locked_evaluation_rule(intake, owner, role).await
    }
    /// Chỉ replay receipt của cùng workspace/rule/version và opaque trigger key, không đọc snapshot mới.
    async fn evaluation_receipt(
        &mut self,
        intake: &RuleTriggerIntake,
    ) -> Result<Option<RuleDecisionReceipt>, ApplicationError> {
        // Rule ID được chứng minh qua immutable version FK; không diễn giải receipt như authorization độc lập.
        let row=sqlx::query("SELECT r.decision,r.rule_execution_id,e.rule_execution_id IS NOT NULL AS same_execution
             FROM rule_trigger_receipts r JOIN rule_versions v
               ON (v.workspace_id,v.rule_version_id)=(r.workspace_id,r.rule_version_id)
             LEFT JOIN rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id,e.trigger_key)
                =(r.workspace_id,r.rule_execution_id,r.rule_version_id,r.trigger_key)
                AND (r.decision<>'NO_MATCH' OR e.state='NO_MATCH')
             WHERE r.workspace_id=$1 AND v.rule_id=$2 AND r.rule_version_id=$3 AND r.trigger_key=$4
                AND r.decision IS NOT NULL")
            .bind(intake.workspace_id).bind(intake.rule_id).bind(intake.rule_version_id).bind(&intake.stable_trigger_id)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|row| {
            let decision = match row.try_get::<&str, _>("decision").map_err(storage_error)? {
                "NO_MATCH" => ReceiptDecision::NoMatch,
                "ADMITTED" => ReceiptDecision::Admitted,
                "SUPPRESSED" => ReceiptDecision::Suppressed,
                "REJECTED" => ReceiptDecision::Rejected,
                _ => return Err(ApplicationError::Unavailable),
            };
            let execution_id: Option<Uuid> =
                row.try_get("rule_execution_id").map_err(storage_error)?;
            let same_execution: bool = row.try_get("same_execution").map_err(storage_error)?;
            if (execution_id.is_some() && !same_execution)
                || (matches!(
                    decision,
                    ReceiptDecision::NoMatch | ReceiptDecision::Admitted
                ) && execution_id.is_none())
            {
                return Err(ApplicationError::Unavailable);
            }
            Ok(RuleDecisionReceipt {
                decision,
                execution_id,
            })
        })
        .transpose()
    }

    /// Lấy thời gian thật của DB sau lock, không snapshot thời gian bắt đầu transaction.
    async fn evaluation_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Load toàn bộ inputs đã authorize, cùng pin và clock theo immutable version.
    async fn evaluation_snapshot(
        &mut self,
        intake: &RuleTriggerIntake,
        fence: &RuleEvaluationFence,
    ) -> Result<RuleEvaluationFrame<Self::Evidence>, ApplicationError> {
        read_frame(self, intake, fence).await
    }

    /// Lưu terminal execution cùng trace/snapshot/receipt, không đụng worker, quota hay message.
    async fn stage_no_match(
        &mut self,
        intake: &RuleTriggerIntake,
        fence: &RuleEvaluationFence,
        trace: ConditionTrace,
        evidence: Self::Evidence,
    ) -> Result<Uuid, ApplicationError> {
        let now = trace.evaluation_at;
        let id = self
            .stage_no_match_execution(intake, fence, trace, evidence)
            .await?;
        sqlx::query("INSERT INTO rule_trigger_receipts(workspace_id,rule_version_id,trigger_key,decision,decided_at,rule_execution_id)
            VALUES($1,$2,$3,'NO_MATCH',$4,$5)")
            .bind(intake.workspace_id).bind(intake.rule_version_id).bind(&intake.stable_trigger_id)
            .bind(now).bind(id).execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(id)
    }

    /// Flush ROLLBACK ngay để stale, TRUE hoặc lỗi không giữ workspace sau khi trả outcome.
    async fn rollback_evaluation(self) -> Result<(), ApplicationError> {
        self.transaction.rollback().await.map_err(storage_error)
    }
}

impl PgUnitOfWork {
    /// Ghi execution và evidence terminal; caller ghi hoặc finalize receipt trong cùng transaction.
    pub(crate) async fn stage_no_match_execution(
        &mut self,
        intake: &RuleTriggerIntake,
        fence: &RuleEvaluationFence,
        trace: ConditionTrace,
        evidence: Evidence,
    ) -> Result<Uuid, ApplicationError> {
        if trace.root_truth == Truth::True {
            return Err(ApplicationError::InvalidInput);
        }
        let id = Uuid::new_v4();
        let now = trace.evaluation_at;
        // Terminal từ lúc insert nên trigger quota chỉ nhìn active states và không tăng bộ đếm.
        sqlx::query("INSERT INTO rule_executions(workspace_id,rule_execution_id,rule_id,rule_version_id,trigger_key,
            state,admitted_at,deadline_at,ended_at,owner_user_id_snapshot)
            VALUES($1,$2,$3,$4,$5,'NO_MATCH',$6,$6::timestamptz+interval '15 minutes',$6,$7)")
            .bind(intake.workspace_id).bind(id).bind(intake.rule_id).bind(intake.rule_version_id)
            .bind(&intake.stable_trigger_id).bind(now).bind(fence.owner)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        // Sao chép evidence bởi raw retention có thể xóa sample sau commit.
        sqlx::query("INSERT INTO rule_execution_snapshots(workspace_id,rule_execution_id,input_snapshot,condition_trace)
            VALUES($1,$2,$3,$4)")
            .bind(intake.workspace_id).bind(id).bind(Json(evidence)).bind(Json(ConditionTraceDocument::from(trace)))
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(id)
    }
}
