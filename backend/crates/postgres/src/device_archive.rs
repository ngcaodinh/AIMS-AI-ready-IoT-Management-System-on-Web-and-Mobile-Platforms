//! Projection blocker của Device từ ledger hiện hành; không đọc chứng từ hoặc material secret.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    device_archive::{ArchiveLedgerFacts, ArchiveReadTransaction},
    error::ApplicationError,
};
use iot_domain::device_archive::ArchiveLifecycle;
use sqlx::Row;
use uuid::Uuid;

impl ArchiveReadTransaction for PgUnitOfWork {
    /// Đọc blocker theo Device/workspace đã authorize; đồng hồ đi cùng snapshot của query.
    async fn archive_ledger_facts(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> Result<Option<(ArchiveLedgerFacts, DateTime<Utc>)>, ApplicationError> {
        // Các EXISTS giữ cả workspace và device, chỉ bind UUID và không trả dữ liệu từng hàng ledger.
        let row=sqlx::query("SELECT d.lifecycle_status,d.revision,clock_timestamp() AS checked_at,
            EXISTS (SELECT 1 FROM public.commands c
                LEFT JOIN public.command_resolutions r USING (workspace_id,command_id)
                WHERE (c.workspace_id,c.device_id)=(d.workspace_id,d.device_id)
                  AND (c.state IN ('ADMITTED','DISPATCHING','DISPATCHED','ACCEPTED') OR c.outcome='PENDING'
                    OR (c.outcome='UNKNOWN' AND coalesce(r.resolution_status,'UNRESOLVED')='UNRESOLVED'))) AS unsettled_command,
            EXISTS (SELECT 1 FROM public.ota_jobs j WHERE (j.workspace_id,j.device_id)=(d.workspace_id,d.device_id)
                AND (j.settled_at IS NULL OR j.state IN ('QUEUED','DISPATCHING','ACCEPTED','DOWNLOADING','VERIFYING','REBOOTING','HEALTH_CHECK','RECOVERY_REQUIRED'))) AS unsettled_ota,
            (EXISTS (SELECT 1 FROM public.device_operations o WHERE (o.workspace_id,o.device_id)=(d.workspace_id,d.device_id) AND o.settled_at IS NULL)
             OR EXISTS (SELECT 1 FROM public.enrollment_cleanup_operations o WHERE (o.workspace_id,o.device_id)=(d.workspace_id,d.device_id) AND o.settled_at IS NULL)
             OR EXISTS (SELECT 1 FROM public.device_enrollment_guards g WHERE (g.workspace_id,g.device_id)=(d.workspace_id,d.device_id))
             OR EXISTS (SELECT 1 FROM public.enrollment_sessions s WHERE (s.workspace_id,s.device_id)=(d.workspace_id,d.device_id)
                  AND s.state IN ('CREATED','BLE_CONNECTED','WIFI_JOINED','CLOUD_CONNECTING'))
             OR EXISTS (SELECT 1 FROM public.provisioning_operations p WHERE (p.workspace_id,p.device_id)=(d.workspace_id,d.device_id)
                  AND p.state IN ('PENDING','PROVISIONING','READY','REVOKING'))) AS unsettled_operation
            FROM public.devices d WHERE d.workspace_id=$1 AND d.device_id=$2")
            .bind(workspace).bind(device).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|row| {
            let lifecycle = match row
                .try_get::<&str, _>("lifecycle_status")
                .map_err(storage_error)?
            {
                "REGISTERED" => ArchiveLifecycle::Registered,
                "ACTIVE" => ArchiveLifecycle::Active,
                "SUSPENDED" => ArchiveLifecycle::Suspended,
                "ARCHIVED" => ArchiveLifecycle::Archived,
                _ => return Err(ApplicationError::Unavailable),
            };
            Ok((
                ArchiveLedgerFacts {
                    lifecycle,
                    revision: row.try_get("revision").map_err(storage_error)?,
                    unsettled_command: row.try_get("unsettled_command").map_err(storage_error)?,
                    unsettled_ota: row.try_get("unsettled_ota").map_err(storage_error)?,
                    unsettled_operation: row
                        .try_get("unsettled_operation")
                        .map_err(storage_error)?,
                },
                row.try_get("checked_at").map_err(storage_error)?,
            ))
        })
        .transpose()
    }
}
