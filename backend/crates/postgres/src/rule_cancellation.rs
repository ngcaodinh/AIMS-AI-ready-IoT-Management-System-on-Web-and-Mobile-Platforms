//! Materialize Rule lifecycle invalidation đã commit, độc lập final-claim và result ledger.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
};
use uuid::Uuid;

use crate::{PgIdentityStore, PgUnitOfWork, storage_error};

impl PgIdentityStore {
    /**
     * Claim một invalidation nội bộ của tenant và áp bằng receipt đang sống.
     * Param: workspace — tenant của worker; claim không lấy event từ HTTP hoặc payload chưa xác minh.
     * Output: true khi cancellation và ACK cùng commit; một claim mất lease được retry tự nhiên.
     */
    pub(crate) async fn advance_rule_runtime_invalidation(
        &self,
        workspace: Uuid,
    ) -> Result<bool, ApplicationError> {
        let claim = self
            .claim_runtime_cancellation(
                workspace,
                "RULE_RUNTIME_INVALIDATED",
                "RULE_RUNTIME_CANCELLATION",
            )
            .await?;
        if let Some((event, lease)) = claim {
            self.apply_rule_runtime_invalidation(workspace, event, lease)
                .await
        } else {
            Ok(false)
        }
    }

    /// Claim receipt theo tenant và loại worker cố định, commit trước khi giữ khóa nghiệp vụ.
    pub(crate) async fn claim_runtime_cancellation(
        &self,
        workspace: Uuid,
        event_type: &str,
        consumer: &str,
    ) -> Result<Option<(Uuid, i64)>, ApplicationError> {
        sqlx::query_as(
            "WITH candidate AS MATERIALIZED (
            SELECT q.outbox_event_id FROM public.outbox_consumptions q
            JOIN public.outbox_events e USING(outbox_event_id)
            WHERE e.workspace_id=$1 AND e.event_type=$2
              AND q.consumer_code=$3 AND q.available_at<=clock_timestamp()
              AND (q.state IN ('PENDING','RETRY_WAIT') OR
                   (q.state='PROCESSING' AND q.lease_until<=clock_timestamp()))
            ORDER BY q.available_at,q.outbox_event_id LIMIT 1 FOR UPDATE OF q SKIP LOCKED
          ) UPDATE public.outbox_consumptions q SET state='PROCESSING',
            lease_generation=lease_generation+1,attempt_count=attempt_count+1,
            lease_until=clock_timestamp()+interval '30 seconds'
          FROM candidate WHERE q.outbox_event_id=candidate.outbox_event_id
            AND q.consumer_code=$3
          RETURNING q.outbox_event_id,q.lease_generation",
        )
        .bind(workspace)
        .bind(event_type)
        .bind(consumer)
        .fetch_optional(&self.pool)
        .await
        .map_err(storage_error)
    }

    /**
     * Áp một occurrence đã claim cho đúng workspace/Rule/generation và ACK cùng transaction.
     * Input: ID worker lấy từ outbox, scope workspace và lease generation; payload không cấp quyền.
     * Output: true khi tiêu thụ, false cho claim cũ, scope sai hoặc occurrence chưa hợp lệ.
     */
    pub async fn apply_rule_runtime_invalidation(
        &self,
        workspace: Uuid,
        event: Uuid,
        lease: i64,
    ) -> Result<bool, ApplicationError> {
        if lease <= 0 {
            return Err(ApplicationError::InvalidInput);
        }
        let mut tx = self.begin().await?;
        let finished = tx
            .cancel_rule_runtime_generation(workspace, event, lease)
            .await?;
        if finished {
            tx.commit().await?;
        } else {
            tx.transaction.rollback().await.map_err(storage_error)?;
        }
        Ok(finished)
    }
}

impl PgUnitOfWork {
    /// Dùng generation lỗi thời từ exact occurrence, rồi khóa Workspace/quota → Rule → Execution.
    async fn cancel_rule_runtime_generation(
        &mut self,
        workspace: Uuid,
        event: Uuid,
        lease: i64,
    ) -> Result<bool, ApplicationError> {
        // Lọc membership-independent cleanup theo exact source row. Không tin payload làm grant.
        let scope: Option<(Uuid,i64,String)> = sqlx::query_as("SELECT r.rule_id,g.obsolete,e.payload->>'reason'
            FROM public.outbox_events e JOIN public.rules r ON r.workspace_id=e.workspace_id
              AND r.rule_id::text=e.payload->>'ruleId'
            CROSS JOIN LATERAL (SELECT CASE WHEN jsonb_typeof(e.payload->'ruleGeneration')='number'
                    AND e.payload->>'ruleGeneration' ~ '^[1-9][0-9]{0,18}$'
                  THEN CASE WHEN (e.payload->>'ruleGeneration')::numeric<=9223372036854775807
                    THEN (e.payload->>'ruleGeneration')::bigint END END AS obsolete) g
            WHERE e.workspace_id=$1 AND e.outbox_event_id=$2 AND e.event_type='RULE_RUNTIME_INVALIDATED'
              AND e.payload_schema_version=1 AND g.obsolete IS NOT NULL
              AND e.event_key='rule-runtime-invalidated:'||r.rule_id||':'||g.obsolete
              AND e.payload->>'reason' IN ('VERSION_REPLACED','RULE_DISABLED','RULE_RATE_LIMITED')
              AND e.payload=jsonb_build_object('workspaceId',e.workspace_id,'ruleId',r.rule_id,
                'ruleGeneration',g.obsolete,'reason',e.payload->>'reason')")
            .bind(workspace).bind(event).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some((rule, generation, reason)) = scope else {
            return Ok(false);
        };
        sqlx::query("SELECT workspace_id FROM public.workspaces WHERE workspace_id=$1 FOR UPDATE")
            .bind(workspace)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        let _quota = self.lock_execution_capacity(workspace).await?;
        let current: i64 = sqlx::query_scalar(
            "SELECT t.active_generation FROM public.rules r
            JOIN public.rule_runtime t USING(workspace_id,rule_id)
            WHERE r.workspace_id=$1 AND r.rule_id=$2 FOR UPDATE OF r,t",
        )
        .bind(workspace)
        .bind(rule)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if current <= generation {
            return Ok(false);
        }
        let executions: Vec<Uuid> = sqlx::query_scalar(
            "SELECT rule_execution_id FROM public.rule_executions
            WHERE workspace_id=$1 AND rule_id=$2 AND rule_generation_snapshot=$3
              AND state IN ('RUNNING','WAITING') ORDER BY rule_execution_id FOR UPDATE",
        )
        .bind(workspace)
        .bind(rule)
        .bind(generation)
        .fetch_all(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        // Giữ Device theo UUID trước Command để preclaim cancellation không đua với bước phát lệnh.
        sqlx::query("SELECT d.device_id FROM public.devices d WHERE d.workspace_id=$1 AND EXISTS (
                SELECT FROM public.action_executions a JOIN public.commands c USING(workspace_id,command_id)
                WHERE a.workspace_id=d.workspace_id AND c.device_id=d.device_id AND a.rule_execution_id=ANY($2))
            ORDER BY d.device_id FOR UPDATE")
            .bind(workspace).bind(&executions).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        let live: Option<Uuid> = sqlx::query_scalar("SELECT outbox_event_id FROM public.outbox_consumptions
            WHERE outbox_event_id=$1 AND consumer_code='RULE_RUNTIME_CANCELLATION' AND state='PROCESSING'
              AND lease_generation=$2 AND lease_until>clock_timestamp() FOR UPDATE")
            .bind(event).bind(lease).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        if live.is_none() {
            return Ok(false);
        }
        let now: DateTime<Utc> = sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        for execution in executions {
            self.cancel_invalidated_actions(workspace, execution, &reason, now)
                .await?;
        }
        sqlx::query_scalar("SELECT public.complete_outbox($1,'RULE_RUNTIME_CANCELLATION',$2)")
            .bind(event)
            .bind(lease)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Chỉ hủy Command chưa có final intent; Command đã claim vẫn tiến qua result ledger riêng.
    async fn cancel_invalidated_actions(
        &mut self,
        workspace: Uuid,
        execution: Uuid,
        reason: &str,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        sqlx::query("UPDATE public.commands c SET state='CANCELLED',outcome='FAILED',terminal_at=$3,revision=revision+1
            FROM public.action_executions a WHERE (c.workspace_id,c.command_id,c.action_execution_id)
                =(a.workspace_id,a.command_id,a.action_execution_id)
              AND a.workspace_id=$1 AND a.rule_execution_id=$2 AND c.state='ADMITTED' AND c.dispatch_intent_at IS NULL
              AND c.revision<9007199254740991")
            .bind(workspace).bind(execution).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        let changed = sqlx::query("WITH cancelled AS (
                UPDATE public.action_executions a SET state='CANCELLED',ended_at=$4,reason_code=$3,
                  result_code='CANCELLED_GUARD',result_scope='EXECUTION'
                WHERE a.workspace_id=$1 AND a.rule_execution_id=$2 AND a.state IN ('BLOCKED','READY','WAITING')
                RETURNING workspace_id,rule_execution_id,action_position
            ), jobs AS (
                UPDATE public.action_jobs j SET state='CANCELLED',lease_generation=lease_generation+1,lease_until=NULL
                FROM cancelled a WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
                  =(a.workspace_id,a.rule_execution_id,a.action_position)
            ), remaining AS (
                SELECT EXISTS (SELECT FROM public.action_executions a WHERE a.workspace_id=$1 AND a.rule_execution_id=$2
                   AND a.state IN ('DISPATCHING','AWAITING_RESULT')) AS observing
            ) UPDATE public.rule_executions e SET state=CASE WHEN remaining.observing THEN e.state ELSE 'CANCELLED' END,
                ended_at=CASE WHEN remaining.observing THEN NULL ELSE $4 END,
                terminal_action_position=CASE WHEN remaining.observing THEN NULL ELSE e.next_action_position END,
                failure_reason=CASE WHEN remaining.observing THEN NULL ELSE $3 END,
                history_revision=history_revision+1,history_updated_at=GREATEST(history_updated_at,$4)
            FROM remaining WHERE e.workspace_id=$1 AND e.rule_execution_id=$2
                AND (NOT remaining.observing OR EXISTS(SELECT FROM cancelled))")
            .bind(workspace).bind(execution).bind(reason).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected();
        if changed == 1 {
            self.stage_execution_wake(workspace, execution, now).await?;
        }
        Ok(())
    }
}
