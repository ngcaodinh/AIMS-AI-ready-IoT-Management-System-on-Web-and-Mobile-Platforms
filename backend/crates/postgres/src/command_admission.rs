//! Scoped FEAT018 ledger readback.

use iot_application::{
    command_admission::{
        AdmissionKey, CommandAdmissionError, CommandAdmissionTransaction, CommandReplay,
        DevicePresenceRead, FreshCommand, OriginalAdmission,
    },
    device_ports::DeviceTransaction,
    error::ApplicationError,
};
use iot_domain::{
    audit_write::AuditDetail,
    command_admission::AdmissionFacts,
    command_clock::{ClockBinding, ClockEvidence, ClockPolicy},
    identity::{AuditRecord, Principal},
    template::{StreamType, StreamValue},
    workspace::WorkspaceAdmission,
};
use sqlx::Row;
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

/// Input from the locked, authorized admission boundary.
pub struct ManualCommandIntent<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub actor: &'a Principal,
    pub device: Uuid,
    pub stream: &'a str,
    pub stream_type: StreamType,
    pub value: &'a StreamValue,
    pub key: &'a AdmissionKey<'a>,
    pub manual_epoch: i64,
    pub correlation_id: Uuid,
    pub cancel_pending_command: Option<Uuid>,
}

impl PgUnitOfWork {
    /// Stage admission under the current actor, Device and actuator fences.
    /// Caller has verified clock and priority and rolls back on any error.
    pub async fn stage_manual_command(
        &mut self,
        intent: &ManualCommandIntent<'_>,
    ) -> Result<OriginalAdmission, ApplicationError> {
        sqlx::query("SAVEPOINT command_admission")
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        let result = self.stage_manual_command_rows(intent).await;
        if result.is_err() {
            sqlx::query("ROLLBACK TO SAVEPOINT command_admission")
                .execute(&mut *self.transaction)
                .await
                .map_err(storage_error)?;
        }
        sqlx::query("RELEASE SAVEPOINT command_admission")
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        result
    }

    async fn stage_manual_command_rows(
        &mut self,
        intent: &ManualCommandIntent<'_>,
    ) -> Result<OriginalAdmission, ApplicationError> {
        let workspace = intent.scope.workspace_id;
        let actor = intent.actor.user_id();
        if actor != intent.scope.user_id || intent.manual_epoch <= 0 {
            return Err(ApplicationError::Forbidden);
        }
        let allowed: bool = sqlx::query_scalar(
            "SELECT EXISTS (
                SELECT FROM public.devices
                WHERE workspace_id=$1 AND device_id=$2 AND lifecycle_status='ACTIVE'
                  AND ($3 OR owner_user_id=$4)
             )",
        )
        .bind(workspace)
        .bind(intent.device)
        .bind(intent.scope.role == iot_domain::workspace::WorkspaceRole::Admin)
        .bind(actor)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if !allowed {
            return Err(ApplicationError::ResourceNotFound);
        }
        let (kind, numeric, boolean, string) = match (intent.stream_type, intent.value) {
            (StreamType::Number, StreamValue::Number(value)) => (
                "NUMBER",
                Some(value.finite_float().ok_or(ApplicationError::InvalidInput)?),
                None,
                None,
            ),
            (StreamType::Boolean, StreamValue::Boolean(value)) => {
                ("BOOLEAN", None, Some(*value), None)
            }
            (StreamType::Enum, StreamValue::Text(value)) => {
                ("ENUM", None, None, Some(value.as_str()))
            }
            _ => return Err(ApplicationError::InvalidInput),
        };
        if let Some(pending) = intent.cancel_pending_command {
            if self
                .stage_cancel_preclaim_automation(workspace, intent.device, intent.stream, pending)
                .await?
                .is_none()
            {
                return Err(ApplicationError::Conflict);
            }
        }
        let command = Uuid::new_v4();
        let (issued_at, expires_at) = sqlx::query_as(
            "WITH instant AS MATERIALIZED (
                SELECT date_trunc('milliseconds',clock_timestamp()) AS admitted_at
             ), ordered AS (
                UPDATE public.actuator_states
                SET last_admission_order=last_admission_order+1
                WHERE (workspace_id,device_id,stream_key)=($1,$2,$3)
                  AND manual_epoch=$10::bigint-1 AND unresolved_command_id IS NULL
                  AND last_admission_order<9223372036854775807
                RETURNING last_admission_order
             ), admitted AS (
                INSERT INTO public.commands
                  (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,value_type,
                   numeric_value,boolean_value,text_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
                SELECT $1,$4,$2,$3,'MANUAL',$5,$6,$7,$8,$9,admitted_at,admitted_at+interval '10 seconds',
                       $10,last_admission_order
                FROM instant CROSS JOIN ordered
                RETURNING admitted_at,deadline_at
             ), receipt AS (
                INSERT INTO public.workspace_idempotency_records
                  (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,
                   admitted_at,expires_at,state,response_status,sanitized_result,command_id)
                SELECT $1,gen_random_uuid(),$5,$11,$12,$13,admitted_at,admitted_at+interval '24 hours','COMPLETED',202,
                   jsonb_build_object('id',$4::uuid,'state','ADMITTED','outcome','PENDING',
                                      'expiresAt',deadline_at,'canonicalizerVersion',1),$4
                FROM admitted
             ), dispatch AS (
                INSERT INTO public.outbox_events
                  (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
                SELECT gen_random_uuid(),$1,'COMMAND_DISPATCH_REQUESTED:'||$4::uuid::text,
                       'COMMAND_DISPATCH_REQUESTED',1,
                       jsonb_build_object('commandId',$4::uuid,'correlationId',$14::uuid),admitted_at
                FROM admitted RETURNING outbox_event_id,created_at
             ), work AS (
                INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
                SELECT outbox_event_id,'COMMAND_DISPATCH',created_at FROM dispatch
             )
             SELECT admitted_at,deadline_at FROM admitted",
        )
        .bind(workspace).bind(intent.device).bind(intent.stream).bind(command).bind(actor).bind(kind)
        .bind(numeric).bind(boolean).bind(string).bind(intent.manual_epoch)
        .bind(intent.key.route).bind(intent.key.key_digest.as_slice()).bind(intent.key.request_digest.as_slice())
        .bind(intent.correlation_id)
        .fetch_optional(&mut *self.transaction)
        .await.map_err(storage_error)?
        .ok_or(ApplicationError::Conflict)?;
        if self
            .stage_manual_override_epoch(workspace, intent.device, intent.stream, command)
            .await?
            != Some(intent.manual_epoch)
        {
            return Err(ApplicationError::Conflict);
        }
        self.append_device_audit(AuditRecord {
            workspace_id: Some(workspace),
            actor_user_id: Some(actor),
            session_id: Some(intent.actor.session_id()),
            correlation_id: intent.correlation_id,
            client_type: intent.actor.client_type(),
            detail: AuditDetail::CommandAdmitted {
                command_id: command,
            },
        })
        .await?;
        Ok(OriginalAdmission {
            command,
            issued_at,
            expires_at,
        })
    }
}

impl CommandAdmissionTransaction for PgUnitOfWork {
    /// Đọc runtime và transition cùng MVCC snapshot, chỉ trong scope Admin/owner đã khóa.
    async fn device_presence(
        &mut self,
        scope: &WorkspaceAdmission,
        device: Uuid,
    ) -> Result<Option<DevicePresenceRead>, ApplicationError> {
        // Param bind giữ tenant và thiết bị cố định; version 0 chỉ dùng trước transition đầu tiên.
        let row = sqlx::query(
            "SELECT d.lifecycle_status, coalesce(r.presence_state,'UNKNOWN') AS connectivity,
                    r.last_seen_at, clock_timestamp() AS snapshot_time,
                    coalesce((SELECT max(t.transition_sequence) FROM public.connectivity_transitions t
                        WHERE (t.workspace_id,t.device_id)=(d.workspace_id,d.device_id)),0) AS version
             FROM public.devices d LEFT JOIN public.device_runtime r USING(workspace_id,device_id)
             WHERE d.workspace_id=$1 AND d.device_id=$2 AND ($3 OR d.owner_user_id=$4)",
        )
        .bind(scope.workspace_id)
        .bind(device)
        .bind(scope.role == iot_domain::workspace::WorkspaceRole::Admin)
        .bind(scope.user_id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        row.map(|row| {
            let presence_version = row.try_get("version").map_err(storage_error)?;
            if !(0..=9_007_199_254_740_991).contains(&presence_version) {
                return Err(ApplicationError::Unavailable);
            }
            Ok(DevicePresenceRead {
                lifecycle: row.try_get("lifecycle_status").map_err(storage_error)?,
                connectivity: row.try_get("connectivity").map_err(storage_error)?,
                last_seen: row.try_get("last_seen_at").map_err(storage_error)?,
                snapshot_time: row.try_get("snapshot_time").map_err(storage_error)?,
                presence_version,
                clock_status: None,
            })
        })
        .transpose()
    }

    async fn lock_fixture_command_clock(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> Result<bool, ApplicationError> {
        sqlx::query_scalar("SELECT command_lab.lock_admission_clock($1,$2)")
            .bind(workspace)
            .bind(device)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    async fn fixture_command_clock(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> Result<Option<(ClockPolicy, ClockEvidence)>, ApplicationError> {
        let evidence = sqlx::query("SELECT * FROM command_lab.read_admission_clock($1,$2)")
            .bind(workspace)
            .bind(device)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        evidence
            .map(|row| {
                let unsigned = |name| {
                    u64::try_from(row.try_get::<i64, _>(name).map_err(storage_error)?)
                        .map_err(|_| ApplicationError::Unavailable)
                };
                let issuer = row.try_get("issuer").map_err(storage_error)?;
                let policy = ClockPolicy {
                    issuer,
                    max_age_ms: unsigned("max_age_ms")?,
                    max_uncertainty_ms: unsigned("max_uncertainty_ms")?,
                };
                let observation = ClockEvidence {
                    issuer,
                    binding: ClockBinding {
                        workspace,
                        device,
                        boot: row.try_get("boot").map_err(storage_error)?,
                        credential: row.try_get("credential").map_err(storage_error)?,
                        credential_generation: row
                            .try_get("credential_generation")
                            .map_err(storage_error)?,
                        connection: row.try_get("connection").map_err(storage_error)?,
                        connection_generation: row
                            .try_get("connection_generation")
                            .map_err(storage_error)?,
                        fence_revision: row.try_get("fence_revision").map_err(storage_error)?,
                    },
                    observed_at_ms: row.try_get("observed_ms").map_err(storage_error)?,
                    device_utc_at_observation_ms: row
                        .try_get("device_utc_ms")
                        .map_err(storage_error)?,
                    device_monotonic_at_observation_ms: unsigned("device_monotonic_ms")?,
                    uncertainty_ms: unsigned("uncertainty_ms")?,
                };
                Ok((policy, observation))
            })
            .transpose()
    }

    async fn stage_fresh_command(
        &mut self,
        command: FreshCommand<'_>,
    ) -> Result<OriginalAdmission, CommandAdmissionError> {
        let (epoch, unresolved): (i64, Option<Uuid>) = sqlx::query_as(
            "SELECT manual_epoch,unresolved_command_id FROM public.actuator_states
             WHERE (workspace_id,device_id,stream_key)=($1,$2,$3) FOR UPDATE",
        )
        .bind(command.scope.workspace_id)
        .bind(command.device)
        .bind(command.stream)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?
        .ok_or(CommandAdmissionError::InvalidCapability)?;
        if unresolved.is_some() {
            return Err(CommandAdmissionError::Busy);
        }
        let occupied: Option<(Uuid, bool)> = sqlx::query_as(
            "SELECT command_id, origin_type='AUTOMATION' AND state='ADMITTED' AND dispatch_intent_at IS NULL
             FROM public.commands WHERE (workspace_id,device_id,stream_key)=($1,$2,$3)
               AND state IN ('ADMITTED','DISPATCHING','DISPATCHED','ACCEPTED')",
        ).bind(command.scope.workspace_id).bind(command.device).bind(command.stream)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let pending = match occupied {
            None => None,
            Some((pending, true)) => Some(pending),
            Some((_, false)) => return Err(CommandAdmissionError::Busy),
        };
        let result = self
            .stage_manual_command(&ManualCommandIntent {
                scope: command.scope,
                actor: command.principal,
                device: command.device,
                stream: command.stream,
                stream_type: command.stream_type,
                value: command.requested,
                key: command.key,
                manual_epoch: epoch.checked_add(1).ok_or(ApplicationError::Unavailable)?,
                correlation_id: Uuid::new_v4(),
                cancel_pending_command: pending,
            })
            .await;
        result.map_err(|error| match error {
            ApplicationError::Conflict => CommandAdmissionError::Busy,
            other => other.into(),
        })
    }

    /// Read the original Command and retention horizon of an actor-scoped admission.
    async fn command_replay(
        &mut self,
        scope: &WorkspaceAdmission,
        device: Uuid,
        route: &str,
        key_digest: &[u8; 32],
    ) -> Result<Option<CommandReplay>, ApplicationError> {
        let row = sqlx::query(
            "SELECT i.request_digest,i.expires_at,c.command_id,c.admitted_at,c.deadline_at
             FROM public.workspace_idempotency_records i
             LEFT JOIN public.commands c ON (c.workspace_id,c.command_id)=(i.workspace_id,i.command_id)
               AND c.device_id=$2 AND c.actor_user_id=i.user_id AND c.origin_type='MANUAL'
               AND c.admitted_at=i.admitted_at AND i.state='COMPLETED' AND i.response_status=202
             WHERE i.workspace_id=$1 AND i.user_id=$3 AND i.route_key=$4 AND i.key_digest=$5",
        )
        .bind(scope.workspace_id)
        .bind(device)
        .bind(scope.user_id)
        .bind(route)
        .bind(key_digest.as_slice())
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        row.map(|row| {
            let digest: Vec<u8> = row.try_get("request_digest").map_err(storage_error)?;
            Ok(CommandReplay {
                digest: digest
                    .try_into()
                    .map_err(|_| ApplicationError::Unavailable)?,
                replay_until: row.try_get("expires_at").map_err(storage_error)?,
                original: OriginalAdmission {
                    command: row.try_get("command_id").map_err(storage_error)?,
                    issued_at: row.try_get("admitted_at").map_err(storage_error)?,
                    expires_at: row.try_get("deadline_at").map_err(storage_error)?,
                },
            })
        })
        .transpose()
    }

    /// Evaluate presence separately from boot-scoped clock proof.
    async fn command_runtime(
        &mut self,
        scope: &WorkspaceAdmission,
        device: Uuid,
        active: bool,
    ) -> Result<AdmissionFacts, ApplicationError> {
        let row = sqlx::query_as::<_, (bool, bool, Option<chrono::DateTime<chrono::Utc>>)>(
            "SELECT maintenance <> 'NONE',presence_state='ONLINE',last_seen_at
             FROM public.device_runtime WHERE workspace_id=$1 AND device_id=$2",
        )
        .bind(scope.workspace_id)
        .bind(device)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let (maintenance, online, last_seen) = row.unwrap_or((false, false, None));
        Ok(AdmissionFacts {
            active,
            maintenance,
            online,
            last_seen_ms: last_seen.map(|at| at.timestamp_millis()),
            clock_synced: false,
            actuator_busy: false,
        })
    }
}
