//! Projection hẹp của Command ledger, không đọc raw evidence hoặc actuator read-back.

use iot_application::{
    command_read::{CommandLedgerRead, CommandReadTransaction, RequestedValue},
    error::ApplicationError,
};
use iot_domain::workspace::{WorkspaceAdmission, WorkspaceRole};
use sqlx::Row;
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

impl CommandReadTransaction for PgUnitOfWork {
    /// Param: scope, command — áp Admin/owner hiện hành và không tiết lộ Command khác scope.
    async fn read_command_ledger(
        &mut self,
        scope: &WorkspaceAdmission,
        command: Uuid,
        fixture_session: Option<Uuid>,
    ) -> Result<Option<CommandLedgerRead>, ApplicationError> {
        let row = sqlx::query(
            "SELECT c.device_id,c.stream_key,c.origin_type,c.state,c.outcome,c.numeric_value,c.boolean_value,
                    c.text_value,c.admitted_at,c.deadline_at,c.terminal_at,c.revision,
                    EXISTS(SELECT FROM public.command_result_receipts r WHERE (r.workspace_id,r.command_id)=(c.workspace_id,c.command_id))
                    OR EXISTS(SELECT FROM public.command_evidence e WHERE (e.workspace_id,e.command_id)=(c.workspace_id,c.command_id))
                    OR EXISTS(SELECT FROM public.command_resolutions r WHERE (r.workspace_id,r.command_id)=(c.workspace_id,c.command_id)) AS has_evidence
             FROM public.commands c JOIN public.devices d USING (workspace_id,device_id)
             WHERE c.workspace_id=$1 AND c.command_id=$2 AND ($3 OR d.owner_user_id=$4)",
        )
        .bind(scope.workspace_id)
        .bind(command)
        .bind(scope.role == WorkspaceRole::Admin)
        .bind(scope.user_id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let Some(row) = row else {
            return Ok(None);
        };
        let state: String = row.try_get("state").map_err(storage_error)?;
        let revision: i64 = row.try_get("revision").map_err(storage_error)?;
        let needs_projection = row
            .try_get::<bool, _>("has_evidence")
            .map_err(storage_error)?
            || matches!(state.as_str(), "ACCEPTED" | "SUCCEEDED" | "FAILED");
        if !(1..=9_007_199_254_740_991).contains(&revision) {
            return Err(ApplicationError::Unavailable);
        }
        // Chỉ lab có writer đã qualify mới gọi routine hẹp; mặc định giữ fail-closed với evidence.
        let fixture_result = if needs_projection {
            let session = fixture_session.ok_or(ApplicationError::Unavailable)?;
            let result: Option<String> = sqlx::query_scalar(
                "SELECT command_lab.read_result_projection($1,$2,$3)::text",
            )
            .bind(scope.workspace_id)
            .bind(command)
            .bind(session)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
            Some(result.ok_or(ApplicationError::Unavailable)?)
        } else {
            None
        };
        let requested = match (
            row.try_get::<Option<f64>, _>("numeric_value")
                .map_err(storage_error)?,
            row.try_get::<Option<bool>, _>("boolean_value")
                .map_err(storage_error)?,
            row.try_get::<Option<String>, _>("text_value")
                .map_err(storage_error)?,
        ) {
            (Some(value), None, None) if value.is_finite() => RequestedValue::Number(value),
            (None, Some(value), None) => RequestedValue::Boolean(value),
            (None, None, Some(value)) => RequestedValue::Text(value),
            _ => return Err(ApplicationError::Unavailable),
        };
        Ok(Some(CommandLedgerRead {
            id: command,
            workspace_id: scope.workspace_id,
            device_id: row.try_get("device_id").map_err(storage_error)?,
            actuator_key: row.try_get("stream_key").map_err(storage_error)?,
            source: row.try_get("origin_type").map_err(storage_error)?,
            state,
            outcome: row.try_get("outcome").map_err(storage_error)?,
            requested,
            issued_at: row.try_get("admitted_at").map_err(storage_error)?,
            expires_at: row.try_get("deadline_at").map_err(storage_error)?,
            completed_at: row.try_get("terminal_at").map_err(storage_error)?,
            revision,
            fixture_result,
        }))
    }
}
