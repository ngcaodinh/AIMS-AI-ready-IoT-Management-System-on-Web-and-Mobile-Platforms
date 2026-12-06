//! Snapshot 024 từ immutable version, latest marker 013 và presence 009.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, NaiveDateTime, NaiveTime, TimeDelta, Utc, Weekday};
use iot_application::{
    error::ApplicationError,
    rule_evaluation::{
        RuleEvaluationFence, RuleEvaluationFrame, RuleEvaluationTransaction, RuleTriggerIntake,
    },
};
use iot_domain::{
    rule_condition::{
        Condition, ConditionSnapshot, Connectivity, EnumValue, Equality, ExpectedConnectivity,
        Measurement, NumericOperator, Presence, SampleValue, StreamBinding, ValuePredicate,
    },
    rule_connectivity::ConnectivityFence,
    template_value::DecimalLiteral,
};
use serde::Serialize;
use sqlx::{
    Row,
    types::{Json, JsonValue as Value},
};
use uuid::Uuid;

use crate::{
    PgUnitOfWork,
    rule_draft::{ConditionLeaf, GroupOperator, RuleCondition, RuleGroup, RuleTrigger},
    storage_error,
};

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Evidence {
    workspace_id: Uuid,
    rule_version_id: Uuid,
    stable_trigger_id: String,
    inputs: Inputs,
    clock_context: ClockContext,
}

impl Evidence {
    /// Xác nhận Device nguồn đang ACTIVE trong snapshot đã giữ các binding lock.
    pub(crate) fn source_active(&self, id: Uuid) -> bool {
        self.inputs
            .devices
            .iter()
            .any(|device| device.device_id == id && device.lifecycle == "ACTIVE")
    }
    /// Chiếu Device trong snapshot đã khóa thành guard 027; thiếu runtime hoặc Device inactive thì chặn.
    pub(crate) fn connectivity_fence(&self, device_id: Uuid) -> Option<ConnectivityFence> {
        let device = self
            .inputs
            .devices
            .iter()
            .find(|device| device.device_id == device_id)?;
        if device.lifecycle != "ACTIVE" {
            return None;
        }
        Some(ConnectivityFence {
            workspace_id: self.workspace_id,
            device_id,
            current: match device.connectivity.as_deref()? {
                "ONLINE" => Connectivity::Online,
                "OFFLINE" => Connectivity::Offline,
                _ => Connectivity::Unknown,
            },
            planned_maintenance: device.maintenance.as_deref()? != "NONE",
            presence_version: device.presence_version?,
        })
    }
}

#[derive(Serialize)]
struct Inputs {
    streams: Vec<StreamEvidence>,
    devices: Vec<DeviceEvidence>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ClockContext {
    evaluation_at: DateTime<Utc>,
    local_times: BTreeMap<String, NaiveDateTime>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct StreamEvidence {
    pub(super) device_id: Uuid,
    pub(super) stream: String,
    pub(super) template_version_id: Uuid,
    pub(super) marker_sequence: Option<i64>,
    point_id: Option<Uuid>,
    pub(super) quality: Option<String>,
    pub(super) time_basis: Option<String>,
    pub(super) observed_at: Option<DateTime<Utc>>,
    pub(super) received_at: Option<DateTime<Utc>>,
    pub(super) eligibility: Option<String>,
    pub(super) value: Option<Value>,
    // Provenance riêng cho dry-run v1; không sửa shape evidence runtime đã lưu.
    #[serde(skip)]
    pub(super) envelope_id: Option<Uuid>,
    #[serde(skip)]
    pub(super) point_index: Option<i32>,
    #[serde(skip)]
    pub(super) eligible_sequence: Option<i64>,
    #[serde(skip)]
    pub(super) numeric_literal: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DeviceEvidence {
    pub(super) device_id: Uuid,
    template_version_id: Uuid,
    pub(super) lifecycle: String,
    pub(super) maintenance: Option<String>,
    pub(super) connectivity: Option<String>,
    pub(super) last_seen_at: Option<DateTime<Utc>>,
    pub(super) presence_version: Option<i64>,
}

#[derive(PartialEq, Eq)]
pub(super) struct Binding {
    pub(super) device: Uuid,
    pub(super) stream: Option<String>,
    pub(super) kind: &'static str,
}

pub(super) type References = BTreeMap<String, Binding>;
pub(super) type StreamTypes = BTreeMap<StreamBinding, String>;
type VersionDefinition = (
    Json<RuleTrigger>,
    Json<RuleGroup>,
    Option<i32>,
    Option<String>,
    Option<String>,
);

/// Ghép snapshot dưới khóa; provenance và giá trị dùng chung một lượt đọc latest.
pub(super) async fn read_frame(
    tx: &mut PgUnitOfWork,
    intake: &RuleTriggerIntake,
    fence: &RuleEvaluationFence,
) -> Result<RuleEvaluationFrame<Evidence>, ApplicationError> {
    // Chỉ đọc đúng immutable version đã pin; trigger_config bị buộc tag theo cột schema.
    let (Json(trigger), Json(group), policy, tzdb, artifact) =
        sqlx::query_as::<_, VersionDefinition>(
            "SELECT trigger_config||jsonb_build_object('type',trigger_type),condition_ast,
                calendar_policy_version,tzdb_version,tzdb_artifact_sha256
         FROM rule_versions WHERE workspace_id=$1 AND rule_id=$2 AND rule_version_id=$3",
        )
        .bind(intake.workspace_id)
        .bind(intake.rule_id)
        .bind(intake.rule_version_id)
        .fetch_one(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
    let (references, pins) = checked_refs(
        tx,
        intake.workspace_id,
        intake.rule_version_id,
        &trigger,
        &group,
    )
    .await?;
    let devices = read_devices(tx, intake.workspace_id, fence, &pins, true).await?;
    let stream_types = read_stream_types(tx, intake.workspace_id, &references, &pins).await?;
    let mut wanted = BTreeSet::new();
    let mut zones = BTreeSet::new();
    let conditions = compile_group(group, &stream_types, &mut wanted, &mut zones)?;
    let evaluation_at = tx.evaluation_now().await?;
    let (measurements, streams) =
        read_markers(tx, intake.workspace_id, &pins, &wanted, evaluation_at).await?;
    let mut local_times = BTreeMap::new();
    if !zones.is_empty() || matches!(trigger, RuleTrigger::Schedule { .. }) {
        // Version lịch sử chưa có pin không được dùng dữ liệu timezone hiện tại để replay.
        let calendar = match (policy, tzdb.as_deref(), artifact.as_deref()) {
            (Some(policy), Some(version), Some(sha256)) => {
                crate::rule_calendar::pinned(policy, version, sha256)
            }
            _ => None,
        }
        .ok_or(ApplicationError::Unavailable)?;
        for zone in zones {
            let local = calendar
                .zone(&zone)
                .and_then(|mapped| mapped.to_local(evaluation_at))
                .ok_or(ApplicationError::Unavailable)?;
            local_times.insert(zone, local);
        }
    }
    let presence = presence_facts(&devices);
    Ok(RuleEvaluationFrame {
        conditions,
        snapshot: ConditionSnapshot {
            evaluation_at,
            measurements,
            presence,
            local_times: local_times.clone(),
        },
        evidence: Evidence {
            workspace_id: intake.workspace_id,
            rule_version_id: intake.rule_version_id,
            stable_trigger_id: intake.stable_trigger_id.clone(),
            inputs: Inputs { streams, devices },
            clock_context: ClockContext {
                evaluation_at,
                local_times,
            },
        },
    })
}

/// Chiếu dữ liệu presence của cùng snapshot theo quy tắc evaluator dùng chung.
pub(super) fn presence_facts(devices: &[DeviceEvidence]) -> BTreeMap<Uuid, Presence> {
    devices
        .iter()
        .filter_map(|device| {
            device.connectivity.as_ref().map(|state| {
                let connectivity = match state.as_str() {
                    "ONLINE" => Connectivity::Online,
                    "OFFLINE" => Connectivity::Offline,
                    _ => Connectivity::Unknown,
                };
                (
                    device.device_id,
                    Presence {
                        connectivity,
                        last_seen: device.last_seen_at,
                        trusted: true,
                    },
                )
            })
        })
        .collect()
}

/// So binding path từ AST/action/trigger với reference đã pin; OR TRUE không che binding bị thiếu.
pub(super) async fn checked_refs(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    version_id: Uuid,
    trigger: &RuleTrigger,
    group: &RuleGroup,
) -> Result<(References, BTreeMap<Uuid, Uuid>), ApplicationError> {
    let mut expected = References::new();
    let trigger_binding = match trigger {
        RuleTrigger::Threshold {
            device_id, stream, ..
        } => Some((*device_id, Some(stream.clone()))),
        RuleTrigger::Connectivity { device_id, .. } => Some((*device_id, None)),
        RuleTrigger::Manual {} | RuleTrigger::Schedule { .. } => None,
    };
    if let Some((device, stream)) = trigger_binding {
        expected.insert(
            "/trigger".into(),
            Binding {
                device,
                stream,
                kind: "TRIGGER",
            },
        );
    }
    collect_refs(group, "/conditions", 1, &mut 0, &mut expected)?;
    // Các action không tham gia IF vẫn phải chứng minh quyền của owner ở cùng decision.
    let actions=sqlx::query_as::<_,(i32,Uuid,Uuid,String)>(
        "SELECT action_position,target_device_id,target_template_version_id,target_stream_key
         FROM rule_version_actions WHERE workspace_id=$1 AND rule_version_id=$2 AND action_type='SET_VALUE'")
        .bind(workspace).bind(version_id)
        .fetch_all(&mut *tx.transaction).await.map_err(storage_error)?;
    let mut action_pins = BTreeMap::new();
    for (position, device, version, stream) in actions {
        let path = format!("/actions/{position}");
        action_pins.insert(path.clone(), version);
        expected.insert(
            path,
            Binding {
                device,
                stream: Some(stream),
                kind: "ACTION",
            },
        );
    }
    let mut unmatched = expected.keys().cloned().collect::<BTreeSet<_>>();
    let mut pins = BTreeMap::new();
    let stored = sqlx::query_as::<_, (String, String, Uuid, Uuid, Option<String>)>(
        "SELECT reference_path,reference_kind,device_id,template_version_id,stream_key
         FROM rule_version_references WHERE workspace_id=$1 AND rule_version_id=$2",
    )
    .bind(workspace)
    .bind(version_id)
    .fetch_all(&mut *tx.transaction)
    .await
    .map_err(storage_error)?;
    for (path, kind, device, version, stream) in stored {
        let trusted = expected.get(&path).ok_or(ApplicationError::Unavailable)?;
        if !unmatched.remove(&path)
            || trusted.device != device
            || trusted.kind != kind
            || trusted.stream != stream
            || action_pins.get(&path).is_some_and(|pin| *pin != version)
            || pins
                .insert(device, version)
                .is_some_and(|prior| prior != version)
        {
            return Err(ApplicationError::Unavailable);
        }
    }
    if !unmatched.is_empty() || pins.len() > 5 {
        return Err(ApplicationError::Unavailable);
    }
    Ok((expected, pins))
}

/// Kiểm độ sâu và số lá khi lấy path binding, trước khóa và truy cập telemetry.
fn collect_refs(
    group: &RuleGroup,
    path: &str,
    depth: u8,
    leaves: &mut u8,
    refs: &mut References,
) -> Result<(), ApplicationError> {
    if depth > 2
        || (group.children.is_empty() && !(depth == 1 && matches!(group.op, GroupOperator::And)))
    {
        return Err(ApplicationError::Unavailable);
    }
    for (index, child) in group.children.iter().enumerate() {
        let path = format!("{path}/children/{index}");
        match child {
            RuleCondition::Group(group) => collect_refs(group, &path, depth + 1, leaves, refs)?,
            RuleCondition::Leaf(leaf) => {
                *leaves += 1;
                if *leaves > 8 {
                    return Err(ApplicationError::Unavailable);
                }
                let (device, stream) = match leaf {
                    ConditionLeaf::Value {
                        device_id, stream, ..
                    } => (*device_id, Some(stream.clone())),
                    ConditionLeaf::DeviceState { device_id, .. } => (*device_id, None),
                    ConditionLeaf::TimeWindow { .. } => continue,
                };
                refs.insert(
                    path,
                    Binding {
                        device,
                        stream,
                        kind: "CONDITION",
                    },
                );
            }
        }
    }
    Ok(())
}

/// Đọc Device theo UUID; mutation giữ khóa còn dry-run dựa vào read-only snapshot.
pub(super) async fn read_devices(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    fence: &RuleEvaluationFence,
    pins: &BTreeMap<Uuid, Uuid>,
    lock: bool,
) -> Result<Vec<DeviceEvidence>, ApplicationError> {
    let mut devices = Vec::with_capacity(pins.len());
    for (&device, &pin) in pins {
        // Device ARCHIVED/mất quyền bị từ chối trước khi đọc mẫu của bất kỳ Device nào.
        const DEVICE_SQL: &str = "SELECT lifecycle_status FROM devices WHERE workspace_id=$1 AND device_id=$2
             AND template_version_id=$3 AND lifecycle_status<>'ARCHIVED' AND (owner_user_id=$4 OR $5)";
        const RUNTIME_SQL: &str =
            "SELECT maintenance,presence_state,last_seen_at FROM device_runtime
             WHERE workspace_id=$1 AND device_id=$2";
        let fence_sql = if lock { " FOR SHARE" } else { "" };
        let lifecycle = sqlx::query_scalar(&format!("{DEVICE_SQL}{fence_sql}"))
            .bind(workspace)
            .bind(device)
            .bind(pin)
            .bind(fence.owner)
            .bind(fence.is_admin)
            .fetch_optional(&mut *tx.transaction)
            .await
            .map_err(storage_error)?
            .ok_or(ApplicationError::Forbidden)?;
        let runtime = sqlx::query_as::<_, (String, String, Option<DateTime<Utc>>)>(&format!(
            "{RUNTIME_SQL}{fence_sql}"
        ))
        .bind(workspace)
        .bind(device)
        .fetch_optional(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        let (maintenance, connectivity, last_seen_at) =
            runtime.map_or((None, None, None), |(m, c, t)| (Some(m), Some(c), t));
        let presence_version=sqlx::query_scalar(
            "SELECT max(transition_sequence) FROM connectivity_transitions WHERE workspace_id=$1 AND device_id=$2")
            .bind(workspace).bind(device).fetch_one(&mut *tx.transaction).await.map_err(storage_error)?;
        devices.push(DeviceEvidence {
            device_id: device,
            template_version_id: pin,
            lifecycle,
            maintenance,
            connectivity,
            last_seen_at,
            presence_version,
        });
    }
    Ok(devices)
}

/// Kiểm hướng capability từ immutable template pin cho mọi binding có stream.
pub(super) async fn read_stream_types(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    refs: &References,
    pins: &BTreeMap<Uuid, Uuid>,
) -> Result<StreamTypes, ApplicationError> {
    let mut types = StreamTypes::new();
    for binding in refs.values() {
        let Some(stream) = binding.stream.as_ref() else {
            continue;
        };
        let pin = pins[&binding.device];
        // Truy vấn theo composite scope, không đọc safe_value hay metadata khác.
        let control = binding.kind == "ACTION";
        let kind=sqlx::query_scalar(
            "SELECT d.data_type FROM datastream_definitions d WHERE d.workspace_id=$1 AND d.template_version_id=$2
             AND d.stream_key=$3 AND (NOT $4 AND d.direction<>'WRITE' OR $4 AND d.direction<>'READ' AND EXISTS(
                SELECT 1 FROM datastream_capabilities c
                WHERE (c.workspace_id,c.template_version_id,c.stream_key)=(d.workspace_id,d.template_version_id,d.stream_key)
                  AND c.command_type='SET_VALUE'
             ))")
            .bind(workspace).bind(pin).bind(stream).bind(control).fetch_optional(&mut *tx.transaction)
            .await.map_err(storage_error)?.ok_or(ApplicationError::Unavailable)?;
        types.insert(
            StreamBinding {
                device_id: binding.device,
                stream: stream.clone(),
            },
            kind,
        );
    }
    Ok(types)
}

/// Đổi AST typed đã pin sang evaluator thuần, đồng thời dedupe các input keys.
pub(super) fn compile_group(
    group: RuleGroup,
    types: &StreamTypes,
    wanted: &mut BTreeSet<StreamBinding>,
    zones: &mut BTreeSet<String>,
) -> Result<Condition, ApplicationError> {
    let children = group
        .children
        .into_iter()
        .map(|child| match child {
            RuleCondition::Group(group) => compile_group(group, types, wanted, zones),
            RuleCondition::Leaf(ConditionLeaf::Value {
                device_id,
                stream,
                operator,
                value,
            }) => {
                let binding = StreamBinding { device_id, stream };
                let kind = types.get(&binding).ok_or(ApplicationError::Unavailable)?;
                let predicate = compile_predicate(kind, &operator, &value)?;
                wanted.insert(binding.clone());
                Ok(Condition::Value(binding, predicate))
            }
            RuleCondition::Leaf(ConditionLeaf::DeviceState {
                device_id,
                operator,
                value,
            }) => {
                let expected = match value.as_str() {
                    "ONLINE" => ExpectedConnectivity::Online,
                    "OFFLINE" => ExpectedConnectivity::Offline,
                    _ => return Err(ApplicationError::Unavailable),
                };
                Ok(Condition::DeviceState(
                    device_id,
                    equality(&operator)?,
                    expected,
                ))
            }
            RuleCondition::Leaf(ConditionLeaf::TimeWindow {
                timezone,
                start,
                end,
                weekdays,
            }) => {
                let parse = |text: &str| {
                    NaiveTime::parse_from_str(text, "%H:%M")
                        .map_err(|_| ApplicationError::Unavailable)
                };
                let days = weekdays
                    .into_iter()
                    .map(weekday)
                    .collect::<Result<Vec<_>, _>>()?;
                zones.insert(timezone.clone());
                Ok(Condition::TimeWindow {
                    timezone,
                    start: parse(&start)?,
                    end: parse(&end)?,
                    weekdays: days,
                })
            }
        })
        .collect::<Result<_, ApplicationError>>()?;
    Ok(match group.op {
        GroupOperator::And => Condition::And(children),
        GroupOperator::Or => Condition::Or(children),
    })
}

/// Dùng weekday wire Sunday=0, không ngầm nhận 7 hoặc ngày của timezone máy.
fn weekday(day: u8) -> Result<Weekday, ApplicationError> {
    [
        Weekday::Sun,
        Weekday::Mon,
        Weekday::Tue,
        Weekday::Wed,
        Weekday::Thu,
        Weekday::Fri,
        Weekday::Sat,
    ]
    .get(usize::from(day))
    .copied()
    .ok_or(ApplicationError::Unavailable)
}

/// Ánh xạ EQ/NE từ immutable document; lỗi kiểu là integrity failure.
fn equality(operator: &str) -> Result<Equality, ApplicationError> {
    match operator {
        "EQ" => Ok(Equality::Eq),
        "NE" => Ok(Equality::Ne),
        _ => Err(ApplicationError::Unavailable),
    }
}

/// Chọn phép so sánh typed theo cột datatype đã pin, không suy kiểu enum từ JSON number.
pub fn compile_predicate(
    kind: &str,
    operator: &str,
    value: &Value,
) -> Result<ValuePredicate, ApplicationError> {
    Ok(match parse_value(kind, value)? {
        SampleValue::Boolean(value) => ValuePredicate::Boolean(equality(operator)?, value),
        SampleValue::Enum(value) => ValuePredicate::Enum(equality(operator)?, value),
        SampleValue::Number(value) => {
            let operator = match operator {
                "EQ" => NumericOperator::Eq,
                "NE" => NumericOperator::Ne,
                "GT" => NumericOperator::Gt,
                "GTE" => NumericOperator::Gte,
                "LT" => NumericOperator::Lt,
                "LTE" => NumericOperator::Lte,
                _ => return Err(ApplicationError::Unavailable),
            };
            ValuePredicate::Number(operator, value)
        }
    })
}

/// Giữ typed scalar; không cast boolean/string/null để qua predicate.
pub(crate) fn parse_value(kind: &str, value: &Value) -> Result<SampleValue, ApplicationError> {
    let number = |value: &sqlx::types::JsonValue| {
        value
            .as_number()
            .and_then(|number| DecimalLiteral::new(&number.to_string()))
            .ok_or(ApplicationError::Unavailable)
    };
    match kind {
        "NUMBER" => number(value).map(SampleValue::Number),
        "BOOLEAN" => value
            .as_bool()
            .map(SampleValue::Boolean)
            .ok_or(ApplicationError::Unavailable),
        "ENUM" => {
            if let Some(text) = value.as_str() {
                Ok(SampleValue::Enum(EnumValue::Text(text.to_owned())))
            } else {
                number(value).map(|number| SampleValue::Enum(EnumValue::Number(number)))
            }
        }
        _ => Err(ApplicationError::Unavailable),
    }
}

/// Đọc tất cả latest markers trong một statement; raw purge không làm trộn hai lượt đọc.
pub(super) async fn read_markers(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    pins: &BTreeMap<Uuid, Uuid>,
    wanted: &BTreeSet<StreamBinding>,
    evaluation_at: DateTime<Utc>,
) -> Result<(BTreeMap<StreamBinding, Measurement>, Vec<StreamEvidence>), ApplicationError> {
    let device_ids: Vec<_> = wanted.iter().map(|binding| binding.device_id).collect();
    let streams: Vec<_> = wanted
        .iter()
        .map(|binding| binding.stream.as_str())
        .collect();
    // Không join rule_value của marker cũ; NULL/SERVER_TIME mới phải che mẫu GOOD trước đó.
    let rows=sqlx::query(
        "SELECT k.device_id,k.stream,l.template_version_id,l.latest_marker_sequence,l.rule_eligible_marker_sequence,
                l.latest_received_at,l.eligibility_reason,e.observed_at,e.received_at,e.time_basis,p.quality,p.value_type,
                p.envelope_id,p.point_index,p.numeric_value::text AS numeric_literal,
                coalesce(to_jsonb(p.numeric_value),to_jsonb(p.boolean_value),to_jsonb(p.text_value)) AS point_value,
                encode(substring(sha256(uuid_send(p.envelope_id)||int4send(p.point_index)) from 1 for 16),'hex')::uuid AS point_id
         FROM unnest($2::uuid[],$3::text[]) AS k(device_id,stream)
         LEFT JOIN device_latest_values l
           ON (l.workspace_id,l.device_id,l.stream_key)=($1,k.device_id,k.stream)
         LEFT JOIN telemetry_envelopes e
           ON (e.workspace_id,e.device_id,e.ingestion_sequence)=(l.workspace_id,l.device_id,l.latest_marker_sequence)
         LEFT JOIN telemetry_points p
           ON (p.workspace_id,p.device_id,p.envelope_id,p.stream_key)=(e.workspace_id,e.device_id,e.envelope_id,l.stream_key)
         ORDER BY k.device_id,k.stream")
        .bind(workspace).bind(device_ids).bind(streams)
        .fetch_all(&mut *tx.transaction).await.map_err(storage_error)?;
    let mut measurements = BTreeMap::new();
    let mut evidence = Vec::with_capacity(rows.len());
    for row in rows {
        let device_id = row.try_get("device_id").map_err(storage_error)?;
        let stream: String = row.try_get("stream").map_err(storage_error)?;
        let pin = pins[&device_id];
        let stored_pin: Option<Uuid> = row.try_get("template_version_id").map_err(storage_error)?;
        if stored_pin.is_some_and(|stored| stored != pin) {
            return Err(ApplicationError::Unavailable);
        }
        let marker_sequence = row
            .try_get("latest_marker_sequence")
            .map_err(storage_error)?;
        let point_id = row.try_get("point_id").map_err(storage_error)?;
        let retained_received_at: Option<DateTime<Utc>> =
            row.try_get("received_at").map_err(storage_error)?;
        let latest_received_at: Option<DateTime<Utc>> =
            row.try_get("latest_received_at").map_err(storage_error)?;
        let value: Option<Json<Value>> = row.try_get("point_value").map_err(storage_error)?;
        let stream_evidence = StreamEvidence {
            device_id,
            stream: stream.clone(),
            template_version_id: pin,
            marker_sequence,
            point_id,
            quality: row.try_get("quality").map_err(storage_error)?,
            time_basis: row.try_get("time_basis").map_err(storage_error)?,
            observed_at: row.try_get("observed_at").map_err(storage_error)?,
            received_at: retained_received_at.or(latest_received_at),
            eligibility: row.try_get("eligibility_reason").map_err(storage_error)?,
            value: value.map(|value| value.0),
            envelope_id: row.try_get("envelope_id").map_err(storage_error)?,
            point_index: row.try_get("point_index").map_err(storage_error)?,
            eligible_sequence: row
                .try_get("rule_eligible_marker_sequence")
                .map_err(storage_error)?,
            numeric_literal: row.try_get("numeric_literal").map_err(storage_error)?,
        };
        let kind: Option<String> = row.try_get("value_type").map_err(storage_error)?;
        if let Some(measurement) = measurement(&stream_evidence, kind.as_deref(), evaluation_at)? {
            let binding = StreamBinding { device_id, stream };
            if measurements.insert(binding, measurement).is_some() {
                return Err(ApplicationError::Unavailable);
            }
        }
        evidence.push(stream_evidence);
    }
    if evidence.len() != wanted.len() {
        return Err(ApplicationError::Unavailable);
    }
    Ok((measurements, evidence))
}

/// Phân loại marker giữ nguyên lý do; raw đã purge lâu không được phục hồi thành GOOD.
fn measurement(
    evidence: &StreamEvidence,
    kind: Option<&str>,
    evaluation_at: DateTime<Utc>,
) -> Result<Option<Measurement>, ApplicationError> {
    if evidence.marker_sequence.is_none() {
        return Ok(None);
    }
    if evidence.point_id.is_none() {
        // Retention hợp lệ chỉ xóa dữ liệu đã hết cửa sổ; marker gần đây thiếu point là lỗi integrity.
        return if evidence
            .received_at
            .is_some_and(|at| evaluation_at - at > TimeDelta::seconds(15))
        {
            Ok(Some(Measurement::NotRuleEligible))
        } else {
            Err(ApplicationError::Unavailable)
        };
    }
    Ok(Some(
        match (evidence.quality.as_deref(), evidence.time_basis.as_deref()) {
            (Some("NULL"), _) => Measurement::Null,
            (Some("SERVER_TIME"), _) | (_, Some("SERVER")) => Measurement::ClockUnsynced,
            (Some("GOOD"), Some("DEVICE"))
                if evidence.eligibility.as_deref() != Some("ELIGIBLE") =>
            {
                Measurement::NotRuleEligible
            }
            (Some("GOOD"), Some("DEVICE"))
                if evidence.eligible_sequence == evidence.marker_sequence =>
            {
                Measurement::Good {
                    value: marker_value(evidence, kind.ok_or(ApplicationError::Unavailable)?)?,
                    observed_at: evidence.observed_at.ok_or(ApplicationError::Unavailable)?,
                    received_at: evidence.received_at.ok_or(ApplicationError::Unavailable)?,
                }
            }
            _ => return Err(ApplicationError::Unavailable),
        },
    ))
}

/// Đọc số chính xác từ NUMERIC text trước khi JSON chuyển qua f64.
fn marker_value(evidence: &StreamEvidence, kind: &str) -> Result<SampleValue, ApplicationError> {
    if let Some(literal) = evidence.numeric_literal.as_deref() {
        let decimal = DecimalLiteral::new(literal).ok_or(ApplicationError::Unavailable)?;
        return match kind {
            "NUMBER" => Ok(SampleValue::Number(decimal)),
            "ENUM" => Ok(SampleValue::Enum(EnumValue::Number(decimal))),
            _ => Err(ApplicationError::Unavailable),
        };
    }
    parse_value(
        kind,
        evidence
            .value
            .as_ref()
            .ok_or(ApplicationError::Unavailable)?,
    )
}
