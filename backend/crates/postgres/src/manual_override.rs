//! Các bước lưu epoch và receipt nội bộ của FEAT033 trong UoW đã khóa authority.

use iot_application::error::ApplicationError;
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

impl PgUnitOfWork {
    /// Param: scope, event, lease — target đã khóa theo User → Workspace → RuleRuntime /
    /// Execution → Device → Actuator, và lease của event đang xử lý.
    /// Param: action — ID của action thuộc execution đã khóa trước actuator.
    /// Output: true khi ghi cancellation trước final claim; lỗi lease cuối buộc rollback cả batch.
    pub async fn stage_manual_override_action(
        &mut self,
        scope: ManualOverrideScope<'_>,
        event: Uuid,
        lease: i64,
        action: Uuid,
    ) -> Result<bool, ApplicationError> {
        let Some(cutoff) = self
            .lock_manual_override_receipt(&scope, event, lease)
            .await?
        else {
            return Ok(false);
        };
        let changed: bool = sqlx::query_scalar(
            "WITH cancelled AS (
                 UPDATE public.action_executions x SET state='CANCELLED',
                     ended_at=clock_timestamp(),reason_code='CANCELLED_MANUAL_OVERRIDE'
                 FROM public.rule_version_actions d, public.execution_actuator_snapshots snapshot
                 WHERE x.workspace_id=$1 AND x.action_execution_id=$5
                   AND (d.workspace_id,d.rule_version_id,d.action_position)=(x.workspace_id,x.rule_version_id,x.action_position)
                   AND (d.target_device_id,d.target_stream_key)=($2,$3) AND d.action_type='SET_VALUE'
                   AND (snapshot.workspace_id,snapshot.rule_execution_id,snapshot.device_id,snapshot.stream_key)
                       =(x.workspace_id,x.rule_execution_id,d.target_device_id,d.target_stream_key)
                   AND snapshot.manual_epoch_at_start<$4 AND x.state IN ('BLOCKED','READY','WAITING')
                   AND NOT EXISTS (SELECT FROM public.action_jobs j
                       WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
                         =(x.workspace_id,x.rule_execution_id,x.action_position)
                         AND j.state NOT IN ('BLOCKED','READY','WAITING','CANCELLED'))
                   AND NOT EXISTS (SELECT FROM public.commands c
                       WHERE c.workspace_id=x.workspace_id
                         AND (c.action_execution_id=x.action_execution_id OR c.command_id=x.command_id)
                         AND (c.dispatch_intent_at IS NOT NULL OR c.outcome='UNKNOWN'
                           OR c.state IN ('DISPATCHING','DISPATCHED','ACCEPTED','SUCCEEDED','FAILED','TIMED_OUT')))
                 RETURNING x.workspace_id,x.rule_execution_id,x.action_position
             ), jobs AS (
                 UPDATE public.action_jobs j SET state='CANCELLED',lease_until=NULL,
                     lease_generation=lease_generation+1 FROM cancelled x
                 WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
                     =(x.workspace_id,x.rule_execution_id,x.action_position)
                   AND j.state IN ('BLOCKED','READY','WAITING')
             ) SELECT EXISTS (SELECT FROM cancelled)",
        )
        .bind(scope.workspace)
        .bind(scope.device)
        .bind(scope.stream)
        .bind(cutoff)
        .bind(action)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if changed
            && self
                .lock_manual_override_receipt(&scope, event, lease)
                .await?
                .is_none()
        {
            return Err(ApplicationError::Conflict);
        }
        Ok(changed)
    }

    /// Kiểm scope, Command thắng và payload chính xác khi lấy lease, dưới khóa actuator của caller.
    async fn lock_manual_override_receipt(
        &mut self,
        scope: &ManualOverrideScope<'_>,
        event: Uuid,
        lease: i64,
    ) -> Result<Option<i64>, ApplicationError> {
        sqlx::query_scalar(
            "SELECT c.manual_epoch_snapshot FROM public.outbox_events e
             JOIN public.outbox_consumptions receipt USING (outbox_event_id)
             JOIN public.actuator_states a ON a.workspace_id=e.workspace_id
             JOIN public.commands c ON (c.workspace_id,c.device_id,c.stream_key)
                 =(a.workspace_id,a.device_id,a.stream_key)
             WHERE (a.workspace_id,a.device_id,a.stream_key)=($1,$2,$3)
               AND e.outbox_event_id=$4 AND receipt.consumer_code='AUTOMATION_MANUAL_OVERRIDE'
               AND receipt.state='PROCESSING' AND receipt.lease_generation=$5 AND receipt.lease_until>clock_timestamp()
               AND e.event_type='ACTUATOR_MANUAL_EPOCH_ADVANCED' AND e.payload_schema_version=1
               AND e.event_key='ACTUATOR_MANUAL_EPOCH_ADVANCED:'||c.command_id::text
               AND c.origin_type IN ('MANUAL','INTEGRATION') AND c.manual_epoch_snapshot>0
               AND c.manual_epoch_snapshot<=a.manual_epoch
               AND e.payload=jsonb_build_object('deviceId',c.device_id,'actuatorKey',c.stream_key,
                    'commandId',c.command_id,'manualEpoch',c.manual_epoch_snapshot::text)
             FOR UPDATE OF receipt",
        )
        .bind(scope.workspace)
        .bind(scope.device)
        .bind(scope.stream)
        .bind(event)
        .bind(lease)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }

    /// Param: workspace, device, stream, event, lease — target đã khóa và receipt của consumer.
    /// Output: true chỉ khi epoch/source hợp lệ và không còn action pending thuộc cutoff.
    /// Caller giữ Workspace → Device → ActuatorState trước khi xác nhận coverage; không khóa RuleRuntime sau đó.
    pub async fn stage_complete_manual_override(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        event: Uuid,
        lease: i64,
    ) -> Result<bool, ApplicationError> {
        sqlx::query_scalar(
            "SELECT CASE WHEN EXISTS (
                 SELECT 1 FROM public.outbox_events e
                 JOIN public.actuator_states a ON a.workspace_id=e.workspace_id
                 JOIN public.commands c ON (c.workspace_id,c.device_id,c.stream_key)
                    =(a.workspace_id,a.device_id,a.stream_key)
                 WHERE (a.workspace_id,a.device_id,a.stream_key)=($1,$2,$3)
                   AND e.outbox_event_id=$4 AND e.event_type='ACTUATOR_MANUAL_EPOCH_ADVANCED'
                   AND e.payload_schema_version=1 AND e.event_key='ACTUATOR_MANUAL_EPOCH_ADVANCED:'||c.command_id::text
                   AND c.origin_type IN ('MANUAL','INTEGRATION') AND c.manual_epoch_snapshot>0
                   AND c.manual_epoch_snapshot<=a.manual_epoch
                   AND e.payload=jsonb_build_object('deviceId',c.device_id,'actuatorKey',c.stream_key,
                        'commandId',c.command_id,'manualEpoch',c.manual_epoch_snapshot::text)
                   AND NOT EXISTS (
                     SELECT 1 FROM public.action_executions x
                     JOIN public.rule_version_actions d USING (workspace_id,rule_version_id,action_position)
                     LEFT JOIN public.execution_actuator_snapshots snapshot ON
                         (snapshot.workspace_id,snapshot.rule_execution_id,snapshot.device_id,snapshot.stream_key)
                         =(x.workspace_id,x.rule_execution_id,d.target_device_id,d.target_stream_key)
                     WHERE (d.workspace_id,d.target_device_id,d.target_stream_key)=($1,$2,$3)
                       AND d.action_type='SET_VALUE' AND x.state IN ('BLOCKED','READY','WAITING')
                       AND (snapshot.manual_epoch_at_start IS NULL OR snapshot.manual_epoch_at_start<c.manual_epoch_snapshot)
                       AND NOT EXISTS (SELECT FROM public.action_jobs j
                           WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
                             =(x.workspace_id,x.rule_execution_id,x.action_position)
                             AND j.state NOT IN ('BLOCKED','READY','WAITING','CANCELLED'))
                       AND NOT EXISTS (SELECT FROM public.commands auto
                           WHERE auto.workspace_id=x.workspace_id AND
                               (auto.action_execution_id=x.action_execution_id OR auto.command_id=x.command_id)
                               AND (auto.dispatch_intent_at IS NOT NULL OR auto.outcome='UNKNOWN'
                                   OR auto.state IN ('DISPATCHING','DISPATCHED','ACCEPTED','SUCCEEDED','FAILED','TIMED_OUT')))
                   )
             ) THEN public.complete_outbox($4,'AUTOMATION_MANUAL_OVERRIDE',$5) ELSE false END",
        )
        .bind(workspace)
        .bind(device)
        .bind(stream)
        .bind(event)
        .bind(lease)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }

    /// Param: workspace, device, stream, command — target và Command automation ở slot đã khóa.
    /// Caller đã chạy guard manual 016 và chỉ commit cùng admission replacement.
    /// Output: revision mới khi slot được giải phóng trước final claim; None giữ nguyên ledger.
    pub async fn stage_cancel_preclaim_automation(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        command: Uuid,
    ) -> Result<Option<i64>, ApplicationError> {
        sqlx::query_scalar(
            r#"WITH cancelled AS (
                 UPDATE public.commands c SET state='CANCELLED',outcome='FAILED',
                     terminal_at=clock_timestamp(),revision=c.revision+1
                 FROM public.actuator_states a
                 WHERE (c.workspace_id,c.device_id,c.stream_key,c.command_id)=($1,$2,$3,$4)
                   AND (a.workspace_id,a.device_id,a.stream_key)=(c.workspace_id,c.device_id,c.stream_key)
                   AND a.unresolved_command_id IS NULL AND c.origin_type='AUTOMATION'
                   AND c.state='ADMITTED' AND c.dispatch_intent_at IS NULL AND c.outcome='PENDING'
                   AND EXISTS (SELECT 1 FROM public.action_executions x
                       WHERE x.workspace_id=c.workspace_id AND x.action_execution_id=c.action_execution_id
                         AND x.state IN ('BLOCKED','READY','WAITING')
                         AND (x.command_id IS NULL OR x.command_id=c.command_id)
                         AND NOT EXISTS (SELECT 1 FROM public.action_jobs j
                             WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
                               =(x.workspace_id,x.rule_execution_id,x.action_position)
                               AND j.state NOT IN ('BLOCKED','READY','WAITING')))
                 RETURNING c.revision,c.terminal_at
             ), event AS (
                 INSERT INTO public.outbox_events
                     (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
                 SELECT gen_random_uuid(),$1,'command.updated:'||$4::uuid::text||':'||revision::text,'command.updated',1,
                     jsonb_build_object('resourceId',$4::uuid,'revision',revision,
                         'occurredAt',to_char(terminal_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                         'data',jsonb_build_object('deviceId',$2::uuid))
                 FROM cancelled
             )
             SELECT revision FROM cancelled"#,
        )
        .bind(workspace)
        .bind(device)
        .bind(stream)
        .bind(command)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }

    /// Param: workspace, device, stream, command — admission đã stage cùng idempotency, audit
    /// và dispatch work; caller vẫn giữ các khóa đã dùng cho guard 016 và ActuatorState.
    /// Output: epoch đã stage; khi không đủ điều kiện thì trả None và caller hủy admission.
    /// Hàm không cấp quyền admission, tạo Command hoặc final claim.
    pub async fn stage_manual_override_epoch(
        &mut self,
        workspace: Uuid,
        device: Uuid,
        stream: &str,
        command: Uuid,
    ) -> Result<Option<i64>, ApplicationError> {
        sqlx::query_scalar(
            "WITH advance AS (
                 UPDATE public.actuator_states a SET manual_epoch=a.manual_epoch+1
                 FROM public.commands c
                 WHERE (a.workspace_id,a.device_id,a.stream_key)=($1,$2,$3)
                   AND (c.workspace_id,c.device_id,c.stream_key)=(a.workspace_id,a.device_id,a.stream_key)
                   AND c.command_id=$4 AND c.origin_type IN ('MANUAL','INTEGRATION')
                   AND c.state='ADMITTED' AND c.dispatch_intent_at IS NULL AND c.outcome='PENDING'
                   AND a.unresolved_command_id IS NULL AND c.manual_epoch_snapshot>a.manual_epoch
                   AND c.manual_epoch_snapshot-1=a.manual_epoch AND c.deadline_at>clock_timestamp()
                   AND EXISTS (SELECT 1 FROM public.workspace_idempotency_records i
                       WHERE i.workspace_id=c.workspace_id AND i.command_id=c.command_id
                         AND i.state='COMPLETED' AND i.response_status=202
                         AND (i.user_id,i.api_key_id) IS NOT DISTINCT FROM (c.actor_user_id,c.api_key_id))
                 RETURNING a.manual_epoch
             ), event AS (
                 INSERT INTO public.outbox_events
                     (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
                 SELECT gen_random_uuid(),$1,'ACTUATOR_MANUAL_EPOCH_ADVANCED:'||$4::uuid::text,
                     'ACTUATOR_MANUAL_EPOCH_ADVANCED',1,jsonb_build_object(
                         'deviceId',$2::uuid,'actuatorKey',$3::text,'commandId',$4::uuid,'manualEpoch',manual_epoch::text)
                 FROM advance RETURNING outbox_event_id,created_at
             ), consumption AS (
                 INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
                 SELECT outbox_event_id,'AUTOMATION_MANUAL_OVERRIDE',created_at FROM event
             )
             SELECT manual_epoch FROM advance",
        )
        .bind(workspace)
        .bind(device)
        .bind(stream)
        .bind(command)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }
}

/// Target journal an toàn khi caller đã khóa theo thứ tự 033.
pub struct ManualOverrideScope<'a> {
    pub workspace: Uuid,
    pub device: Uuid,
    pub stream: &'a str,
}

#[cfg(test)]
mod tests;
