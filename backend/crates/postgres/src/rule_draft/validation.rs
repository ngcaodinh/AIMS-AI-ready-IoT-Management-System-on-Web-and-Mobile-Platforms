//! Kiểm toàn bộ candidate và bind profile từ template version bất biến.

use std::{
    cmp::Ordering,
    collections::{BTreeMap, BTreeSet},
};

use chrono::{NaiveDate, NaiveDateTime, NaiveTime};
pub(super) use iot_application::rule_draft::RulePublicationPin as PinnedReference;
use iot_application::rule_draft::RuleWriteError;
use iot_domain::{
    preferences::DisplayTimezone,
    template::valid_stream_key,
    template_value::DecimalLiteral,
    workspace::{WorkspaceAdmission, WorkspaceRole},
};
use sqlx::{
    Row,
    types::{Json, JsonValue as Value},
};
use uuid::Uuid;

use super::{
    ConditionLeaf, GroupOperator, PgUnitOfWork, RuleAction, RuleCondition, RuleDraftDefinition,
    RuleGroup, RuleTrigger, storage_error,
};

struct Reference<'a> {
    path: String,
    device: Uuid,
    stream: Option<&'a str>,
    kind: &'static str,
    check: ValueCheck<'a>,
}

enum ValueCheck<'a> {
    DeviceOnly,
    Predicate(&'a str, &'a Value),
    Threshold([(&'a str, &'a Value); 2]),
    Command(&'a Value),
}

struct StreamProfile {
    kind: String,
    direction: String,
    min: Option<f64>,
    max: Option<f64>,
    members: Vec<Value>,
    command: bool,
}

/// Trả lỗi field hữu hạn, không echo giá trị hay nhận diện Device từ DB.
fn field(path: impl Into<String>, code: &'static str, reason: &'static str) -> RuleWriteError {
    RuleWriteError::Candidate {
        path: path.into(),
        code,
        reason,
    }
}

/// Phủ cùng một kết quả cho Device/stream thiếu, mất quyền hoặc thuộc workspace khác.
fn unavailable(path: &str) -> RuleWriteError {
    field(path, "RULE_BINDING_INVALID", "BINDING_UNAVAILABLE")
}

/// Kiểm candidate và khóa tối đa năm Device theo UUID; không hydrate binding từ tenant khác.
pub(super) async fn validate(
    tx: &mut PgUnitOfWork,
    scope: &WorkspaceAdmission,
    definition: &RuleDraftDefinition,
) -> Result<Vec<PinnedReference>, RuleWriteError> {
    let mut refs = Vec::new();
    let mut times = BTreeSet::new();
    let once = collect_trigger(&definition.trigger, &mut refs, &mut times)?;
    collect_conditions(
        &definition.conditions,
        "/conditions",
        1,
        &mut 0,
        &mut refs,
        &mut times,
    )?;
    collect_actions(&definition.actions, &mut refs)?;
    if definition.schema_version != 1
        || !(10..=3600).contains(&definition.policy.cooldown_seconds)
        || definition.policy.execution_deadline_seconds != 900
        || !matches!(
            definition.policy.priority.as_str(),
            "HIGH" | "NORMAL" | "LOW"
        )
        || !matches!(definition.policy.on_failure.as_str(), "STOP" | "CONTINUE")
    {
        return Err(field("/policy", "RULE_POLICY_INVALID", "INVALID_POLICY"));
    }
    let mut devices = BTreeMap::new();
    for reference in &refs {
        devices
            .entry(reference.device)
            .or_insert((reference.path.as_str(), None::<Uuid>));
        if devices.len() > 5 {
            return Err(field(
                reference.path.as_str(),
                "RULE_LIMIT_EXCEEDED",
                "DEVICE_LIMIT",
            ));
        }
    }
    validate_timezones(tx, times, once).await?;
    for (device, (path, pin)) in &mut devices {
        // Lock order UUID ổn định; dùng SELECT scope/owner/lifecycle và cột pin đã duyệt.
        *pin = sqlx::query_scalar(
            "SELECT template_version_id FROM devices WHERE workspace_id=$1 AND device_id=$2
               AND lifecycle_status<>'ARCHIVED' AND (owner_user_id=$3 OR $4) FOR SHARE",
        )
        .bind(scope.workspace_id)
        .bind(device)
        .bind(scope.user_id)
        .bind(scope.role == WorkspaceRole::Admin)
        .fetch_optional(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        if pin.is_none() {
            return Err(unavailable(path));
        }
    }
    let mut pinned = Vec::with_capacity(refs.len());
    for reference in &refs {
        let template_version = devices[&reference.device]
            .1
            .ok_or_else(|| unavailable(&reference.path))?;
        if let Some(stream) = reference.stream {
            let profile = load_stream(tx, scope.workspace_id, template_version, stream)
                .await?
                .ok_or_else(|| unavailable(&reference.path))?;
            validate_value(reference, &profile)?;
        }
        pinned.push(PinnedReference {
            path: reference.path.clone(),
            kind: reference.kind,
            stream: reference.stream.map(str::to_owned),
            device_id: reference.device,
            template_version,
        });
    }
    Ok(pinned)
}

/// Thu thập binding của trigger và thời gian local ONCE nếu cần kiểm tương lai.
fn collect_trigger<'a>(
    trigger: &'a RuleTrigger,
    refs: &mut Vec<Reference<'a>>,
    times: &mut BTreeSet<&'a str>,
) -> Result<Option<(NaiveDateTime, &'a str)>, RuleWriteError> {
    match trigger {
        RuleTrigger::Manual {} => {}
        RuleTrigger::Connectivity {
            device_id,
            transition,
        } => {
            if !matches!(
                transition.as_str(),
                "ONLINE_TO_OFFLINE" | "OFFLINE_TO_ONLINE"
            ) {
                return Err(field("/trigger/transition", "VALIDATION_ERROR", "ENUM"));
            }
            refs.push(Reference {
                path: "/trigger".into(),
                device: *device_id,
                stream: None,
                kind: "TRIGGER",
                check: ValueCheck::DeviceOnly,
            });
        }
        RuleTrigger::Threshold {
            device_id,
            stream,
            operator,
            value,
            clear_operator,
            clear_value,
            hold_seconds,
        } => {
            if *hold_seconds > 300 {
                return Err(field("/trigger/holdSeconds", "VALIDATION_ERROR", "RANGE"));
            }
            refs.push(Reference {
                path: "/trigger".into(),
                device: *device_id,
                stream: Some(stream),
                kind: "TRIGGER",
                check: ValueCheck::Threshold([(operator, value), (clear_operator, clear_value)]),
            });
        }
        RuleTrigger::Schedule {
            mode,
            timezone,
            local_time,
            date,
            weekdays,
        } => {
            let invalid = || field("/trigger", "SCHEDULE_INVALID", "INVALID_SCHEDULE");
            let clock = parse_clock(local_time).ok_or_else(invalid)?;
            times.insert(timezone);
            match (mode.as_str(), date.as_deref(), weekdays.as_deref()) {
                ("DAILY", None, None) => {}
                ("WEEKLY", None, Some(days)) if valid_weekdays(days) => {}
                ("ONCE", Some(date), None) => {
                    let parsed = NaiveDate::parse_from_str(date, "%Y-%m-%d")
                        .ok()
                        .filter(|parsed| {
                            date.len() == 10 && parsed.format("%Y-%m-%d").to_string() == date
                        })
                        .ok_or_else(invalid)?;
                    return Ok(Some((parsed.and_time(clock), timezone)));
                }
                _ => return Err(invalid()),
            }
        }
    }
    Ok(None)
}

/// Duyệt theo JSON Pointer, giới hạn depth hai nhóm và tám lá trước khi khóa/persist.
fn collect_conditions<'a>(
    group: &'a RuleGroup,
    path: &str,
    depth: u8,
    leaves: &mut usize,
    refs: &mut Vec<Reference<'a>>,
    times: &mut BTreeSet<&'a str>,
) -> Result<(), RuleWriteError> {
    if depth > 2
        || (group.children.is_empty() && !(depth == 1 && matches!(group.op, GroupOperator::And)))
    {
        return Err(field(path, "VALIDATION_ERROR", "GROUP_SHAPE"));
    }
    for (index, child) in group.children.iter().enumerate() {
        let path = format!("{path}/children/{index}");
        let leaf = match child {
            RuleCondition::Group(nested) => {
                collect_conditions(nested, &path, depth + 1, leaves, refs, times)?;
                continue;
            }
            RuleCondition::Leaf(leaf) => leaf,
        };
        *leaves += 1;
        if *leaves > 8 {
            return Err(field(path, "RULE_LIMIT_EXCEEDED", "LEAF_LIMIT"));
        }
        match leaf {
            ConditionLeaf::Value {
                device_id,
                stream,
                operator,
                value,
            } => refs.push(Reference {
                path,
                device: *device_id,
                stream: Some(stream),
                kind: "CONDITION",
                check: ValueCheck::Predicate(operator, value),
            }),
            ConditionLeaf::DeviceState {
                device_id,
                operator,
                value,
            } => {
                if !matches!(operator.as_str(), "EQ" | "NE")
                    || !matches!(value.as_str(), "ONLINE" | "OFFLINE")
                {
                    return Err(field(path, "VALIDATION_ERROR", "DEVICE_STATE"));
                }
                refs.push(Reference {
                    path,
                    device: *device_id,
                    stream: None,
                    kind: "CONDITION",
                    check: ValueCheck::DeviceOnly,
                });
            }
            ConditionLeaf::TimeWindow {
                timezone,
                start,
                end,
                weekdays,
            } => {
                let start_clock = parse_clock(start);
                if start_clock.is_none()
                    || parse_clock(end).is_none()
                    || start == end
                    || !valid_weekdays(weekdays)
                {
                    return Err(field(path, "VALIDATION_ERROR", "TIME_WINDOW"));
                }
                times.insert(timezone);
            }
        }
    }
    Ok(())
}

/// Kiểm ID, số lượng WAIT/NOTIFY và phần hướng đích của action trước binding validation.
fn collect_actions<'a>(
    actions: &'a [RuleAction],
    refs: &mut Vec<Reference<'a>>,
) -> Result<(), RuleWriteError> {
    if !(1..=5).contains(&actions.len()) {
        return Err(field("/actions", "ACTION_INVALID", "ACTION_COUNT"));
    }
    let mut ids = BTreeSet::new();
    let mut wait = 0u32;
    let mut has_notification = false;
    for (index, action) in actions.iter().enumerate() {
        let path = format!("/actions/{index}");
        let id = match action {
            RuleAction::SetValue {
                id,
                device_id,
                stream,
                value,
            } => {
                refs.push(Reference {
                    path: path.clone(),
                    device: *device_id,
                    stream: Some(stream),
                    kind: "ACTION",
                    check: ValueCheck::Command(value),
                });
                id
            }
            RuleAction::Wait { id, seconds } => {
                wait += u32::from(*seconds);
                if !(5..=600).contains(seconds) || wait > 600 {
                    return Err(field(path, "ACTION_INVALID", "WAIT_RANGE"));
                }
                id
            }
            RuleAction::Notify { id, message } => {
                if has_notification {
                    return Err(field(path, "ACTION_INVALID", "NOTIFY_COUNT"));
                }
                if !valid_message(message) {
                    return Err(field(
                        format!("{path}/message"),
                        "MESSAGE_INVALID",
                        "MESSAGE_INVALID",
                    ));
                }
                has_notification = true;
                id
            }
        };
        if !ids.insert(id) {
            return Err(field(
                format!("{path}/id"),
                "ACTION_INVALID",
                "DUPLICATE_ID",
            ));
        }
    }
    Ok(())
}

/// Nhận đúng giờ địa phương HH:mm, loại giây và UTC offset.
fn parse_clock(text: &str) -> Option<NaiveTime> {
    NaiveTime::parse_from_str(text, "%H:%M")
        .ok()
        .filter(|time| text.len() == 5 && time.format("%H:%M").to_string() == text)
}

/// Kiểm weekday 0–6 và không lặp trong lịch/condition.
fn valid_weekdays(days: &[u8]) -> bool {
    !days.is_empty()
        && days.iter().all(|day| *day <= 6)
        && days.iter().collect::<BTreeSet<_>>().len() == days.len()
}

/// Giữ literal message và chỉ chấp nhận token exact trong allowlist FEAT023.
fn valid_message(mut text: &str) -> bool {
    if text.trim().is_empty() || text.chars().count() > 500 || text.contains('\0') {
        return false;
    }
    while let Some((prefix, rest)) = text.split_once("{{") {
        if prefix.contains("}}") {
            return false;
        }
        let Some((token, remaining)) = rest.split_once("}}") else {
            return false;
        };
        if !matches!(token, "rule.name" | "execution.id") {
            return false;
        }
        text = remaining;
    }
    !text.contains("}}")
}

/// Dùng catalog PostgreSQL đã có; từ chối ONCE trong gap hoặc occurrence đầu tiên đã qua.
async fn validate_timezones(
    tx: &mut PgUnitOfWork,
    times: BTreeSet<&str>,
    once: Option<(NaiveDateTime, &str)>,
) -> Result<(), RuleWriteError> {
    for zone in times {
        let exists: bool = if DisplayTimezone::new(zone).is_some() {
            // Bind exact name; timezone OFFSET/POSIX không có trong catalog không được nội suy.
            sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=$1)")
                .bind(zone)
                .fetch_one(&mut *tx.transaction)
                .await
                .map_err(storage_error)?
        } else {
            false
        };
        if !exists {
            return Err(field("/trigger/timezone", "SCHEDULE_INVALID", "TIMEZONE"));
        }
    }
    if let Some((local, zone)) = once {
        // Lấy offset trước/sau transition; round-trip xác nhận gap và min chọn instant đầu khi lặp.
        let future: bool = sqlx::query_scalar(
            "WITH offsets AS (
                SELECT DISTINCT (instant AT TIME ZONE $2)-(instant AT TIME ZONE 'UTC') AS offset_value
                FROM generate_series(($1::timestamp AT TIME ZONE 'UTC')-interval '2 days',
                     ($1::timestamp AT TIME ZONE 'UTC')+interval '2 days',interval '12 hours') AS instant
             ), candidates AS (
                SELECT ($1::timestamp-offset_value) AT TIME ZONE 'UTC' AS instant FROM offsets
             )
             SELECT coalesce(min(instant)>clock_timestamp(),false) FROM candidates
             WHERE instant AT TIME ZONE $2=$1::timestamp",
        ).bind(local).bind(zone).fetch_one(&mut *tx.transaction).await.map_err(storage_error)?;
        if !future {
            return Err(field(
                "/trigger/date",
                "SCHEDULE_INVALID",
                "ONCE_NOT_FUTURE",
            ));
        }
    }
    Ok(())
}

/// Đọc đúng kiểu/direction/domain của stream pin; không đọc safe_value, verifier hay metadata Device.
async fn load_stream(
    tx: &mut PgUnitOfWork,
    workspace: Uuid,
    version: Uuid,
    key: &str,
) -> Result<Option<StreamProfile>, RuleWriteError> {
    if !valid_stream_key(key) {
        return Ok(None);
    }
    // Mọi lookup con cùng composite key workspace/version/stream.
    let row = sqlx::query(
        "SELECT d.data_type,d.direction,d.min_value,d.max_value,
          coalesce((SELECT jsonb_agg(e.enum_value) FROM datastream_enum_values e
            WHERE (e.workspace_id,e.template_version_id,e.stream_key)=(d.workspace_id,d.template_version_id,d.stream_key)),'[]'::jsonb) AS members,
          EXISTS(SELECT 1 FROM datastream_capabilities c
            WHERE (c.workspace_id,c.template_version_id,c.stream_key)=(d.workspace_id,d.template_version_id,d.stream_key)
               AND c.command_type='SET_VALUE') AS command
         FROM datastream_definitions d WHERE workspace_id=$1 AND template_version_id=$2 AND stream_key=$3",
    ).bind(workspace).bind(version).bind(key).fetch_optional(&mut *tx.transaction).await.map_err(storage_error)?;
    row.map(|row| {
        Ok(StreamProfile {
            kind: row.try_get("data_type").map_err(storage_error)?,
            direction: row.try_get("direction").map_err(storage_error)?,
            min: row.try_get("min_value").map_err(storage_error)?,
            max: row.try_get("max_value").map_err(storage_error)?,
            members: row
                .try_get::<Json<Vec<Value>>, _>("members")
                .map_err(storage_error)?
                .0,
            command: row.try_get("command").map_err(storage_error)?,
        })
    })
    .transpose()
}

/// Kiểm mode read/control và literal/predicate theo profile đã pin.
fn validate_value(
    reference: &Reference<'_>,
    profile: &StreamProfile,
) -> Result<(), RuleWriteError> {
    let control = matches!(reference.check, ValueCheck::Command(_));
    if (control && (profile.direction == "READ" || !profile.command))
        || (!control && profile.direction == "WRITE")
    {
        return Err(unavailable(&reference.path));
    }
    let valid = match reference.check {
        ValueCheck::Command(value) => accepts(profile, value),
        ValueCheck::Predicate(op, value) => {
            accepts(profile, value) && valid_operator(&profile.kind, op)
        }
        ValueCheck::Threshold(sets) => {
            sets.iter()
                .all(|(op, value)| accepts(profile, value) && valid_operator(&profile.kind, op))
                && disjoint(profile, sets)
        }
        ValueCheck::DeviceOnly => true,
    };
    if valid {
        Ok(())
    } else {
        Err(field(
            format!("{}/value", reference.path),
            if control {
                "ACTION_INVALID"
            } else {
                "VALIDATION_ERROR"
            },
            "TYPED_VALUE",
        ))
    }
}

/// Không cho phép ordering trên BOOLEAN/ENUM và không nhận phép toán ngoài allowlist.
fn valid_operator(kind: &str, op: &str) -> bool {
    matches!(op, "EQ" | "NE") || (kind == "NUMBER" && matches!(op, "GT" | "GTE" | "LT" | "LTE"))
}

/// Áp miền template; ENUM số dùng decimal identity, NUMBER giữ profile float8 hữu hạn.
fn accepts(profile: &StreamProfile, value: &Value) -> bool {
    match profile.kind.as_str() {
        "NUMBER" => value.as_f64().is_some_and(|number| {
            number.is_finite()
                && (number.fract() != 0.0 || number.abs() <= 9_007_199_254_740_991.0)
                && profile.min.is_none_or(|min| number >= min)
                && profile.max.is_none_or(|max| number <= max)
        }),
        "BOOLEAN" => value.is_boolean(),
        "ENUM" => profile
            .members
            .iter()
            .any(|entry| same_literal(entry, value)),
        _ => false,
    }
}

/// So sánh định danh số decimal cho ENUM và giá trị scalar còn lại theo JSON type.
fn same_literal(left: &Value, right: &Value) -> bool {
    match (left.as_number(), right.as_number()) {
        (Some(left), Some(right)) => {
            DecimalLiteral::new(&left.to_string()) == DecimalLiteral::new(&right.to_string())
        }
        _ => left == right,
    }
}

/// Áp toán tử v1 lên quan hệ thứ tự giữa điểm và literal đã validate.
fn predicate(order: Ordering, op: &str) -> bool {
    match op {
        "EQ" => order.is_eq(),
        "NE" => !order.is_eq(),
        "GT" => order.is_gt(),
        "GTE" => !order.is_lt(),
        "LT" => order.is_lt(),
        "LTE" => !order.is_gt(),
        _ => false,
    }
}

/// Kiểm giao và miền khả thi của trigger/clear thay vì so khác literal.
fn disjoint(profile: &StreamProfile, sets: [(&str, &Value); 2]) -> bool {
    let mut any = [false; 2];
    let mut overlap = false;
    let mut add = |left: bool, right: bool| {
        any[0] |= left;
        any[1] |= right;
        overlap |= left && right;
    };
    if profile.kind == "NUMBER" {
        let [(_, left), (_, right)] = sets;
        let Some(left_number) = DecimalLiteral::new(&left.to_string()) else {
            return false;
        };
        let Some(right_number) = DecimalLiteral::new(&right.to_string()) else {
            return false;
        };
        let order = left_number.numeric_cmp(&right_number);
        let compare_bounds = |bound: f64, value: &DecimalLiteral| {
            DecimalLiteral::new(&bound.to_string()).map(|bound| bound.numeric_cmp(value))
        };
        let mut partition = |a, b| add(predicate(a, sets[0].0), predicate(b, sets[1].0));
        use Ordering::{Equal, Greater, Less};
        partition(Equal, order);
        partition(order.reverse(), Equal);
        if order != Equal {
            partition(order.reverse(), order);
        }
        if profile.min.is_none_or(|min| {
            compare_bounds(min, &left_number) == Some(Less)
                && compare_bounds(min, &right_number) == Some(Less)
        }) {
            partition(Less, Less);
        }
        if profile.max.is_none_or(|max| {
            compare_bounds(max, &left_number) == Some(Greater)
                && compare_bounds(max, &right_number) == Some(Greater)
        }) {
            partition(Greater, Greater);
        }
    } else {
        let boolean = [Value::Bool(false), Value::Bool(true)];
        let domain: &[Value] = if profile.kind == "BOOLEAN" {
            &boolean
        } else {
            &profile.members
        };
        for candidate in domain {
            let matches = sets.map(|(op, value)| (op == "EQ") == same_literal(candidate, value));
            add(matches[0], matches[1]);
        }
    }
    any[0] && any[1] && !overlap
}
