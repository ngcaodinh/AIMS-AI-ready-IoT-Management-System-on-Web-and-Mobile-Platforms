//! Ghi vòng đời Rule, generation fence và audit trong cùng transaction.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::IdentityTransaction,
    rule_draft::{RuleLifecycleTransaction, RuleLifecycleWrite, RuleWriteError},
};
use iot_domain::{
    audit_write::{AuditDetail, RuleLifecycleAudit},
    identity::AuditRecord,
    rule_lifecycle::RuleRuntimeChange,
    workspace::WorkspaceAdmission,
};
use uuid::Uuid;

use super::{PgUnitOfWork, storage_error, write::append_rule_invalidation};

impl RuleLifecycleTransaction for PgUnitOfWork {
    /// Giữ quota và runtime theo thứ tự admission trước khi application khóa Rule.
    async fn lock_lifecycle_runtime(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> Result<(), RuleWriteError> {
        // Khóa quota của tenant trước vì kết thúc execution có thể giảm bộ đếm của tenant.
        sqlx::query("SELECT workspace_id FROM public.workspace_runtime_quotas WHERE workspace_id=$1 FOR UPDATE")
            .bind(scope.workspace_id)
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        // Bind cả owner và tenant để không lấy khóa runtime của Rule ngoài quyền.
        sqlx::query(
            "SELECT rt.rule_id FROM public.rule_runtime rt JOIN public.rules r USING(workspace_id,rule_id)
             WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3 FOR UPDATE OF rt",
        )
        .bind(scope.workspace_id)
        .bind(rule_id)
        .bind(scope.user_id)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(())
    }

    /// Commit pointer, generation và effects cùng CAS; giữ nguyên history của version cũ.
    async fn persist_lifecycle(
        &mut self,
        change: RuleLifecycleWrite<'_>,
    ) -> Result<DateTime<Utc>, RuleWriteError> {
        let workspace = change.scope.workspace_id;
        let rule = change.before.id;
        // Đồng hồ server được đọc sau các khóa; không nhận occurredAt từ client.
        let (revision, occurred_at): (i64, DateTime<Utc>) = sqlx::query_as(
            "UPDATE public.rules SET lifecycle_status=$5,active_rule_version_id=$6,
                revision=revision+1,updated_at=clock_timestamp()
             WHERE workspace_id=$1 AND rule_id=$2 AND owner_user_id=$3 AND revision=$4
             RETURNING revision,updated_at",
        )
        .bind(workspace)
        .bind(rule)
        .bind(change.scope.user_id)
        .bind(change.before.revision)
        .bind(change.pointers.status.as_str())
        .bind(change.pointers.active)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let obsolete_generation = match change.runtime_change {
            RuleRuntimeChange::None => None,
            RuleRuntimeChange::Disable { previous_active } => {
                // Tăng generation trước khi hủy việc chờ; giữ cooldown và ledger rate hiện hành.
                let generation = sqlx::query_scalar::<_, i64>(
                    "UPDATE public.rule_runtime SET active_generation=active_generation+1,
                        runtime_revision=runtime_revision+1,current_rule_version_id=NULL,error_disabled_reason=NULL
                     WHERE workspace_id=$1 AND rule_id=$2 AND current_rule_version_id IS NOT DISTINCT FROM $3
                     RETURNING active_generation-1",
                )
                .bind(workspace)
                .bind(rule)
                .bind(previous_active)
                .fetch_optional(&mut *self.transaction)
                .await
                .map_err(storage_error)?;
                if let Some(version_id) = previous_active {
                    if generation.is_none() {
                        return Err(ApplicationError::Unavailable.into());
                    }
                    cancel_undispatched(self, workspace, rule, version_id, occurred_at).await?;
                }
                generation
            }
            RuleRuntimeChange::Activate { .. } => {
                return Err(ApplicationError::Unavailable.into());
            }
        };
        self.append_audit(AuditRecord {
            workspace_id: Some(workspace),
            actor_user_id: Some(change.scope.user_id),
            session_id: Some(change.principal.session_id()),
            correlation_id: change.correlation_id,
            client_type: change.principal.client_type(),
            detail: AuditDetail::RuleLifecycleChanged(RuleLifecycleAudit {
                rule_id: rule,
                operation: change.operation,
                revision_before: change.before.revision,
                revision_after: revision,
                status_before: change.before_status,
                status_after: change.pointers.status,
                previous_active: change.before.active_version_id,
                obsolete_generation,
                occurred_at,
            }),
        })
        .await
        .map_err(|_| RuleWriteError::AuditUnavailable)?;
        append_rule_invalidation(
            self,
            workspace,
            rule,
            revision,
            occurred_at,
            change.correlation_id,
        )
        .await?;
        Ok(occurred_at)
    }
}

/// Hủy lịch và bước cũ chưa tạo command; giữ bước đã claim để theo dõi kết quả.
async fn cancel_undispatched(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    rule: Uuid,
    version: Uuid,
    at: DateTime<Utc>,
) -> Result<(), ApplicationError> {
    // Các khóa scope được bind; transition chỉ đổi job chưa có command và chưa vào dispatch.
    sqlx::query(
        "WITH cancelled AS (
            UPDATE public.action_jobs j SET state='CANCELLED',lease_until=NULL
            FROM public.action_executions a JOIN public.rule_executions e USING(workspace_id,rule_execution_id)
            WHERE (j.workspace_id,j.rule_execution_id,j.action_position)=
                  (a.workspace_id,a.rule_execution_id,a.action_position)
              AND e.workspace_id=$1 AND e.rule_id=$2 AND e.rule_version_id=$3
              AND e.state IN ('RUNNING','WAITING') AND a.command_id IS NULL
              AND a.state IN ('BLOCKED','READY','WAITING') AND j.state IN ('BLOCKED','READY','WAITING')
            RETURNING j.workspace_id,j.rule_execution_id,j.action_position
         )
         UPDATE public.action_executions a SET state='CANCELLED',reason_code='RULE_DISABLED',ended_at=$4
         FROM cancelled c WHERE (a.workspace_id,a.rule_execution_id,a.action_position)=
                                (c.workspace_id,c.rule_execution_id,c.action_position)",
    )
    .bind(workspace)
    .bind(rule)
    .bind(version)
    .bind(at)
    .execute(&mut *tx.transaction)
    .await
    .map_err(storage_error)?;
    // Không kết thúc execution còn bước đang dispatch hoặc chờ kết quả của command cũ.
    sqlx::query(
        "UPDATE public.rule_executions e SET state='CANCELLED',failure_reason='RULE_DISABLED',ended_at=$4
         WHERE e.workspace_id=$1 AND e.rule_id=$2 AND e.rule_version_id=$3 AND e.state IN ('RUNNING','WAITING')
           AND NOT EXISTS (SELECT FROM public.action_executions a
               WHERE (a.workspace_id,a.rule_execution_id)=(e.workspace_id,e.rule_execution_id)
                 AND a.state IN ('BLOCKED','READY','WAITING','DISPATCHING','AWAITING_RESULT'))",
    )
    .bind(workspace)
    .bind(rule)
    .bind(version)
    .bind(at)
    .execute(&mut *tx.transaction)
    .await
    .map_err(storage_error)?;
    // Chỉ hủy occurrence chưa admission; không sửa history lịch đã có execution.
    sqlx::query(
        "UPDATE public.schedule_occurrences SET state='CANCELLED'
         WHERE workspace_id=$1 AND rule_version_id=$2 AND state='PENDING'",
    )
    .bind(workspace)
    .bind(version)
    .execute(&mut *tx.transaction)
    .await
    .map_err(storage_error)?;
    Ok(())
}
