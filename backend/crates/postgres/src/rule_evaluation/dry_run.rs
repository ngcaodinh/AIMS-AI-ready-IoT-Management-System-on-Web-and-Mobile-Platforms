//! Snapshot FEAT029: phiên đọc PostgreSQL không có quyền ghi hay queue dispatch.

use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::IdentityStore,
    rule_draft::{DraftContent, RuleWriteError},
    rule_dry_run::{DryRunInputMode, DryRunReadTransaction, DryRunSource, DryRunStore},
    rule_evaluation::RuleEvaluationFence,
};
use iot_domain::{
    identity::{ActorAccountSnapshot, SessionProof, SessionSnapshot},
    rule_condition::{Condition, ConditionSnapshot, StreamBinding},
    rule_schedule::CalendarProfile,
    workspace::{WorkspaceAdmission, WorkspaceRole, WorkspaceSnapshot},
};
use sqlx::{
    Row,
    types::{Json, JsonValue as Value},
};
use uuid::Uuid;

use super::snapshot::{
    Binding, DeviceEvidence, References, StreamEvidence, checked_refs, compile_group,
    presence_facts, read_devices, read_markers, read_stream_types,
};
use crate::{
    PgIdentityStore, PgUnitOfWork,
    identity::{parse_account_status, session_snapshot},
    rule_calendar,
    rule_draft::{RuleAction, RuleDraftDefinition, RuleGroup, RuleTrigger, validation},
    storage_error,
    workspace::parse_role,
};

pub struct DryRunFrame {
    pub conditions: Condition,
    pub condition_snapshot: ConditionSnapshot,
    pub calendar: Option<CalendarProfile>,
    pub trigger: PreviewTrigger,
    pub actions: Vec<PreviewAction>,
    pub stream_types: BTreeMap<StreamBinding, String>,
    pub sample_bindings: BTreeSet<StreamBinding>,
    pub devices: Vec<FrozenDevice>,
    pub measurements: Vec<FrozenMeasurement>,
    pub cooldown_seconds: u16,
    pub stop_on_failure: bool,
    pub deadline_seconds: u16,
    pub enabled: bool,
    pub published_at: Option<DateTime<Utc>>,
}

pub enum PreviewTrigger {
    Manual,
    Threshold {
        binding: StreamBinding,
        operator: String,
        value: Value,
        clear_operator: String,
        clear_value: Value,
        hold_seconds: u16,
    },
    Schedule {
        mode: String,
        timezone: String,
        local_time: String,
        date: Option<String>,
        weekdays: Option<Vec<u8>>,
    },
    Connectivity {
        device_id: Uuid,
        transition: String,
    },
}

pub enum PreviewAction {
    SetValue { device_id: Uuid, stream: String },
    Wait(u16),
    Notify,
}

pub struct FrozenDevice {
    pub device_id: Uuid,
    pub lifecycle: String,
    pub maintenance: Option<String>,
    pub connectivity: Option<String>,
    pub last_seen_at: Option<DateTime<Utc>>,
    pub presence_version: Option<i64>,
}

pub struct FrozenMeasurement {
    pub device_id: Uuid,
    pub stream: String,
    pub template_version_id: Uuid,
    pub marker_sequence: Option<i64>,
    pub eligible_sequence: Option<i64>,
    pub envelope_id: Option<Uuid>,
    pub point_index: Option<i32>,
    pub quality: Option<String>,
    pub clock_basis: Option<String>,
    pub observed_at: Option<DateTime<Utc>>,
    pub received_at: Option<DateTime<Utc>>,
    pub eligibility: Option<String>,
    pub value: Option<Value>,
    pub numeric_literal: Option<String>,
}

/// Bọc transaction vật lý để chỉ expose port đọc ở composition dry-run.
pub struct PgDryRunRead(PgUnitOfWork);

impl DryRunStore for PgIdentityStore {
    type Transaction = PgDryRunRead;

    /// Đặt read-only và repeatable read trước câu SELECT đầu để chụp scope và facts nguyên khối.
    async fn begin_dry_run(
        &self,
        maximum_db_time: Duration,
    ) -> Result<PgDryRunRead, ApplicationError> {
        let mut tx = self.begin().await?;
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .execute(&mut *tx.transaction)
            .await
            .map_err(storage_error)?;
        // SQL SET không hỗ trợ bind, chỉ nội suy số nguyên đã giới hạn; chưa lấy MVCC snapshot.
        let timeout_ms = maximum_db_time.as_millis().clamp(1, i32::MAX as u128);
        sqlx::query(&format!("SET LOCAL statement_timeout = {timeout_ms}"))
            .execute(&mut *tx.transaction)
            .await
            .map_err(storage_error)?;
        Ok(PgDryRunRead(tx))
    }
}

impl DryRunReadTransaction for PgDryRunRead {
    type Definition = DraftContent<RuleDraftDefinition>;
    type Frame = DryRunFrame;

    /// Lấy session và account active facts theo digest bind, không lấy password verifier.
    async fn read_session(
        &mut self,
        proof: &SessionProof,
    ) -> Result<(ActorAccountSnapshot, SessionSnapshot, DateTime<Utc>), ApplicationError> {
        let row = sqlx::query(
            "SELECT s.session_id,s.user_id,s.auth_context_id,s.client_type,s.limited,s.expires_at,
                    s.revoked_at,u.account_status,u.must_change_password,statement_timestamp() AS snapshot_at
             FROM sessions s JOIN users u ON u.user_id=s.user_id WHERE s.token_digest=$1",
        )
        .bind(proof.token_digest.as_slice()).fetch_optional(&mut *self.0.transaction)
        .await.map_err(storage_error)?.ok_or(ApplicationError::SessionInvalid)?;
        let account = ActorAccountSnapshot {
            user_id: row.try_get("user_id").map_err(storage_error)?,
            status: parse_account_status(row.try_get("account_status").map_err(storage_error)?)?,
            must_change_password: row.try_get("must_change_password").map_err(storage_error)?,
        };
        Ok((
            account,
            session_snapshot(&row)?,
            row.try_get("snapshot_at").map_err(storage_error)?,
        ))
    }

    /// Đọc grant hiện hành ghép bằng đủ composite key; grant cũ không mở quyền sau rejoin.
    async fn read_workspace(
        &mut self,
        workspace_id: Uuid,
        user_id: Uuid,
    ) -> Result<WorkspaceSnapshot, ApplicationError> {
        let row = sqlx::query(
            "SELECT w.status='ACTIVE' AS workspace_active,m.status='ACTIVE' AS membership_active,
                    g.revoked_at IS NULL AS grant_active,m.role,m.current_grant_generation,
                    w.authorization_version AS workspace_version,m.authorization_version AS membership_version
             FROM workspaces w JOIN memberships m USING(workspace_id)
             JOIN membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)=
                                         (m.workspace_id,m.user_id,m.current_grant_generation)
             WHERE w.workspace_id=$1 AND m.user_id=$2",
        )
        .bind(workspace_id).bind(user_id).fetch_optional(&mut *self.0.transaction)
        .await.map_err(storage_error)?.ok_or(ApplicationError::Forbidden)?;
        Ok(WorkspaceSnapshot {
            workspace_id,
            user_id,
            workspace_active: row.try_get("workspace_active").map_err(storage_error)?,
            membership_active: row.try_get("membership_active").map_err(storage_error)?,
            grant_active: row.try_get("grant_active").map_err(storage_error)?,
            role: parse_role(row.try_get("role").map_err(storage_error)?)?,
            grant_generation: row
                .try_get("current_grant_generation")
                .map_err(storage_error)?,
            workspace_authorization_version: row
                .try_get("workspace_version")
                .map_err(storage_error)?,
            membership_authorization_version: row
                .try_get("membership_version")
                .map_err(storage_error)?,
        })
    }

    /// Áp owner predicate ngay trong query trước khi so revision hoặc đọc published version.
    async fn read_owner_revision(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> Result<Option<i64>, ApplicationError> {
        sqlx::query_scalar(
            "SELECT revision FROM rules WHERE workspace_id=$1 AND owner_user_id=$2 AND rule_id=$3",
        )
        .bind(scope.workspace_id)
        .bind(scope.user_id)
        .bind(rule_id)
        .fetch_optional(&mut *self.0.transaction)
        .await
        .map_err(storage_error)
    }

    /// Authorize version và toàn bộ references trước khi đọc latest marker của bất kỳ stream nào.
    async fn read_frame(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
        source: DryRunSource<Self::Definition>,
        mode: DryRunInputMode,
        snapshot_at: DateTime<Utc>,
        simulated_at: DateTime<Utc>,
    ) -> Result<DryRunFrame, RuleWriteError> {
        let tx = &mut self.0;
        let (definition, references, pins, requested_pin, published_at) = match source {
            DryRunSource::Draft { definition, .. } => {
                let checked =
                    validation::validate(tx, scope, &definition.definition, Some(snapshot_at))
                        .await
                        .map_err(hide_binding)?;
                let mut pins = BTreeMap::new();
                let mut references = References::new();
                for pin in checked {
                    references.insert(
                        pin.path,
                        Binding {
                            device: pin.device_id,
                            stream: pin.stream,
                            kind: pin.kind,
                        },
                    );
                    pins.insert(pin.device_id, pin.template_version);
                }
                (definition.definition, references, pins, None, None)
            }
            DryRunSource::Published { version_id } => {
                let (definition, requested_pin, published_at) =
                    read_published(tx, scope, rule_id, version_id).await?;
                let (references, pins) = checked_refs(
                    tx,
                    scope.workspace_id,
                    version_id,
                    &definition.trigger,
                    &definition.conditions,
                )
                .await?;
                (
                    definition,
                    references,
                    pins,
                    Some(requested_pin),
                    Some(published_at),
                )
            }
        };
        let fence = RuleEvaluationFence {
            owner: scope.user_id,
            is_admin: scope.role == WorkspaceRole::Admin,
            current: true,
        };
        let devices = read_devices(tx, scope.workspace_id, &fence, &pins, false)
            .await
            .map_err(|error| match error {
                ApplicationError::Forbidden => ApplicationError::ResourceNotFound,
                other => other,
            })?;
        let stream_types = read_stream_types(tx, scope.workspace_id, &references, &pins).await?;
        let mut wanted = BTreeSet::new();
        let mut zones = BTreeSet::new();
        let conditions = compile_group(
            definition.conditions,
            &stream_types,
            &mut wanted,
            &mut zones,
        )?;
        if let RuleTrigger::Threshold {
            device_id, stream, ..
        } = &definition.trigger
        {
            wanted.insert(StreamBinding {
                device_id: *device_id,
                stream: stream.clone(),
            });
        }
        if let RuleTrigger::Schedule { timezone, .. } = &definition.trigger {
            zones.insert(timezone.clone());
        }
        let (calendar, local_times) = clock_facts(zones, requested_pin, simulated_at)?;
        let (measurements, evidence) = match mode {
            DryRunInputMode::LiveSnapshot => {
                read_markers(tx, scope.workspace_id, &pins, &wanted, snapshot_at).await?
            }
            DryRunInputMode::Samples => (BTreeMap::new(), Vec::new()),
        };
        let enabled = sqlx::query_scalar("SELECT lifecycle_status='ENABLED' FROM rules WHERE workspace_id=$1 AND owner_user_id=$2 AND rule_id=$3")
            .bind(scope.workspace_id).bind(scope.user_id).bind(rule_id)
            .fetch_one(&mut *tx.transaction).await.map_err(storage_error)?;
        Ok(DryRunFrame {
            conditions,
            condition_snapshot: ConditionSnapshot {
                evaluation_at: simulated_at,
                measurements,
                presence: presence_facts(&devices),
                local_times,
            },
            calendar,
            trigger: preview_trigger(definition.trigger),
            actions: definition.actions.into_iter().map(preview_action).collect(),
            stream_types,
            sample_bindings: wanted,
            devices: devices.into_iter().map(frozen_device).collect(),
            measurements: evidence.into_iter().map(frozen_measurement).collect(),
            cooldown_seconds: definition.policy.cooldown_seconds,
            stop_on_failure: definition.policy.on_failure == "STOP",
            deadline_seconds: definition.policy.execution_deadline_seconds,
            enabled,
            published_at,
        })
    }

    /// Nhả snapshot read-only trước khi trả facts, kể cả khi evaluator sau đó không chạy.
    async fn finish(self) -> Result<(), ApplicationError> {
        self.0.transaction.rollback().await.map_err(storage_error)
    }
}

type StoredPin = (Option<i32>, Option<String>, Option<String>);

/// Đọc definition đã publish của đúng Rule; không hydrate trường nội bộ từ action config.
async fn read_published(
    tx: &mut PgUnitOfWork,
    scope: &WorkspaceAdmission,
    rule_id: Uuid,
    version_id: Uuid,
) -> Result<(RuleDraftDefinition, StoredPin, DateTime<Utc>), ApplicationError> {
    // JOIN Rule giữ owner predicate theo workspace, kể cả khi versionId bị đoán được.
    let row = sqlx::query(
        "SELECT v.trigger_config||jsonb_build_object('type',v.trigger_type) AS trigger,
                v.condition_ast,v.schema_version,v.cooldown_seconds,v.priority,v.on_failure,
                v.calendar_policy_version,v.tzdb_version,v.tzdb_artifact_sha256,v.published_at,
                coalesce(a.actions,'[]'::jsonb) AS actions
         FROM rule_versions v JOIN rules r USING(workspace_id,rule_id)
         LEFT JOIN LATERAL (
            SELECT jsonb_agg(jsonb_build_object('id',action_definition_id,'type',action_type) ||
                CASE action_type WHEN 'WAIT' THEN jsonb_build_object('seconds',wait_seconds)
                    WHEN 'SET_VALUE' THEN jsonb_build_object('deviceId',target_device_id,'stream',target_stream_key,'value',target_value)
                    WHEN 'NOTIFY' THEN jsonb_build_object('message',notification_config->'message') END
                ORDER BY action_position) AS actions
            FROM rule_version_actions a WHERE (a.workspace_id,a.rule_version_id)=(v.workspace_id,v.rule_version_id)
         ) a ON true
         WHERE r.workspace_id=$1 AND r.owner_user_id=$2 AND r.rule_id=$3 AND v.rule_version_id=$4",
    )
    .bind(scope.workspace_id).bind(scope.user_id).bind(rule_id).bind(version_id)
    .fetch_optional(&mut *tx.transaction).await.map_err(storage_error)?
    .ok_or(ApplicationError::ResourceNotFound)?;
    let Json(trigger) = row
        .try_get::<Json<RuleTrigger>, _>("trigger")
        .map_err(storage_error)?;
    let Json(conditions) = row
        .try_get::<Json<RuleGroup>, _>("condition_ast")
        .map_err(storage_error)?;
    let Json(actions) = row
        .try_get::<Json<Vec<RuleAction>>, _>("actions")
        .map_err(storage_error)?;
    let schema_version = row.try_get("schema_version").map_err(storage_error)?;
    let cooldown: i32 = row.try_get("cooldown_seconds").map_err(storage_error)?;
    let policy = crate::rule_draft::RulePolicy {
        priority: row.try_get("priority").map_err(storage_error)?,
        cooldown_seconds: cooldown
            .try_into()
            .map_err(|_| ApplicationError::Unavailable)?,
        on_failure: row.try_get("on_failure").map_err(storage_error)?,
        execution_deadline_seconds: 900,
    };
    if schema_version != 1 || !(1..=5).contains(&actions.len()) {
        return Err(ApplicationError::Unavailable);
    }
    Ok((
        RuleDraftDefinition {
            schema_version,
            trigger,
            conditions,
            actions,
            policy,
        },
        (
            row.try_get("calendar_policy_version")
                .map_err(storage_error)?,
            row.try_get("tzdb_version").map_err(storage_error)?,
            row.try_get("tzdb_artifact_sha256").map_err(storage_error)?,
        ),
        row.try_get("published_at").map_err(storage_error)?,
    ))
}

/// Dùng profile hiện tại cho draft và đúng profile immutable cho published, cùng logical clock.
fn clock_facts(
    zones: BTreeSet<String>,
    stored: Option<StoredPin>,
    simulated_at: DateTime<Utc>,
) -> Result<
    (
        Option<CalendarProfile>,
        BTreeMap<String, chrono::NaiveDateTime>,
    ),
    ApplicationError,
> {
    if zones.is_empty() {
        return Ok((None, BTreeMap::new()));
    }
    let (calendar, profile) = rule_calendar::current().ok_or(ApplicationError::Unavailable)?;
    let calendar = match stored {
        None => calendar,
        Some((Some(policy), Some(version), Some(digest))) => {
            rule_calendar::pinned(policy, &version, &digest).ok_or(ApplicationError::Unavailable)?
        }
        _ => return Err(ApplicationError::Unavailable),
    };
    let local = zones
        .into_iter()
        .map(|zone| {
            let local = calendar
                .zone(&zone)
                .and_then(|mapped| mapped.to_local(simulated_at))
                .ok_or(ApplicationError::Unavailable)?;
            Ok((zone, local))
        })
        .collect::<Result<_, ApplicationError>>()?;
    Ok((Some(profile), local))
}

/// Giữ lỗi schema của draft, nhưng không tiết lộ thiết bị/stream đã bị thu hồi hoặc ngoài scope.
fn hide_binding(error: RuleWriteError) -> RuleWriteError {
    match error {
        RuleWriteError::Candidate {
            reason: "BINDING_UNAVAILABLE",
            ..
        } => ApplicationError::ResourceNotFound.into(),
        error => error,
    }
}

/// Chuyển trigger typed thành input evaluator; không chuyển ID của audit hoặc receipt runtime.
fn preview_trigger(trigger: RuleTrigger) -> PreviewTrigger {
    match trigger {
        RuleTrigger::Manual {} => PreviewTrigger::Manual,
        RuleTrigger::Threshold {
            device_id,
            stream,
            operator,
            value,
            clear_operator,
            clear_value,
            hold_seconds,
        } => PreviewTrigger::Threshold {
            binding: StreamBinding { device_id, stream },
            operator,
            value,
            clear_operator,
            clear_value,
            hold_seconds,
        },
        RuleTrigger::Schedule {
            mode,
            timezone,
            local_time,
            date,
            weekdays,
        } => PreviewTrigger::Schedule {
            mode,
            timezone,
            local_time,
            date,
            weekdays,
        },
        RuleTrigger::Connectivity {
            device_id,
            transition,
        } => PreviewTrigger::Connectivity {
            device_id,
            transition,
        },
    }
}

/// Chỉ chuyển thông tin action cần dự báo, không chuyển message hoặc giá trị lệnh ra timeline.
fn preview_action(action: RuleAction) -> PreviewAction {
    match action {
        RuleAction::SetValue {
            device_id, stream, ..
        } => PreviewAction::SetValue { device_id, stream },
        RuleAction::Wait { seconds, .. } => PreviewAction::Wait(seconds),
        RuleAction::Notify { .. } => PreviewAction::Notify,
    }
}

/// Giữ các facts Device đã authorize cho presence và target guard trong cùng snapshot.
fn frozen_device(device: DeviceEvidence) -> FrozenDevice {
    FrozenDevice {
        device_id: device.device_id,
        lifecycle: device.lifecycle,
        maintenance: device.maintenance,
        connectivity: device.connectivity,
        last_seen_at: device.last_seen_at,
        presence_version: device.presence_version,
    }
}

/// Giữ origin thật và exact decimal để hash khi raw row vẫn còn; không suy origin từ point UUID.
fn frozen_measurement(point: StreamEvidence) -> FrozenMeasurement {
    FrozenMeasurement {
        device_id: point.device_id,
        stream: point.stream,
        template_version_id: point.template_version_id,
        marker_sequence: point.marker_sequence,
        eligible_sequence: point.eligible_sequence,
        envelope_id: point.envelope_id,
        point_index: point.point_index,
        quality: point.quality,
        clock_basis: point.time_basis,
        observed_at: point.observed_at,
        received_at: point.received_at,
        eligibility: point.eligibility,
        value: point.value,
        numeric_literal: point.numeric_literal,
    }
}
