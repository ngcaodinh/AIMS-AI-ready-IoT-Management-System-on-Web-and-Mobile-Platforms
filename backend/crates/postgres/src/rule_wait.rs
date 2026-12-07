//! FEAT-TN-031/034: worker WAIT dựa trên row/epoch bền vững, không giữ khóa qua timer.

use crate::{
    PgIdentityStore, PgUnitOfWork,
    event_producer::{EventProductionError, RuleEventIntent},
    storage_error,
};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use iot_domain::rule_wait::{WaitDecision, check_wait, wait_due_at};
use sqlx::Row;
use uuid::Uuid;

#[derive(Clone, Copy)]
pub(crate) struct ActionLocator {
    pub(crate) workspace: Uuid,
    pub(crate) execution: Uuid,
    pub(crate) rule: Uuid,
    pub(crate) owner: Uuid,
    pub(crate) position: i32,
}

/// Kết quả đã xác định cho timeline, giữ scope riêng với Command và state của job.
pub(crate) enum ActionResult {
    Succeeded,
    KnownFailure(&'static str),
    TargetCancelled(&'static str),
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WaitProgress {
    Idle,
    Entered,
    Advanced,
    Cancelled,
    Notified,
    Failed,
}

impl PgIdentityStore {
    /**
     * Xử lý nhiều nhất một bước WAIT cho workspace của scheduler đã authorize resource ownership.
     * Input: workspace dùng chọn candidate; chỉ row trong workspace và runtime có provenance được claim.
     * Output: tiến độ đã commit hoặc lỗi; tiến trình chết trước commit không làm mất bước WAIT.
     */
    pub async fn advance_rule_wait(
        &self,
        workspace: Uuid,
    ) -> Result<WaitProgress, ApplicationError> {
        self.advance_local_action(workspace, false).await
    }

    /// Xử lý một WAIT hoặc NOTIFY cần DB; worker này không nhận SET_VALUE hoặc làm network I/O.
    pub async fn advance_rule_local_action(
        &self,
        workspace: Uuid,
    ) -> Result<WaitProgress, ApplicationError> {
        self.advance_local_action(workspace, true).await
    }

    /// Chọn candidate đúng tenant rồi giữ lại thứ tự khóa ở transaction xử lý step.
    async fn advance_local_action(
        &self,
        workspace: Uuid,
        include_notify: bool,
    ) -> Result<WaitProgress, ApplicationError> {
        // Đọc locator không phải claim; lock order bắt đầu từ User thay vì giữ job lock qua IAM.
        let row = sqlx::query("SELECT e.rule_execution_id,e.rule_id,e.owner_user_id_snapshot,j.action_position
            FROM public.action_jobs j JOIN public.rule_executions e USING(workspace_id,rule_execution_id)
            JOIN public.rule_version_actions d ON (d.workspace_id,d.rule_version_id,d.action_position)
                =(e.workspace_id,e.rule_version_id,j.action_position)
            WHERE j.workspace_id=$1 AND (d.action_type='WAIT' OR ($2 AND d.action_type='NOTIFY' AND j.state='READY'))
              AND e.rule_generation_snapshot IS NOT NULL
              AND e.state IN ('RUNNING','WAITING') AND j.state IN ('READY','WAITING')
              AND j.action_position=e.next_action_position AND least(j.due_at,e.deadline_at)<=clock_timestamp()
              AND (j.lease_until IS NULL OR j.lease_until<=clock_timestamp())
            ORDER BY least(j.due_at,e.deadline_at),e.admitted_at,e.rule_execution_id LIMIT 1")
            .bind(workspace).bind(include_notify).fetch_optional(&self.pool).await.map_err(storage_error)?;
        let Some(row) = row else {
            return Ok(WaitProgress::Idle);
        };
        let locator = ActionLocator {
            workspace,
            execution: row.try_get("rule_execution_id").map_err(storage_error)?,
            rule: row.try_get("rule_id").map_err(storage_error)?,
            owner: row
                .try_get("owner_user_id_snapshot")
                .map_err(storage_error)?,
            position: row.try_get("action_position").map_err(storage_error)?,
        };
        let mut tx = self.begin().await?;
        let progress = tx.step_local_action(locator, include_notify).await?;
        tx.commit().await?;
        Ok(progress)
    }
}

impl PgUnitOfWork {
    /**
     * Recheck candidate dưới current account/workspace/rule/lease fences và áp một transition WAIT.
     * Input: locator tìm thấy ngoài transaction, không có quyền hoặc current job trạng thái mặc định.
     * Output: no-op cho stale lease, WAIT entry/due hoặc cancellation cùng lịch sử.
     */
    async fn step_local_action(
        &mut self,
        locator: ActionLocator,
        include_notify: bool,
    ) -> Result<WaitProgress, ApplicationError> {
        let account_active = sqlx::query_scalar(
            "SELECT account_status='ACTIVE' AND NOT must_change_password
            FROM public.users WHERE user_id=$1 FOR SHARE",
        )
        .bind(locator.owner)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?
        .unwrap_or(false);
        let authority = self
            .lock_workspace(locator.workspace, locator.owner)
            .await?;
        let _quota = self.lock_execution_capacity(locator.workspace).await?;
        // Khóa resource theo đúng tenant/owner; disable/publish không đổi runtime sau fence này.
        let rule = sqlx::query("SELECT r.lifecycle_status,r.active_rule_version_id,t.current_rule_version_id,t.active_generation
            FROM public.rules r JOIN public.rule_runtime t USING(workspace_id,rule_id)
            WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3 FOR UPDATE OF r,t")
            .bind(locator.workspace).bind(locator.rule).bind(locator.owner)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(rule) = rule else {
            return Err(ApplicationError::Unavailable);
        };
        let job = sqlx::query("SELECT e.rule_version_id,e.rule_generation_snapshot,e.owner_grant_generation_snapshot,
                  e.deadline_at,j.state,j.due_at,j.lease_until,j.lease_generation,d.wait_seconds,d.action_type,
                  d.notification_config->>'message' AS message,a.action_execution_id,e.trigger_key,
                  e.owner_user_id_snapshot
            FROM public.rule_executions e JOIN public.action_jobs j USING(workspace_id,rule_execution_id)
            JOIN public.action_executions a USING(workspace_id,rule_execution_id,action_position)
            JOIN public.rule_version_actions d ON (d.workspace_id,d.rule_version_id,d.action_position)
              =(e.workspace_id,e.rule_version_id,j.action_position) AND a.rule_version_id=e.rule_version_id
            WHERE e.workspace_id=$1 AND e.rule_execution_id=$2 AND e.rule_id=$3 AND e.owner_user_id_snapshot=$4
              AND j.action_position=$5 AND j.action_position=e.next_action_position
              AND (d.action_type='WAIT' OR ($6 AND d.action_type='NOTIFY' AND j.state='READY'))
              AND a.state=j.state AND a.stable_action_id IS NOT NULL
              AND e.state IN ('RUNNING','WAITING') AND j.state IN ('READY','WAITING') FOR UPDATE OF e,j,a")
            .bind(locator.workspace).bind(locator.execution).bind(locator.rule).bind(locator.owner).bind(locator.position).bind(include_notify)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(job) = job else {
            return Ok(WaitProgress::Idle);
        };
        let now: DateTime<Utc> = sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        let deadline: DateTime<Utc> = job.try_get("deadline_at").map_err(storage_error)?;
        let due: DateTime<Utc> = job.try_get("due_at").map_err(storage_error)?;
        let lease: Option<DateTime<Utc>> = job.try_get("lease_until").map_err(storage_error)?;
        let epoch: i64 = job.try_get("lease_generation").map_err(storage_error)?;
        let state: &str = job.try_get("state").map_err(storage_error)?;
        if lease.is_some_and(|until| until > now) || due.min(deadline) > now {
            return Ok(WaitProgress::Idle);
        }

        let version: Uuid = job.try_get("rule_version_id").map_err(storage_error)?;
        let generation: i64 = job
            .try_get("rule_generation_snapshot")
            .map_err(storage_error)?;
        let grant: i64 = job
            .try_get("owner_grant_generation_snapshot")
            .map_err(storage_error)?;
        let cancel_reason = if !authority.workspace_active {
            Some("CANCELLED_WORKSPACE_UNAVAILABLE")
        } else if !account_active
            || !authority.membership_active
            || !authority.grant_active
            || grant != authority.grant_generation
        {
            Some("CANCELLED_PERMISSION_CHANGED")
        } else if rule
            .try_get::<&str, _>("lifecycle_status")
            .map_err(storage_error)?
            != "ENABLED"
            || rule
                .try_get::<Option<Uuid>, _>("active_rule_version_id")
                .map_err(storage_error)?
                != Some(version)
            || rule
                .try_get::<Option<Uuid>, _>("current_rule_version_id")
                .map_err(storage_error)?
                != Some(version)
            || rule
                .try_get::<i64, _>("active_generation")
                .map_err(storage_error)?
                != generation
        {
            Some("CANCELLED_RULE_VERSION_STALE")
        } else if check_wait(due, deadline, now) == WaitDecision::CancelledDeadline {
            Some("CANCELLED_DEADLINE")
        } else {
            None
        };

        // Claim và settle trong cùng transaction, không cấp lease ra ngoài để chạy network.
        let changed = sqlx::query("UPDATE public.action_jobs SET lease_generation=lease_generation+1,
            lease_until=NULL,attempt_count=attempt_count+1 WHERE workspace_id=$1 AND rule_execution_id=$2
              AND action_position=$3 AND state=$4 AND lease_generation=$5")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(state).bind(epoch)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Ok(WaitProgress::Idle);
        }

        let progress = if let Some(reason) = cancel_reason {
            self.cancel_pending_execution(locator, reason, now).await?;
            WaitProgress::Cancelled
        } else if job
            .try_get::<&str, _>("action_type")
            .map_err(storage_error)?
            == "NOTIFY"
        {
            self.finish_notification(
                locator,
                &job,
                now,
                authority.membership_authorization_version,
            )
            .await?
        } else if state == "READY" {
            let seconds = u16::try_from(
                job.try_get::<i32, _>("wait_seconds")
                    .map_err(storage_error)?,
            )
            .map_err(|_| ApplicationError::Unavailable)?;
            let due = wait_due_at(now, seconds).map_err(|_| ApplicationError::Unavailable)?;
            self.enter_wait(
                locator,
                now,
                due,
                authority.membership_authorization_version,
            )
            .await?;
            WaitProgress::Entered
        } else {
            self.finish_runtime_action(
                locator,
                now,
                authority.membership_authorization_version,
                "WAITING",
                ActionResult::Succeeded,
                None,
            )
            .await?;
            WaitProgress::Advanced
        };
        self.stage_execution_wake(locator.workspace, locator.execution, now)
            .await?;
        Ok(progress)
    }

    /// Commit Event/inbox hoặc known render failure cùng kết quả action, giữ khác biệt với lỗi storage.
    async fn finish_notification(
        &mut self,
        locator: ActionLocator,
        job: &sqlx::postgres::PgRow,
        now: DateTime<Utc>,
        authz: i64,
    ) -> Result<WaitProgress, ApplicationError> {
        let message: &str = job.try_get("message").map_err(storage_error)?;
        let version = job.try_get("rule_version_id").map_err(storage_error)?;
        // Chỉ đọc tên pin của version khi template dùng nó, tránh quyền SELECT cả hàng immutable.
        let name: Option<String> = if message.contains("{{rule.name}}") {
            sqlx::query_scalar(
                "SELECT name_snapshot FROM public.rule_versions
                WHERE workspace_id=$1 AND rule_id=$2 AND rule_version_id=$3",
            )
            .bind(locator.workspace)
            .bind(locator.rule)
            .bind(version)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?
        } else {
            None
        };
        let result = if name.is_none() && message.contains("{{rule.name}}") {
            // Version cũ có thể thiếu tên thật; không đọc tên Rule hiện hành để điền vào lịch sử.
            Err(EventProductionError::MessageInvalid)
        } else {
            self.stage_rule_event(
                locator.workspace,
                locator.rule,
                RuleEventIntent::Notify {
                    rule_version: version,
                    trigger_episode: job.try_get("trigger_key").map_err(storage_error)?,
                    execution: locator.execution,
                    action: job.try_get("action_execution_id").map_err(storage_error)?,
                    rule_name: name.as_deref().unwrap_or_default(),
                    template: message,
                },
                now,
            )
            .await
        };
        let failure = match result {
            Ok(receipt) if receipt.notification_id.is_some() => None,
            Ok(_) => return Err(ApplicationError::Conflict),
            Err(EventProductionError::MessageInvalid) => Some("MESSAGE_INVALID"),
            Err(EventProductionError::EpisodeConflict) => return Err(ApplicationError::Conflict),
            Err(EventProductionError::Dependency(error)) => return Err(error),
        };
        let result = failure.map_or(ActionResult::Succeeded, ActionResult::KnownFailure);
        self.finish_runtime_action(locator, now, authz, "READY", result, None)
            .await?;
        Ok(if failure.is_some() {
            WaitProgress::Failed
        } else {
            WaitProgress::Notified
        })
    }

    /// Chốt startedAt/wait_due_at một lần sau predecessor, giữ nguyên deadline đã pin lúc admission.
    async fn enter_wait(
        &mut self,
        locator: ActionLocator,
        now: DateTime<Utc>,
        due: DateTime<Utc>,
        authz: i64,
    ) -> Result<(), ApplicationError> {
        sqlx::query("WITH stepped AS (
            UPDATE public.action_executions SET state='WAITING',started_at=$4,wait_due_at=$5
            WHERE workspace_id=$1 AND rule_execution_id=$2 AND action_position=$3 AND state='READY'
            RETURNING workspace_id,rule_execution_id,action_position
          ), job AS (
            UPDATE public.action_jobs j SET state='WAITING',due_at=$5 FROM stepped a
            WHERE (j.workspace_id,j.rule_execution_id,j.action_position)=(a.workspace_id,a.rule_execution_id,a.action_position)
            RETURNING j.workspace_id,j.rule_execution_id
          ) UPDATE public.rule_executions e SET state='WAITING',owner_authorization_version=$6,
              history_revision=history_revision+1,history_updated_at=GREATEST(history_updated_at,$4)
            FROM job WHERE (e.workspace_id,e.rule_execution_id)=(job.workspace_id,job.rule_execution_id)")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(now).bind(due).bind(authz)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }

    /// Ghi cancellation global của WAIT và mọi BLOCKED successor, giữ lịch sử các bước đã quyết định.
    pub(crate) async fn cancel_pending_execution(
        &mut self,
        locator: ActionLocator,
        reason: &str,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        sqlx::query("WITH stopped AS (
            UPDATE public.action_executions SET state='CANCELLED',ended_at=$5,reason_code=$4,
              result_code=CASE WHEN $4='CANCELLED_DEADLINE' THEN 'CANCELLED_DEADLINE' ELSE 'CANCELLED_GUARD' END,
              result_scope='EXECUTION'
            WHERE workspace_id=$1 AND rule_execution_id=$2 AND state IN ('BLOCKED','READY','WAITING')
            RETURNING workspace_id,rule_execution_id,action_position
          ), jobs AS (
            UPDATE public.action_jobs j SET state='CANCELLED',lease_until=NULL,
              lease_generation=lease_generation+1 FROM stopped a
            WHERE (j.workspace_id,j.rule_execution_id,j.action_position)=(a.workspace_id,a.rule_execution_id,a.action_position)
          ) UPDATE public.rule_executions SET state='CANCELLED',ended_at=$5,failure_reason=$4,
            terminal_action_position=$3,history_revision=history_revision+1,history_updated_at=GREATEST(history_updated_at,$5)
          WHERE workspace_id=$1 AND rule_execution_id=$2 AND state IN ('RUNNING','WAITING')")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(reason).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }

    /// Lưu kết quả đã xác định, mở đúng một successor hoặc chốt timeline theo FEAT034.
    pub(crate) async fn finish_runtime_action(
        &mut self,
        locator: ActionLocator,
        now: DateTime<Utc>,
        authz: i64,
        previous_state: &str,
        result: ActionResult,
        barrier: Option<&str>,
    ) -> Result<(), ApplicationError> {
        use iot_domain::rule_execution::{ActionDecision, FailurePolicy};
        let on_failure: String = sqlx::query_scalar(
            "SELECT v.on_failure FROM public.rule_executions e
            JOIN public.rule_versions v USING(workspace_id,rule_id,rule_version_id)
            WHERE e.workspace_id=$1 AND e.rule_execution_id=$2",
        )
        .bind(locator.workspace)
        .bind(locator.execution)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let policy = match on_failure.as_str() {
            "STOP" => FailurePolicy::Stop,
            "CONTINUE" => FailurePolicy::Continue,
            _ => return Err(ApplicationError::Unavailable),
        };
        let (classification, state, code, scope, reason) = match result {
            ActionResult::Succeeded => (
                ActionDecision::Succeeded,
                "SUCCEEDED",
                "SUCCEEDED",
                "NONE",
                None,
            ),
            ActionResult::KnownFailure(reason) => (
                ActionDecision::KnownFailure,
                "FAILED",
                "FAILED_KNOWN",
                "ACTION",
                Some(reason),
            ),
            ActionResult::TargetCancelled(reason) => (
                ActionDecision::TargetCancelled,
                "CANCELLED",
                "CANCELLED_GUARD",
                "TARGET",
                Some(reason),
            ),
            ActionResult::Unknown => (
                ActionDecision::Unknown,
                "NEEDS_ATTENTION",
                "UNKNOWN",
                "EXECUTION",
                Some("COMMAND_OUTCOME_UNKNOWN"),
            ),
        };
        let completed = sqlx::query("WITH completed AS (
            UPDATE public.action_executions SET state=$7,
                started_at=coalesce(started_at,$4),ended_at=$4,reason_code=$6,
                result_code=$8,result_scope=$9
            WHERE workspace_id=$1 AND rule_execution_id=$2 AND action_position=$3 AND state=$5
            RETURNING workspace_id,rule_execution_id,action_position,state
          ) UPDATE public.action_jobs j SET state=a.state,lease_until=NULL FROM completed a
            WHERE (j.workspace_id,j.rule_execution_id,j.action_position)=(a.workspace_id,a.rule_execution_id,a.action_position)")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(now).bind(previous_state).bind(reason)
            .bind(state).bind(code).bind(scope)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if completed.rows_affected() != 1 {
            return Err(ApplicationError::Conflict);
        }
        if classification == ActionDecision::Unknown {
            // UNKNOWN giữ các successor chưa phát hành và chốt execution; evidence đến trễ chỉ bổ sung history.
            return self
                .settle_execution_timeline(
                    locator.workspace,
                    locator.execution,
                    locator.position,
                    now,
                    authz,
                )
                .await;
        }
        if let Some(reason) = barrier {
            if self
                .cancel_blocked_successors(locator, now, reason, "EXECUTION")
                .await?
                > 0
            {
                return self
                    .settle_execution_timeline(
                        locator.workspace,
                        locator.execution,
                        locator.position,
                        now,
                        authz,
                    )
                    .await;
            }
        } else if !classification.allows_successor(policy) {
            self.cancel_blocked_successors(
                locator,
                now,
                "CANCELLED_POLICY_STOP",
                "POLICY_PROPAGATION",
            )
            .await?;
            return self
                .settle_execution_timeline(
                    locator.workspace,
                    locator.execution,
                    locator.position,
                    now,
                    authz,
                )
                .await;
        }
        // Materialization 033 có thể đã hủy BLOCKED action. CONTINUE tìm bước độc lập tiếp theo;
        // STOP giữ nguyên action bị override làm nguyên nhân và hủy các bước sau nó.
        let next: Option<(i32, bool)> = if barrier.is_none() {
            sqlx::query_as(
                "SELECT action_position,state='CANCELLED'
                FROM public.action_executions WHERE workspace_id=$1 AND rule_execution_id=$2
                  AND action_position>$3 AND (state='BLOCKED'
                    OR ($4 AND state='CANCELLED' AND result_scope='TARGET'))
                ORDER BY action_position LIMIT 1",
            )
            .bind(locator.workspace)
            .bind(locator.execution)
            .bind(locator.position)
            .bind(policy == FailurePolicy::Stop)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?
        } else {
            None
        };
        if let Some((position, false)) = next {
            sqlx::query("WITH ready AS (
            UPDATE public.action_executions SET state='READY' WHERE workspace_id=$1 AND rule_execution_id=$2
              AND action_position=$3 AND state='BLOCKED' RETURNING workspace_id,rule_execution_id,action_position
          ) INSERT INTO public.action_jobs(workspace_id,rule_execution_id,action_position,state,due_at)
            SELECT workspace_id,rule_execution_id,action_position,'READY',$4 FROM ready")
                .bind(locator.workspace).bind(locator.execution).bind(position).bind(now)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
            sqlx::query("UPDATE public.rule_executions SET state='RUNNING',next_action_position=$6,
                owner_authorization_version=$5,history_revision=history_revision+1,history_updated_at=GREATEST(history_updated_at,$4)
                WHERE workspace_id=$1 AND rule_execution_id=$2 AND next_action_position=$3")
                .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(now).bind(authz).bind(position)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        } else {
            if let Some((position, true)) = next {
                self.cancel_blocked_successors(
                    ActionLocator {
                        position,
                        ..locator
                    },
                    now,
                    "CANCELLED_POLICY_STOP",
                    "POLICY_PROPAGATION",
                )
                .await?;
            }
            self.settle_execution_timeline(
                locator.workspace,
                locator.execution,
                locator.position,
                now,
                authz,
            )
            .await?;
        }
        Ok(())
    }

    /// Chỉ hủy successor BLOCKED; không ghi đè kết quả của bước đã phát hành.
    async fn cancel_blocked_successors(
        &mut self,
        locator: ActionLocator,
        now: DateTime<Utc>,
        reason: &str,
        scope: &str,
    ) -> Result<u64, ApplicationError> {
        Ok(sqlx::query("UPDATE public.action_executions SET state='CANCELLED',ended_at=$4,
            reason_code=$5,result_code='CANCELLED_GUARD',result_scope=$6
            WHERE workspace_id=$1 AND rule_execution_id=$2 AND action_position>$3 AND state='BLOCKED'")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(now).bind(reason).bind(scope)
            .execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected())
    }

    /**
     * Chốt parent từ timeline đã commit đủ kết quả, theo cùng policy FEAT034 của các worker action.
     * Input: workspace/execution đang khóa, vị trí cuối đã quyết định, clock DB và authz đã kiểm.
     * Output: chỉ terminal CAS hợp lệ giải phóng quota qua trigger 0007.
     */
    pub(crate) async fn settle_execution_timeline(
        &mut self,
        workspace: Uuid,
        execution: Uuid,
        last: i32,
        now: DateTime<Utc>,
        authz: i64,
    ) -> Result<(), ApplicationError> {
        use iot_domain::rule_execution::{
            ActionDecision, FailurePolicy, TerminalExecution, terminal_execution,
        };
        let rows = sqlx::query("SELECT a.action_position,a.result_code,a.result_scope,a.reason_code,v.on_failure
            FROM public.action_executions a JOIN public.rule_versions v USING(workspace_id,rule_version_id)
            WHERE a.workspace_id=$1 AND a.rule_execution_id=$2 AND a.result_code IS NOT NULL ORDER BY a.action_position")
            .bind(workspace).bind(execution).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        let policy = match rows
            .first()
            .ok_or(ApplicationError::Unavailable)?
            .try_get::<&str, _>("on_failure")
            .map_err(storage_error)?
        {
            "STOP" => FailurePolicy::Stop,
            "CONTINUE" => FailurePolicy::Continue,
            _ => return Err(ApplicationError::Unavailable),
        };
        let mut results = Vec::with_capacity(rows.len());
        let mut reasons = Vec::with_capacity(rows.len());
        for row in &rows {
            let group: &str = row.try_get("result_code").map_err(storage_error)?;
            let scope: &str = row.try_get("result_scope").map_err(storage_error)?;
            results.push(match (group, scope) {
                ("SUCCEEDED", "NONE") => ActionDecision::Succeeded,
                ("FAILED_KNOWN", "TARGET" | "ACTION") => ActionDecision::KnownFailure,
                ("CANCELLED_GUARD", "TARGET") => ActionDecision::TargetCancelled,
                ("CANCELLED_GUARD" | "CANCELLED_DEADLINE", "EXECUTION") => {
                    ActionDecision::ExecutionCancelled
                }
                ("CANCELLED_GUARD", "POLICY_PROPAGATION") => ActionDecision::PolicyPropagation,
                ("UNKNOWN", "EXECUTION") => ActionDecision::Unknown,
                _ => return Err(ApplicationError::Unavailable),
            });
            reasons.push((
                row.try_get::<i32, _>("action_position")
                    .map_err(storage_error)?,
                row.try_get::<Option<&str>, _>("reason_code")
                    .map_err(storage_error)?,
            ));
        }
        let (status, position) =
            match terminal_execution(policy, &results).ok_or(ApplicationError::Unavailable)? {
                TerminalExecution::Succeeded => ("SUCCEEDED", None),
                TerminalExecution::Partial(index) => ("PARTIAL", Some(index)),
                TerminalExecution::Failed(index) => ("FAILED", Some(index)),
                TerminalExecution::Cancelled(index) => ("CANCELLED", Some(index)),
                TerminalExecution::NeedsAttention(index) => ("NEEDS_ATTENTION", Some(index)),
            };
        let (index, reason) = position
            .map(|position| (Some(reasons[position].0), reasons[position].1))
            .unwrap_or((None, None));
        let terminal = sqlx::query("UPDATE public.rule_executions SET state=$4,ended_at=$5,terminal_action_position=$6,
              failure_reason=$7,owner_authorization_version=$8,history_revision=history_revision+1,
              history_updated_at=GREATEST(history_updated_at,$5) WHERE workspace_id=$1 AND rule_execution_id=$2
              AND next_action_position=$3 AND state IN ('RUNNING','WAITING')")
            .bind(workspace).bind(execution).bind(last).bind(status).bind(now).bind(index).bind(reason).bind(authz)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if terminal.rows_affected() != 1 {
            return Err(ApplicationError::Conflict);
        }
        Ok(())
    }

    /// Ghi một occurrence minimal cho revision history; audience luôn được recheck bằng rule owner.
    pub(crate) async fn stage_execution_wake(
        &mut self,
        workspace: Uuid,
        execution: Uuid,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        sqlx::query(r#"WITH wake AS (
            INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
            SELECT $3,workspace_id,'execution:'||rule_execution_id||':'||history_revision,'execution.updated',1,
               jsonb_build_object('eventId',$3::uuid,'type','execution.updated','workspaceId',workspace_id,
                 'resourceId',rule_execution_id,'revision',history_revision,'occurredAt',
                 to_char(history_updated_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                 'data',jsonb_build_object('ruleId',rule_id)),$4
            FROM public.rule_executions WHERE workspace_id=$1 AND rule_execution_id=$2 RETURNING outbox_event_id
          ) INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
              SELECT outbox_event_id,'REALTIME_EXECUTION',$4 FROM wake"#)
            .bind(workspace).bind(execution).bind(Uuid::new_v4()).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}
