//! Writer FEAT018 cho lệnh manual hết hạn trước khi dispatch từng được ghi.

use iot_application::error::ApplicationError;
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

impl PgUnitOfWork {
    /// Param: workspace, device, stream, command — khóa đầy đủ từ ledger của worker nội bộ.
    /// Output: revision tạm nếu lệnh manual ADMITTED đã hết hạn và chưa có dispatch intent.
    /// Errors: lỗi storage hủy cả update và outbox; caller chỉ xác nhận sau commit.
    pub async fn stage_manual_command_expiry(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        command: Uuid,
    ) -> Result<Option<i64>, ApplicationError> {
        self.stage_preclaim_expiry(workspace, device, stream, command, "MANUAL")
            .await
    }

    /// Hủy đúng Command automation đã quá TTL mà chưa được final claim, giữ link action để settle.
    pub(crate) async fn stage_automation_command_expiry(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        command: Uuid,
    ) -> Result<Option<i64>, ApplicationError> {
        self.stage_preclaim_expiry(workspace, device, stream, command, "AUTOMATION")
            .await
    }

    /// Dùng cùng khóa và CAS cho hai nguồn; origin là hằng từ adapter, không lấy từ request.
    async fn stage_preclaim_expiry(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        command: Uuid,
        origin: &str,
    ) -> Result<Option<i64>, ApplicationError> {
        let workspace_exists: Option<i32> =
            sqlx::query_scalar("SELECT 1 FROM public.workspaces WHERE workspace_id=$1 FOR SHARE")
                .bind(workspace)
                .fetch_optional(&mut *self.transaction)
                .await
                .map_err(storage_error)?;
        if workspace_exists.is_none() {
            return Ok(None);
        }
        let device_exists: Option<i32> = sqlx::query_scalar(
            "SELECT 1 FROM public.devices WHERE workspace_id=$1 AND device_id=$2 FOR UPDATE",
        )
        .bind(workspace)
        .bind(device)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if device_exists.is_none() {
            return Ok(None);
        }
        let actuator_exists: Option<i32> = sqlx::query_scalar(
            "SELECT 1 FROM public.actuator_states
             WHERE workspace_id=$1 AND device_id=$2 AND stream_key=$3 FOR UPDATE",
        )
        .bind(workspace)
        .bind(device)
        .bind(stream)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if actuator_exists.is_none() {
            return Ok(None);
        }
        // Bind mốc PostgreSQL sau khóa actuator. CAS không đụng epoch, unresolved hay ledger action.
        sqlx::query_scalar(
            r#"WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now_at),
             expired AS (
                 UPDATE public.commands SET state='EXPIRED_BEFORE_DISPATCH',outcome='FAILED',
                     terminal_at=instant.now_at,revision=revision+1
                 FROM instant
                 WHERE workspace_id=$1 AND device_id=$2 AND stream_key=$3 AND command_id=$4
                     AND origin_type=$5 AND state='ADMITTED' AND dispatch_intent_at IS NULL
                     AND deadline_at<=instant.now_at
                 RETURNING revision,terminal_at
             ), event AS (
                 INSERT INTO public.outbox_events
                     (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
                 SELECT gen_random_uuid(),$1,'command.updated:'||$4::uuid::text||':'||revision::text,'command.updated',1,
                     jsonb_build_object('resourceId',$4::uuid,'revision',revision,
                         'occurredAt',to_char(terminal_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                         'data',jsonb_build_object('deviceId',$2::uuid))
                 FROM expired
             )
             SELECT revision FROM expired"#,
        )
        .bind(workspace)
        .bind(device)
        .bind(stream)
        .bind(command)
        .bind(origin)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }
}
