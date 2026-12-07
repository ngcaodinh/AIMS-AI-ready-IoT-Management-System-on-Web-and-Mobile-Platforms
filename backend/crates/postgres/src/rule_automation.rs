//! FEAT031/033: admission Command automation dưới cùng thiết bị, actuator và epoch fence với manual.

use chrono::{DateTime, Utc};
use iot_application::{
    command_admission::CommandAdmissionTransaction,
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
    rule_evaluation::{RuleEvaluationTransaction, RuleTriggerIntake},
};
use iot_domain::{command_clock::verify_command_clock, rule_execution::ExecutionRateKind};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    PgIdentityStore, PgUnitOfWork,
    rule_wait::{ActionLocator, ActionResult},
    storage_error,
};

#[derive(Debug, PartialEq, Eq)]
pub enum AutomationProgress {
    Idle,
    Deferred,
    FinishedWithoutCommand,
    Admitted(Uuid),
}

impl PgIdentityStore {
    /**
     * Chọn một SET_VALUE trong workspace fixture theo priority rồi đến thời gian và UUID ổn định.
     * Input: workspace của worker đã scope; locator đọc ngoài transaction không cấp quyền.
     * Output: Command intent đã commit hoặc kết quả không phát lệnh; final claim là boundary riêng.
     */
    pub async fn advance_rule_automation(
        &self,
        workspace: Uuid,
    ) -> Result<AutomationProgress, ApplicationError> {
        let row=sqlx::query("SELECT e.rule_execution_id,e.rule_id,e.rule_version_id,e.owner_user_id_snapshot,
                e.rule_generation_snapshot,e.trigger_key,e.deadline_at,a.action_position,d.target_device_id
            FROM public.rule_executions e JOIN public.action_executions a USING(workspace_id,rule_execution_id,rule_version_id)
            JOIN public.action_jobs j USING(workspace_id,rule_execution_id,action_position)
            JOIN public.rule_version_actions d USING(workspace_id,rule_version_id,action_position)
            JOIN public.rule_versions v ON (v.workspace_id,v.rule_version_id)=(e.workspace_id,e.rule_version_id)
            WHERE e.workspace_id=$1 AND e.state='RUNNING' AND e.next_action_position=a.action_position
              AND e.rule_generation_snapshot IS NOT NULL AND a.state='READY' AND j.state='READY'
              AND least(j.due_at,e.deadline_at)<=clock_timestamp()
              AND coalesce(j.lease_until,'-infinity')<=clock_timestamp()
              AND d.action_type='SET_VALUE'
              AND (e.deadline_at<=clock_timestamp() OR NOT EXISTS (
                SELECT FROM public.commands pending_auto
                WHERE (pending_auto.workspace_id,pending_auto.device_id,pending_auto.stream_key)
                    =(e.workspace_id,d.target_device_id,d.target_stream_key)
                  AND pending_auto.origin_type='AUTOMATION'
                  AND pending_auto.state IN ('ADMITTED','DISPATCHING','DISPATCHED','ACCEPTED')
              ))
            ORDER BY CASE v.priority WHEN 'HIGH' THEN 0 WHEN 'NORMAL' THEN 1 ELSE 2 END,
              j.due_at,a.action_execution_id LIMIT 1")
            .bind(workspace).fetch_optional(&self.pool).await.map_err(storage_error)?;
        let Some(row) = row else {
            return Ok(AutomationProgress::Idle);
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
        let intake = RuleTriggerIntake {
            workspace_id: workspace,
            rule_id: locator.rule,
            rule_version_id: row.try_get("rule_version_id").map_err(storage_error)?,
            generation: row
                .try_get("rule_generation_snapshot")
                .map_err(storage_error)?,
            stable_trigger_id: row.try_get("trigger_key").map_err(storage_error)?,
            intake_expires_at: row.try_get("deadline_at").map_err(storage_error)?,
        };
        let device = row.try_get("target_device_id").map_err(storage_error)?;
        let mut tx = self.begin().await?;
        let result = tx.admit_rule_command(locator, &intake, device).await?;
        tx.commit().await?;
        Ok(result)
    }
}

impl PgUnitOfWork {
    /// Giữ slot clock, User, Workspace/quota, Rule/Execution, Device và Actuator theo đúng thứ tự.
    async fn admit_rule_command(
        &mut self,
        locator: ActionLocator,
        intake: &RuleTriggerIntake,
        device: Uuid,
    ) -> Result<AutomationProgress, ApplicationError> {
        // Adapter clock được cài bởi fixture. Thiếu authority không được bù bằng clock của request.
        let clock_locked = self
            .lock_fixture_command_clock(locator.workspace, device)
            .await?;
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
        let fence = self
            .read_locked_evaluation_rule(intake, locator.owner, authority.role)
            .await?;
        let action=sqlx::query("SELECT a.action_execution_id,a.stable_action_id,d.target_stream_key,
                  d.target_template_version_id, d.target_value,e.owner_grant_generation_snapshot,
                  m.authorization_version,x.manual_epoch_at_start
              FROM public.rule_executions e JOIN public.action_executions a USING(workspace_id,rule_execution_id,rule_version_id)
              JOIN public.action_jobs j USING(workspace_id,rule_execution_id,action_position)
              JOIN public.rule_version_actions d USING(workspace_id,rule_version_id,action_position)
              JOIN public.execution_actuator_snapshots x ON (x.workspace_id,x.rule_execution_id,x.device_id,x.stream_key)
                =(e.workspace_id,e.rule_execution_id,d.target_device_id,d.target_stream_key)
              JOIN public.memberships m ON (m.workspace_id,m.user_id)=(e.workspace_id,e.owner_user_id_snapshot)
              WHERE e.workspace_id=$1 AND e.rule_execution_id=$2 AND e.rule_id=$3 AND e.rule_version_id=$4
                AND e.rule_generation_snapshot=$5 AND e.next_action_position=$6 AND a.action_position=$6
                AND e.owner_user_id_snapshot=$7 AND d.target_device_id=$8 AND d.action_type='SET_VALUE'
                AND e.state='RUNNING' AND a.state='READY' AND a.command_id IS NULL AND j.state='READY'
                AND least(j.due_at,e.deadline_at)<=clock_timestamp()
                AND coalesce(j.lease_until,'-infinity')<=clock_timestamp()
              FOR UPDATE OF e,a,j")
            .bind(locator.workspace).bind(locator.execution).bind(locator.rule).bind(intake.rule_version_id)
            .bind(intake.generation).bind(locator.position).bind(locator.owner).bind(device)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(action) = action else {
            return Ok(AutomationProgress::Idle);
        };
        let authz: i64 = action
            .try_get("authorization_version")
            .map_err(storage_error)?;
        let grant = action
            .try_get::<i64, _>("owner_grant_generation_snapshot")
            .map_err(storage_error)?;
        // Chốt job mất quyền hoặc hết hạn trước khi đụng Device; không để candidate đầu che job hợp lệ.
        let now = self.evaluation_now().await?;
        let barrier = if !authority.workspace_active {
            Some("CANCELLED_WORKSPACE_UNAVAILABLE")
        } else if !account_active
            || !authority.membership_active
            || !authority.grant_active
            || grant != authority.grant_generation
        {
            Some("CANCELLED_PERMISSION_CHANGED")
        } else if !fence.current {
            Some("CANCELLED_RULE_VERSION_STALE")
        } else if now >= intake.intake_expires_at {
            Some("CANCELLED_DEADLINE")
        } else {
            None
        };
        if let Some(reason) = barrier {
            self.cancel_pending_execution(locator, reason, now).await?;
            self.stage_execution_wake(locator.workspace, locator.execution, now)
                .await?;
            return Ok(AutomationProgress::FinishedWithoutCommand);
        }
        let stream: &str = action.try_get("target_stream_key").map_err(storage_error)?;
        let pin: Uuid = action
            .try_get("target_template_version_id")
            .map_err(storage_error)?;
        let target=sqlx::query("SELECT d.lifecycle_status,d.owner_user_id,r.presence_state,r.last_seen_at,
                  r.maintenance,sd.data_type
              FROM public.devices d JOIN public.datastream_definitions sd
                ON (sd.workspace_id,sd.template_version_id)=(d.workspace_id,d.template_version_id)
              LEFT JOIN public.device_runtime r ON (r.workspace_id,r.device_id)=(d.workspace_id,d.device_id)
              WHERE d.workspace_id=$1 AND d.device_id=$2 AND d.template_version_id=$3 AND sd.stream_key=$4
                AND sd.channel_kind='ACTUATOR' FOR UPDATE OF d")
            .bind(locator.workspace).bind(device).bind(pin).bind(stream)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(target) = target else {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::KnownFailure("CAPABILITY_INVALID"),
                )
                .await;
        };
        if !fence.is_admin
            && target
                .try_get::<Uuid, _>("owner_user_id")
                .map_err(storage_error)?
                != locator.owner
        {
            let now = self.evaluation_now().await?;
            self.cancel_pending_execution(locator, "CANCELLED_PERMISSION_CHANGED", now)
                .await?;
            self.stage_execution_wake(locator.workspace, locator.execution, now)
                .await?;
            return Ok(AutomationProgress::FinishedWithoutCommand);
        }
        let epoch: i64 = action
            .try_get("manual_epoch_at_start")
            .map_err(storage_error)?;
        // Đọc lại slot dưới khóa actuator; command auto có thể vừa thắng sau khi worker đọc locator.
        let (actual_epoch, unresolved, occupied): (i64, bool, Option<String>) = sqlx::query_as("SELECT a.manual_epoch,
                a.unresolved_command_id IS NOT NULL, (SELECT c.origin_type FROM public.commands c
                    WHERE (c.workspace_id,c.device_id,c.stream_key)=(a.workspace_id,a.device_id,a.stream_key)
                      AND c.state IN ('ADMITTED','DISPATCHING','DISPATCHED','ACCEPTED'))
             FROM public.actuator_states a WHERE (a.workspace_id,a.device_id,a.stream_key)=($1,$2,$3) FOR UPDATE")
            .bind(locator.workspace).bind(device).bind(stream).fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        let now = self.evaluation_now().await?;
        if now >= intake.intake_expires_at {
            self.cancel_pending_execution(locator, "CANCELLED_DEADLINE", now)
                .await?;
            self.stage_execution_wake(locator.workspace, locator.execution, now)
                .await?;
            return Ok(AutomationProgress::FinishedWithoutCommand);
        }
        if actual_epoch != epoch {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::TargetCancelled("CANCELLED_MANUAL_OVERRIDE"),
                )
                .await;
        }
        let active = target
            .try_get::<&str, _>("lifecycle_status")
            .map_err(storage_error)?
            == "ACTIVE";
        let maintenance = target
            .try_get::<Option<&str>, _>("maintenance")
            .map_err(storage_error)?;
        let online = target
            .try_get::<Option<&str>, _>("presence_state")
            .map_err(storage_error)?
            == Some("ONLINE");
        let last_seen: Option<DateTime<Utc>> =
            target.try_get("last_seen_at").map_err(storage_error)?;
        if !active {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::TargetCancelled("CANCELLED_TARGET_UNAVAILABLE"),
                )
                .await;
        }
        if maintenance.is_some_and(|value| value != "NONE") {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::KnownFailure("DEVICE_MAINTENANCE"),
                )
                .await;
        }
        if !online
            || last_seen.is_none_or(|seen| !(0..=30_000).contains(&(now - seen).num_milliseconds()))
        {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::KnownFailure("DEVICE_OFFLINE"),
                )
                .await;
        }
        let clock = self
            .fixture_command_clock(locator.workspace, device)
            .await?;
        if !clock_locked
            || clock.is_none_or(|(policy, evidence)| {
                verify_command_clock(
                    policy,
                    evidence.binding,
                    evidence,
                    now.timestamp_millis(),
                    now.timestamp_millis() + 10_000,
                )
                .is_none()
            })
        {
            return self
                .finish_automation_guard(
                    locator,
                    authz,
                    ActionResult::KnownFailure("DEVICE_CLOCK_UNSYNCED"),
                )
                .await;
        }
        if !unresolved && occupied.as_deref() == Some("AUTOMATION") {
            return Ok(AutomationProgress::Deferred);
        }
        if unresolved || occupied.is_some() {
            return self
                .finish_automation_guard(locator, authz, ActionResult::KnownFailure("DEVICE_BUSY"))
                .await;
        }
        let (count, ledger_time) = self
            .rule_rate_window(
                locator.workspace,
                locator.rule,
                ExecutionRateKind::Command,
                now,
            )
            .await?;
        if count >= ExecutionRateKind::Command.cap() {
            self.disable_rule_command_rate(intake, count, now).await?;
            self.cancel_pending_execution(locator, "RULE_RATE_LIMITED", now)
                .await?;
            self.stage_execution_wake(locator.workspace, locator.execution, now)
                .await?;
            return Ok(AutomationProgress::FinishedWithoutCommand);
        }
        let command = Uuid::new_v4();
        let correlation = Uuid::new_v4();
        let action_id: Uuid = action
            .try_get("action_execution_id")
            .map_err(storage_error)?;
        let key: &str = action.try_get("stable_action_id").map_err(storage_error)?;
        let value: sqlx::types::JsonValue =
            action.try_get("target_value").map_err(storage_error)?;
        let value_type: &str = target.try_get("data_type").map_err(storage_error)?;
        // Command guarda valores tipados da versão imutável; schema e FK recusam formas incompatíveis.
        let numeric = value.as_f64().filter(|number| number.is_finite());
        let created = sqlx::query("WITH instant AS MATERIALIZED (SELECT date_trunc('milliseconds',clock_timestamp()) AS at),
              reserved AS (
                UPDATE public.actuator_states SET last_admission_order=last_admission_order+1
                WHERE (workspace_id,device_id,stream_key)=($1,$2,$3) AND manual_epoch=$4 AND unresolved_command_id IS NULL
                RETURNING last_admission_order
              ), inserted AS (
                INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,action_execution_id,
                  value_type,numeric_value,boolean_value,text_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
                SELECT $1,$5,$2,$3,'AUTOMATION',$6,$7,$8,$9,$10,at,at+interval '10 seconds',$4,last_admission_order
                FROM reserved,instant WHERE at<$12 RETURNING admitted_at
              ), wake AS (
                INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
                SELECT gen_random_uuid(),$1,'COMMAND_DISPATCH_REQUESTED:'||$5::uuid::text,'COMMAND_DISPATCH_REQUESTED',1,
                  jsonb_build_object('commandId',$5::uuid,'correlationId',$11::uuid),admitted_at FROM inserted RETURNING outbox_event_id,created_at
              ) INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
                SELECT outbox_event_id,'COMMAND_DISPATCH',created_at FROM wake")
            .bind(locator.workspace).bind(device).bind(stream).bind(epoch).bind(command).bind(action_id)
            .bind(value_type).bind(numeric).bind(value.as_bool()).bind(value.as_str()).bind(correlation)
            .bind(intake.intake_expires_at)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if created.rows_affected() != 1 {
            return Err(ApplicationError::Conflict);
        }
        self.link_automation_command(
            locator,
            intake,
            command,
            correlation,
            authz,
            key,
            ledger_time,
        )
        .await?;
        Ok(AutomationProgress::Admitted(command))
    }

    /// Khép known guard result bằng cùng state machine để CONTINUE chỉ mở action độc lập hợp lệ.
    async fn finish_automation_guard(
        &mut self,
        locator: ActionLocator,
        authz: i64,
        result: ActionResult,
    ) -> Result<AutomationProgress, ApplicationError> {
        let now = self.evaluation_now().await?;
        self.finish_runtime_action(locator, now, authz, "READY", result, None)
            .await?;
        self.stage_execution_wake(locator.workspace, locator.execution, now)
            .await?;
        Ok(AutomationProgress::FinishedWithoutCommand)
    }

    /// Lưu backlink, rate unit và audit intent của đúng Command, rollback nếu fence đã mất.
    async fn link_automation_command(
        &mut self,
        locator: ActionLocator,
        intake: &RuleTriggerIntake,
        command: Uuid,
        correlation: Uuid,
        authz: i64,
        key: &str,
        ledger_time: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        let changed = sqlx::query("WITH jobs AS (
            UPDATE public.action_jobs j SET state='AWAITING_RESULT',lease_generation=lease_generation+1,
              attempt_count=attempt_count+1 WHERE (j.workspace_id,j.rule_execution_id,j.action_position)
               =($1,$2,$3) AND j.state='READY'
            RETURNING j.workspace_id,j.rule_execution_id,j.action_position,j.lease_generation
          ), linked AS (
            UPDATE public.action_executions a SET state='AWAITING_RESULT',command_id=$4,started_at=clock_timestamp(),
              command_job_generation=j.lease_generation FROM jobs j
            WHERE (a.workspace_id,a.rule_execution_id,a.action_position)=(j.workspace_id,j.rule_execution_id,j.action_position)
                AND a.state='READY' AND a.command_id IS NULL
            RETURNING a.workspace_id,a.rule_execution_id
          ) UPDATE public.rule_executions e SET owner_authorization_version=$5,history_revision=history_revision+1,
              history_updated_at=GREATEST(history_updated_at,clock_timestamp())
            FROM linked WHERE (e.workspace_id,e.rule_execution_id)=(linked.workspace_id,linked.rule_execution_id)")
            .bind(locator.workspace).bind(locator.execution).bind(locator.position).bind(command).bind(authz)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Conflict);
        }
        sqlx::query(
            "INSERT INTO public.rule_rate_admissions(workspace_id,rule_id,rule_version_id,kind,
              stable_intent_id,episode_generation,admitted_at) VALUES($1,$2,$3,'COMMAND',$4,$5,$6)",
        )
        .bind(locator.workspace)
        .bind(locator.rule)
        .bind(intake.rule_version_id)
        .bind(key)
        .bind(intake.generation)
        .bind(ledger_time)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        sqlx::query("INSERT INTO public.audit_events(audit_event_id,workspace_id,event_type,outcome,resource_type,
            resource_id,correlation_id,occurred_at,reason_code,redacted_diff,client_type)
            VALUES($1,$2,'COMMAND_ADMITTED','SUCCESS','COMMAND',$3,$4,$5,'COMMAND_ADMITTED',
                jsonb_build_object('schema_version',1,'actor_type','SYSTEM','phase','INTENT','result','ADMITTED',
                    'entry_point','WORKER','ruleOwnerId',$6::uuid,'sourceEventId',$3::text,'executionId',$7::uuid), 'UNKNOWN')")
            .bind(Uuid::new_v4()).bind(locator.workspace).bind(command.to_string()).bind(correlation)
            .bind(ledger_time).bind(locator.owner).bind(locator.execution).execute(&mut *self.transaction)
            .await.map_err(|_| ApplicationError::AuditUnavailable)?;
        self.stage_execution_wake(locator.workspace, locator.execution, ledger_time)
            .await
    }
}
