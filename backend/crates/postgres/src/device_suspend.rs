//! Admission FEAT039; worker ingress lấy fence trong transaction riêng.

use chrono::{DateTime, Utc};
use iot_application::{
    device_suspend::{DeviceSuspendTransaction, LockedSuspend, SuspendAdmission, SuspendIntent},
    error::ApplicationError,
    ports::IdentityTransaction,
};
use iot_domain::{audit_write::AuditDetail, identity::AuditRecord};
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

impl DeviceSuspendTransaction for PgUnitOfWork {
    /// Đọc lifecycle và operation pending sau khi khóa scoped Device.
    async fn lock_suspend(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> Result<Option<LockedSuspend>, ApplicationError> {
        let row = sqlx::query_as::<_, (i64, String, i64)>(
            "SELECT revision,lifecycle_status,lifecycle_epoch FROM public.devices
             WHERE workspace_id=$1 AND device_id=$2 FOR UPDATE",
        )
        .bind(workspace)
        .bind(device)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let Some((revision, lifecycle, epoch)) = row else {
            return Ok(None);
        };
        let operation=sqlx::query_as::<_,(Uuid,String,Option<i64>)>(
            "SELECT device_operation_id,operation_type,intent_lifecycle_epoch FROM public.device_operations
             WHERE workspace_id=$1 AND device_id=$2 AND settled_at IS NULL",
        ).bind(workspace).bind(device).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let supersedes_resume = operation.as_ref().and_then(|(id, kind, _)| {
            (lifecycle == "SUSPENDED" && kind == "RESUME").then_some(*id)
        });
        let available = supersedes_resume.is_some()
            || (operation.is_none() && matches!(lifecycle.as_str(), "ACTIVE" | "REGISTERED"));
        let current = operation.and_then(|(operation, kind, intent_epoch)| {
            (lifecycle == "SUSPENDED" && kind == "SUSPEND" && intent_epoch == Some(epoch))
                .then_some(SuspendAdmission {
                    operation,
                    revision,
                    lifecycle_epoch: epoch,
                })
        });
        Ok(Some(LockedSuspend {
            revision,
            current,
            available,
            supersedes_resume,
        }))
    }

    /// Clock database sau khi Device fence đã giữ.
    async fn suspend_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// CAS đóng backend, ghi revoke/cancel intent và audit. Không lấy slot hoặc gọi broker.
    async fn persist_suspend(
        &mut self,
        intent: SuspendIntent<'_>,
    ) -> Result<SuspendAdmission, ApplicationError> {
        let workspace = intent.scope.workspace_id;
        let device = intent.device;
        let operation = Uuid::new_v4();
        let (revision,epoch)=sqlx::query_as::<_,(i64,i64)>(
            "UPDATE public.devices SET lifecycle_status='SUSPENDED',revision=revision+1,
                lifecycle_epoch=lifecycle_epoch+1,authorization_version=authorization_version+1,updated_at=$4
             WHERE workspace_id=$1 AND device_id=$2 AND revision=$3
               AND (lifecycle_status IN ('ACTIVE','REGISTERED') OR ($5 AND lifecycle_status='SUSPENDED'))
             RETURNING revision,lifecycle_epoch",
        ).bind(workspace).bind(device).bind(intent.revision).bind(intent.now).bind(intent.supersedes_resume.is_some())
        .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?.ok_or(ApplicationError::StaleRevision)?;
        if let Some(resume) = intent.supersedes_resume {
            // Chuyển nghĩa vụ cleanup sang suspend thay vì coi C2 đã settle tại broker.
            let transferred=sqlx::query(
                "UPDATE public.device_operations SET state='NEEDS_ATTENTION',settled_at=$4,superseded_by_operation=$5
                 WHERE workspace_id=$1 AND device_id=$2 AND device_operation_id=$3
                   AND operation_type='RESUME' AND settled_at IS NULL",
            ).bind(workspace).bind(device).bind(resume).bind(intent.now).bind(operation)
            .execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected();
            if transferred != 1 {
                return Err(ApplicationError::Conflict);
            }
        }
        // Khóa Device giữ nguyên đến commit; revoke state chưa phải xác nhận từ broker.
        let generations=sqlx::query_scalar::<_,i64>(
            "UPDATE public.device_credentials SET credential_state='REVOCATION_PENDING'
             WHERE workspace_id=$1 AND device_id=$2 AND credential_state IN ('ACTIVE','PROVISIONING','REVOCATION_PENDING')
             RETURNING credential_generation",
        ).bind(workspace).bind(device).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        let mut generations = generations;
        generations.sort_unstable();
        sqlx::query(
            "INSERT INTO public.device_operations(workspace_id,device_id,device_operation_id,operation_type,
                state,requested_revision,actor_user_id,intent_at,intent_lifecycle_epoch,private_reason,
                revoke_generations,cancellation_pending)
             VALUES($1,$2,$3,'SUSPEND','PENDING',$4,$5,$6,$7,$8,$9,true)",
        ).bind(workspace).bind(device).bind(operation).bind(intent.revision).bind(intent.scope.user_id)
        .bind(intent.now).bind(epoch).bind(intent.reason).bind(generations)
        .execute(&mut *self.transaction).await.map_err(storage_error)?;
        self.append_audit(AuditRecord {
            workspace_id: Some(workspace),
            actor_user_id: Some(intent.scope.user_id),
            session_id: Some(intent.principal.session_id()),
            correlation_id: intent.correlation,
            client_type: intent.principal.client_type(),
            detail: AuditDetail::DeviceSuspendAdmitted {
                device_id: device,
                operation_id: operation,
                revision_before: intent.revision,
                revision_after: revision,
                lifecycle_epoch: epoch,
                occurred_at: intent.now,
            },
        })
        .await?;
        Ok(SuspendAdmission {
            operation,
            revision,
            lifecycle_epoch: epoch,
        })
    }
}
