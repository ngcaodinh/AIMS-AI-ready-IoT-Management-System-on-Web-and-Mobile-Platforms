//! Truy vấn history theo tenant và rule chính chủ; chi tiết dùng một MVCC snapshot.

use crate::{PgIdentityStore, PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
    rule_history::{ExecutionStatus, HistoryQuery, HistoryRow, RuleHistoryTransaction},
};
use iot_domain::workspace::WorkspaceAdmission;
use sqlx::{Row, types::JsonValue};
use uuid::Uuid;

// Chỉ chiếu cột wire allowlist từ decision thật; NO_MATCH/SKIPPED không có thời điểm chạy.
const ITEM: &str = r#"jsonb_build_object(
    'schemaVersion',1,'executionId',e.rule_execution_id,'ruleVersionId',e.rule_version_id,
    'triggerId',e.trigger_key,'createdAt',e.admitted_at,
    'startedAt',CASE WHEN e.state NOT IN ('NO_MATCH','SKIPPED') THEN e.admitted_at END,
    'completedAt',e.ended_at,'status',e.state,'terminalReason',e.failure_reason,
    'summary',jsonb_build_object('terminalActionIndex',e.terminal_action_position),
    'revision',e.history_revision,'updatedAt',e.history_updated_at)"#;

// Khoá ngoại giữ đúng workspace/version; thiếu snapshot của writer lịch sử thì không dựng lại từ draft.
const SCOPED: &str = "FROM public.rule_executions e
    JOIN public.rules r USING (workspace_id,rule_id)
    JOIN public.rule_execution_snapshots s USING (workspace_id,rule_execution_id)
    WHERE e.workspace_id=$1 AND r.owner_user_id=$2 AND e.admitted_at >= $3
      AND e.history_revision IS NOT NULL AND s.trigger_snapshot IS NOT NULL
      AND jsonb_typeof(s.definition_snapshot)='object'";

impl RuleHistoryTransaction for PgUnitOfWork {
    /// Giữ khóa đọc rule chính chủ theo workspace, gồm archived; ID và actor đều được bind.
    async fn lock_history_rule(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> Result<(), ApplicationError> {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT rule_id FROM public.rules
             WHERE workspace_id=$1 AND rule_id=$2 AND owner_user_id=$3 FOR SHARE",
        )
        .bind(scope.workspace_id)
        .bind(rule_id)
        .bind(scope.user_id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?
        .ok_or(ApplicationError::ResourceNotFound)?;
        Ok(())
    }

    type Projection = JsonValue;

    /// Lấy thời điểm thực của DB để thời gian chờ khóa không kéo dài phiên hoặc cửa sổ query.
    async fn history_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /**
     * Đọc tối đa một trang cộng hàng lookahead, theo cặp (createdAt, executionId) giảm dần.
     * Input: scope/rule đã kiểm, cutoff retention và query đã chuẩn hóa.
     * Output: các DTO tối thiểu, không đọc trace hay evidence cho danh sách.
     */
    async fn list_execution_history(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
        cutoff: DateTime<Utc>,
        query: HistoryQuery,
    ) -> Result<Vec<HistoryRow<Self::Projection>>, ApplicationError> {
        // Chỉ nối fragment nội bộ, filter/range/keyset luôn là tham số bind.
        let sql = format!(
            "SELECT e.rule_execution_id,e.admitted_at,{ITEM} AS body {SCOPED}
              AND e.rule_id=$4 AND e.admitted_at >= $5 AND e.admitted_at < $6
              AND ($7::text IS NULL OR e.state=$7)
              AND ($8::timestamptz IS NULL OR (e.admitted_at,e.rule_execution_id)<($8,$9))
             ORDER BY e.admitted_at DESC,e.rule_execution_id DESC LIMIT $10"
        );
        let rows = sqlx::query(&sql)
            .bind(scope.workspace_id)
            .bind(scope.user_id)
            .bind(cutoff)
            .bind(rule_id)
            .bind(query.from)
            .bind(query.to)
            .bind(query.status.map(ExecutionStatus::as_str))
            .bind(query.before.map(|key| key.0))
            .bind(query.before.map(|key| key.1))
            .bind(query.fetch_limit)
            .fetch_all(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        rows.iter()
            .map(|row| {
                Ok(HistoryRow {
                    execution_id: row.try_get("rule_execution_id").map_err(storage_error)?,
                    created_at: row.try_get("admitted_at").map_err(storage_error)?,
                    payload: row.try_get("body").map_err(storage_error)?,
                })
            })
            .collect()
    }

    /**
     * Đọc một snapshot parent/action/late evidence để không phối hai revision đã commit khác nhau.
     * Input: scope hiện hành, execution_id và cutoff đều bind.
     * Output: DTO không có payload broker, metadata thiết bị hiện tại hoặc quyền đọc Command.
     */
    async fn execution_history_detail(
        &mut self,
        scope: &WorkspaceAdmission,
        execution_id: Uuid,
        cutoff: DateTime<Utc>,
    ) -> Result<Self::Projection, ApplicationError> {
        // Timeline chỉ lấy evidence đã lọc và ghép đúng Command của action bằng FK scoped.
        let sql = format!(
            "SELECT {ITEM} || jsonb_build_object(
              'ruleVersion',s.definition_snapshot,'trigger',s.trigger_snapshot,
              'inputSnapshot',s.input_snapshot,'conditionTrace',s.condition_trace,
              'deadline',CASE WHEN e.state NOT IN ('NO_MATCH','SKIPPED') THEN e.deadline_at END,
              'actionTimeline',COALESCE((
                SELECT jsonb_agg(jsonb_build_object(
                  'index',a.action_position,'stableActionId',a.stable_action_id,
                  'type',v.action_type,'status',a.state,'startedAt',a.started_at,'completedAt',a.ended_at,
                  'dueAt',a.wait_due_at,'commandId',a.command_id,'resultCode',a.result_code,'reason',a.reason_code,
                  'lateEvidence',COALESCE((
                    SELECT jsonb_agg(jsonb_build_object('evidenceId',c.command_evidence_id,'receivedAt',c.received_at)
                         ORDER BY c.received_at,c.command_evidence_id)
                    FROM public.execution_history_late_evidence c
                    WHERE (c.workspace_id,c.rule_execution_id,c.action_position)
                        =(a.workspace_id,a.rule_execution_id,a.action_position)
                  ),'[]'::jsonb)
                ) ORDER BY a.action_position)
                FROM public.action_executions a
                JOIN public.rule_version_actions v USING (workspace_id,rule_version_id,action_position)
                WHERE (a.workspace_id,a.rule_execution_id)=(e.workspace_id,e.rule_execution_id)
              ),'[]'::jsonb))
            {SCOPED} AND e.rule_execution_id=$4
            AND NOT EXISTS (SELECT 1 FROM public.action_executions a
                WHERE (a.workspace_id,a.rule_execution_id)=(e.workspace_id,e.rule_execution_id)
                  AND a.stable_action_id IS NULL)"
        );
        sqlx::query_scalar(&sql)
            .bind(scope.workspace_id)
            .bind(scope.user_id)
            .bind(cutoff)
            .bind(execution_id)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?
            .ok_or(ApplicationError::ResourceNotFound)
    }
}

impl PgIdentityStore {
    /**
     * Khôi phục một projection late evidence bằng đối chiếu ledger, kể cả mất wake trong restart.
     * Param: workspace — tenant của worker, dùng trong mọi khóa và join.
     * Output: true nếu history có evidence mới đã commit, không phát hành successor.
     */
    pub async fn advance_rule_late_evidence(
        &self,
        workspace: Uuid,
    ) -> Result<bool, ApplicationError> {
        let execution: Option<Uuid> = sqlx::query_scalar(
            "SELECT a.rule_execution_id
             FROM public.command_evidence c JOIN public.action_executions a USING(workspace_id,command_id)
             JOIN public.rule_execution_snapshots s USING(workspace_id,rule_execution_id)
             WHERE c.workspace_id=$1 AND c.evidence_type='LATE_RESULT' AND s.trigger_snapshot IS NOT NULL
               AND NOT EXISTS (SELECT FROM public.execution_history_late_evidence evidence
                 WHERE (evidence.workspace_id,evidence.rule_execution_id,evidence.action_position,evidence.command_evidence_id)
                   =(a.workspace_id,a.rule_execution_id,a.action_position,c.command_evidence_id))
             ORDER BY c.received_at,c.command_evidence_id LIMIT 1",
        )
        .bind(workspace)
        .fetch_optional(&self.pool)
        .await
        .map_err(storage_error)?;
        if let Some(execution) = execution {
            Ok(self
                .project_late_rule_evidence(workspace, execution)
                .await?
                > 0)
        } else {
            Ok(false)
        }
    }

    /**
     * Chiếu late command evidence đã commit vào history dưới execution lock, không khóa Device/Command.
     * Input: workspace của worker và execution đã tìm từ committed command evidence.
     * Output: số evidence mới; repeat hoặc snapshot đã purge không tạo revision/event mới.
     */
    pub async fn project_late_rule_evidence(
        &self,
        workspace: Uuid,
        execution: Uuid,
    ) -> Result<u64, ApplicationError> {
        let mut tx = self.begin().await?;
        // Giữ cùng execution fence với worker; Command terminal writer không lấy khóa theo chiều ngược.
        let history: Option<Uuid> = sqlx::query_scalar(
            "SELECT e.rule_execution_id FROM public.rule_executions e
            JOIN public.rule_execution_snapshots s USING(workspace_id,rule_execution_id)
            WHERE e.workspace_id=$1 AND e.rule_execution_id=$2 AND e.history_revision IS NOT NULL
              AND s.trigger_snapshot IS NOT NULL FOR UPDATE OF e",
        )
        .bind(workspace)
        .bind(execution)
        .fetch_optional(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        if history.is_none() {
            tx.commit().await?;
            return Ok(0);
        }
        let inserted = sqlx::query("INSERT INTO public.execution_history_late_evidence
            (workspace_id,rule_execution_id,action_position,command_evidence_id,received_at)
            SELECT a.workspace_id,a.rule_execution_id,a.action_position,c.command_evidence_id,c.received_at
            FROM public.action_executions a JOIN public.command_evidence c USING(workspace_id,command_id)
            WHERE a.workspace_id=$1 AND a.rule_execution_id=$2 AND c.evidence_type='LATE_RESULT'
            ON CONFLICT DO NOTHING")
            .bind(workspace).bind(execution).execute(&mut *tx.transaction).await.map_err(storage_error)?.rows_affected();
        if inserted > 0 {
            // Cập nhật projection revision cùng copy nhưng giữ nguyên terminal status và successor.
            let now: DateTime<Utc> = sqlx::query_scalar("UPDATE public.rule_executions SET
                history_revision=history_revision+1,history_updated_at=GREATEST(history_updated_at,clock_timestamp())
                WHERE workspace_id=$1 AND rule_execution_id=$2 RETURNING history_updated_at")
                .bind(workspace).bind(execution).fetch_one(&mut *tx.transaction).await.map_err(storage_error)?;
            tx.stage_execution_wake(workspace, execution, now).await?;
        }
        tx.commit().await?;
        Ok(inserted)
    }

    /**
     * Purge một batch snapshot terminal trước cutoff đã pin, giữ operational Command và execution receipts.
     * Input: workspace worker, cutoff cố định từ runStartedAt trừ retention, limit từ cấu hình bounded.
     * Output: số snapshot đã xóa; active trước cutoff vẫn thuộc reconciliation, không bị xóa.
     */
    pub async fn purge_rule_history(
        &self,
        workspace: Uuid,
        cutoff: DateTime<Utc>,
        limit: i64,
    ) -> Result<u64, ApplicationError> {
        if !(1..=100).contains(&limit) {
            return Err(ApplicationError::InvalidInput);
        }
        // Khóa parent trước khi xóa child để cùng thứ tự late-evidence copy, và tránh purge active.
        let deleted = sqlx::query("WITH expired AS MATERIALIZED (
              SELECT e.workspace_id,e.rule_execution_id FROM public.rule_executions e
              JOIN public.rule_execution_snapshots s USING(workspace_id,rule_execution_id)
              WHERE e.workspace_id=$1 AND e.admitted_at<$2 AND e.state NOT IN ('RUNNING','WAITING')
              ORDER BY e.admitted_at,e.rule_execution_id LIMIT $3 FOR UPDATE OF e SKIP LOCKED
            ) DELETE FROM public.rule_execution_snapshots s USING expired
              WHERE (s.workspace_id,s.rule_execution_id)=(expired.workspace_id,expired.rule_execution_id)")
            .bind(workspace).bind(cutoff).bind(limit).execute(&self.pool).await.map_err(storage_error)?;
        Ok(deleted.rows_affected())
    }
}
