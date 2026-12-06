//! Đối soát terminal Command vào action chain dưới execution fence, không cấp broker send grant.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
    rule_evaluation::RuleEvaluationTransaction,
};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    PgIdentityStore, PgUnitOfWork,
    rule_wait::{ActionLocator, ActionResult},
    storage_error,
};

impl PgIdentityStore {
    /**
     * Đối soát một Command của runtime từ ledger sau restart, không tạo Command mới.
     * Param: workspace — tenant do worker đã scope chọn.
     * Output: true nếu một link terminal đã tiến; preclaim quá hạn được settle qua cùng CAS 018.
     */
    pub async fn advance_rule_command_results(
        &self,
        workspace: Uuid,
    ) -> Result<bool, ApplicationError> {
        // Round ưu tiên ledger đã terminal; sau đó mới lấy intent chưa claim và đã hết TTL.
        let candidate: Option<(Uuid, Uuid, String, bool)> = sqlx::query_as(
            "SELECT c.command_id,c.device_id,c.stream_key,c.outcome='PENDING'
             FROM public.commands c JOIN public.action_executions a
               ON (a.workspace_id,a.command_id,a.action_execution_id)=(c.workspace_id,c.command_id,c.action_execution_id)
             JOIN public.rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id)
               =(a.workspace_id,a.rule_execution_id,a.rule_version_id)
             WHERE c.workspace_id=$1 AND c.origin_type='AUTOMATION'
               AND a.state IN ('DISPATCHING','AWAITING_RESULT') AND a.action_position=e.next_action_position
               AND e.rule_generation_snapshot IS NOT NULL AND e.state IN ('RUNNING','WAITING')
               AND (c.outcome<>'PENDING' OR
                 (c.state='ADMITTED' AND c.dispatch_intent_at IS NULL AND c.deadline_at<=clock_timestamp()))
             ORDER BY (c.outcome='PENDING'),coalesce(c.terminal_at,c.deadline_at),c.command_id LIMIT 1",
        )
        .bind(workspace)
        .fetch_optional(&self.pool)
        .await
        .map_err(storage_error)?;
        let Some((command, device, stream, expired_pending)) = candidate else {
            return Ok(false);
        };
        if expired_pending {
            let mut tx = self.begin().await?;
            tx.stage_automation_command_expiry(workspace, device, &stream, command)
                .await?;
            tx.commit().await?;
        }
        self.settle_rule_command(workspace, command).await
    }

    /**
     * Chiếu đúng một Command automation terminal đã commit sang action còn chờ kết quả.
     * Input: workspace và command lấy từ work nội bộ đã xác thực, chỉ dùng làm locator.
     * Output: true nếu action tiến; retry, tenant sai, manual Command hoặc chưa terminal trả false.
     */
    pub async fn settle_rule_command(
        &self,
        workspace: Uuid,
        command: Uuid,
    ) -> Result<bool, ApplicationError> {
        let located = sqlx::query(
            "SELECT e.rule_execution_id,e.rule_id,e.owner_user_id_snapshot,a.action_position
             FROM public.commands c JOIN public.action_executions a
               ON (a.workspace_id,a.command_id,a.action_execution_id)=(c.workspace_id,c.command_id,c.action_execution_id)
             JOIN public.rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id)
                 =(a.workspace_id,a.rule_execution_id,a.rule_version_id)
             WHERE c.workspace_id=$1 AND c.command_id=$2 AND c.origin_type='AUTOMATION'
               AND c.outcome<>'PENDING' AND a.state IN ('DISPATCHING','AWAITING_RESULT')
               AND e.state IN ('RUNNING','WAITING') AND a.action_position=e.next_action_position",
        )
        .bind(workspace)
        .bind(command)
        .fetch_optional(&self.pool)
        .await
        .map_err(storage_error)?;
        let Some(located) = located else {
            return Ok(false);
        };
        let locator = ActionLocator {
            workspace,
            execution: located
                .try_get("rule_execution_id")
                .map_err(storage_error)?,
            rule: located.try_get("rule_id").map_err(storage_error)?,
            owner: located
                .try_get("owner_user_id_snapshot")
                .map_err(storage_error)?,
            position: located.try_get("action_position").map_err(storage_error)?,
        };
        let mut tx = self.begin().await?;
        let advanced = tx.apply_rule_command_result(locator, command).await?;
        tx.commit().await?;
        Ok(advanced)
    }
}

impl PgUnitOfWork {
    /**
     * Giữ User, Workspace/quota, Rule và Execution trước khi đọc lại terminal ledger bất biến.
     * Input: locator nội bộ nhận từ Command có backlink, không phải chứng cứ để phát lệnh tiếp.
     * Output: một transition và history occurrence trong transaction này, hoặc no-op.
     */
    async fn apply_rule_command_result(
        &mut self,
        locator: ActionLocator,
        command: Uuid,
    ) -> Result<bool, ApplicationError> {
        let account_active: bool = sqlx::query_scalar(
            "SELECT account_status='ACTIVE' AND NOT must_change_password
            FROM public.users WHERE user_id=$1 FOR SHARE",
        )
        .bind(locator.owner)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let authority = self
            .lock_workspace(locator.workspace, locator.owner)
            .await?;
        let _quota = self.lock_execution_capacity(locator.workspace).await?;
        let (enabled, active, generation): (bool, Option<Uuid>, i64) = sqlx::query_as(
            "SELECT r.lifecycle_status='ENABLED',r.active_rule_version_id,t.active_generation
             FROM public.rules r JOIN public.rule_runtime t USING(workspace_id,rule_id)
             WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3 FOR SHARE OF r,t",
        )
        .bind(locator.workspace)
        .bind(locator.rule)
        .bind(locator.owner)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        // Command result commit không lấy execution lock, chỉ đọc outcome đã terminal từ PostgreSQL.
        let row = sqlx::query("SELECT a.state,c.state AS command_state,c.outcome,e.rule_version_id,e.deadline_at,
                e.rule_generation_snapshot,e.owner_grant_generation_snapshot,
                EXISTS(SELECT FROM public.actuator_states s
                    WHERE (s.workspace_id,s.device_id,s.stream_key)=(c.workspace_id,c.device_id,c.stream_key)
                      AND s.manual_epoch>c.manual_epoch_snapshot) AS superseded
             FROM public.rule_executions e JOIN public.action_executions a USING(workspace_id,rule_execution_id,rule_version_id)
             JOIN public.action_jobs j USING(workspace_id,rule_execution_id,action_position)
             JOIN public.commands c ON (c.workspace_id,c.command_id,c.action_execution_id)
                 =(a.workspace_id,a.command_id,a.action_execution_id)
             WHERE e.workspace_id=$1 AND e.rule_execution_id=$2 AND e.rule_id=$3 AND e.owner_user_id_snapshot=$4
               AND e.state IN ('RUNNING','WAITING') AND e.rule_generation_snapshot IS NOT NULL
               AND e.next_action_position=$5 AND a.action_position=$5 AND j.state=a.state
               AND a.command_job_generation=j.lease_generation
               AND a.state IN ('DISPATCHING','AWAITING_RESULT') AND c.command_id=$6 AND c.origin_type='AUTOMATION'
               AND c.outcome<>'PENDING' FOR UPDATE OF e,a,j")
            .bind(locator.workspace).bind(locator.execution).bind(locator.rule).bind(locator.owner).bind(locator.position).bind(command)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(row) = row else { return Ok(false) };
        let now = self.evaluation_now().await?;
        let deadline: DateTime<Utc> = row.try_get("deadline_at").map_err(storage_error)?;
        let barrier = if !authority.workspace_active {
            Some("CANCELLED_WORKSPACE_UNAVAILABLE")
        } else if !account_active
            || !authority.membership_active
            || !authority.grant_active
            || row
                .try_get::<i64, _>("owner_grant_generation_snapshot")
                .map_err(storage_error)?
                != authority.grant_generation
        {
            Some("CANCELLED_PERMISSION_CHANGED")
        } else if !enabled
            || active != Some(row.try_get("rule_version_id").map_err(storage_error)?)
            || generation
                != row
                    .try_get::<i64, _>("rule_generation_snapshot")
                    .map_err(storage_error)?
        {
            Some("CANCELLED_RULE_VERSION_STALE")
        } else if now >= deadline {
            Some("CANCELLED_DEADLINE")
        } else {
            None
        };
        let result = match (
            row.try_get::<&str, _>("outcome").map_err(storage_error)?,
            row.try_get::<&str, _>("command_state")
                .map_err(storage_error)?,
        ) {
            ("SUCCEEDED", "SUCCEEDED") => ActionResult::Succeeded,
            ("UNKNOWN", "TIMED_OUT") => ActionResult::Unknown,
            ("FAILED", "EXPIRED_BEFORE_DISPATCH") => {
                ActionResult::KnownFailure("EXPIRED_BEFORE_DISPATCH")
            }
            ("FAILED", "FAILED") => ActionResult::KnownFailure("DEVICE_REJECTED"),
            ("FAILED", "CANCELLED")
                if row
                    .try_get::<bool, _>("superseded")
                    .map_err(storage_error)? =>
            {
                ActionResult::TargetCancelled("CANCELLED_MANUAL_OVERRIDE")
            }
            ("FAILED", "CANCELLED") => {
                ActionResult::TargetCancelled("CANCELLED_TARGET_UNAVAILABLE")
            }
            _ => return Err(ApplicationError::Unavailable),
        };
        self.finish_runtime_action(
            locator,
            now,
            authority.membership_authorization_version,
            row.try_get("state").map_err(storage_error)?,
            result,
            barrier,
        )
        .await?;
        self.stage_execution_wake(locator.workspace, locator.execution, now)
            .await?;
        Ok(true)
    }
}
