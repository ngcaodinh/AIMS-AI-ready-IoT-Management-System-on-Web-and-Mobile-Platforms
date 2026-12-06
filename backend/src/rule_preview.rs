//! Chiếu FEAT029 từ snapshot bất biến; không nhận handle DB, command, event hoặc broker.

use chrono::{DateTime, NaiveDate, NaiveTime, TimeDelta, Utc, Weekday};
use iot_application::rule_dry_run::{DryRunInputMode, DryRunSnapshot};
use iot_domain::{
    rule_condition::{EnumValue, Measurement, SampleValue, StreamBinding},
    rule_dry_run::{
        PredictedGuard, PredictedOutcome, SimulationAction, ThresholdSimulationError, simulate,
        simulate_threshold_until,
    },
    rule_schedule::{
        CalendarDecision, DueDecision, ScheduleMode, check_schedule_due, resolve_occurrence,
    },
    rule_threshold::{
        SampleOrder, SampleReading, ThresholdDecision, ThresholdPolicy, ThresholdSample,
    },
    template_value::DecimalLiteral,
};
use iot_postgres::{
    ConditionTraceDocument, DryRunFrame, FrozenDevice, PreviewAction, PreviewTrigger,
    compile_predicate, rule_calendar,
};
use serde::Deserialize;
use serde_json::{Value, json, value::RawValue};
use uuid::Uuid;

#[derive(Debug, PartialEq, Eq)]
pub enum PreviewError {
    InvalidInput,
    StorageFacts,
    BudgetExceeded,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SampleInput {
    device_id: Uuid,
    stream: String,
    #[serde(deserialize_with = "required_time")]
    received_at: DateTime<Utc>,
    #[serde(deserialize_with = "nullable_time")]
    observed_at: Option<DateTime<Utc>>,
    quality: SampleQuality,
    time_basis: SampleClock,
    value: Box<RawValue>,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
enum SampleQuality {
    Good,
    ServerTime,
    Null,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
enum SampleClock {
    Device,
    Server,
}

pub enum PreviewSource {
    Draft {
        rule_id: Uuid,
        revision: i64,
        normalized: Value,
    },
    Published {
        rule_id: Uuid,
        version_id: Uuid,
    },
}

pub struct PreviewRequest {
    pub workspace_id: Uuid,
    pub source: PreviewSource,
    pub mode: DryRunInputMode,
    pub samples: Vec<SampleInput>,
}

/**
 * Mô phỏng với đúng facts đã capture và trả trace/timeline redacted theo wire v1.
 * Input
 * Param: request — source và samples đã parse ở biên, chưa có quyền ngoài snapshot.
 * Param: captured — snapshot đã authorize với clock UTC thật và clock logic riêng.
 * Param: cancelled — kiểm monotonically bounded deadline hoặc cancellation từ caller.
 * Output: document dự báo đầy đủ, không production IDs hay sample payload.
 * Errors: sample sai, provenance/evaluator lỗi, hoặc hết ngân sách trước kết quả.
 */
pub fn evaluate(
    request: PreviewRequest,
    captured: DryRunSnapshot<DryRunFrame>,
    mut cancelled: impl FnMut() -> bool,
) -> Result<Value, PreviewError> {
    let DryRunSnapshot {
        mut frame,
        snapshot_at,
        simulated_at,
        ..
    } = captured;
    if cancelled() {
        return Err(PreviewError::BudgetExceeded);
    }
    let (source_out, source_hash, published_at) = match request.source {
        PreviewSource::Draft {
            rule_id,
            revision,
            normalized,
        } => (
            json!({"kind":"DRAFT","ruleId":rule_id,"revision":revision}),
            json!(["DRAFT", rule_id, revision.to_string(), normalized]),
            snapshot_at,
        ),
        PreviewSource::Published {
            rule_id,
            version_id,
        } => (
            json!({"kind":"PUBLISHED","ruleId":rule_id,"versionId":version_id}),
            json!(["PUBLISHED", rule_id, version_id]),
            frame.published_at.ok_or(PreviewError::StorageFacts)?,
        ),
    };
    let (ordered, refs, threshold_samples, sample_count) = match request.mode {
        DryRunInputMode::Samples => {
            supplied_facts(&mut frame, request.samples, simulated_at, &mut cancelled)?
        }
        DryRunInputMode::LiveSnapshot if request.samples.is_empty() => live_facts(&frame)?,
        DryRunInputMode::LiveSnapshot => return Err(PreviewError::InvalidInput),
    };
    let (kind, outcome, trigger_reason) = trigger_decision(
        &frame,
        &threshold_samples,
        published_at,
        simulated_at,
        &mut cancelled,
    )?;
    let (actions, guards) = action_facts(&frame)?;
    let deadline = simulated_at
        .checked_add_signed(TimeDelta::seconds(i64::from(frame.deadline_seconds)))
        .ok_or(PreviewError::InvalidInput)?;
    let result = simulate(
        &frame.conditions,
        &frame.condition_snapshot,
        outcome == "ELIGIBLE",
        &actions,
        deadline,
        frame.stop_on_failure,
    )
    .map_err(|_| PreviewError::StorageFacts)?;
    if cancelled() {
        return Err(PreviewError::BudgetExceeded);
    }
    let mode = if request.mode == DryRunInputMode::Samples {
        "SAMPLES"
    } else {
        "LIVE_SNAPSHOT"
    };
    let presence: Vec<_> = frame
        .devices
        .iter()
        .map(|device| {
            json!([
                device.device_id,
                device.connectivity,
                device.last_seen_at.map(utc_text),
                device.connectivity.is_some(),
                device.presence_version.map(|version| version.to_string())
            ])
        })
        .collect();
    let local_times: Vec<_> = frame
        .condition_snapshot
        .local_times
        .iter()
        .map(|(zone, local)| json!([zone, local.format("%Y-%m-%dT%H:%M:%S%.f").to_string()]))
        .collect();
    let digest = crate::device_canonical::body_hash(&json!([
        "aims/rule-dry-run-input/v1",
        request.workspace_id,
        source_hash,
        utc_text(snapshot_at),
        utc_text(simulated_at),
        frame.calendar.map(|profile| profile.digest_fields()),
        [
            json!(mode),
            json!(ordered),
            json!(presence),
            json!(local_times),
            json!(guards)
        ]
    ]))
    .map_err(|_| PreviewError::StorageFacts)?;
    let timeline: Vec<_> = result.action_timeline.into_iter().map(|step| {
        let action_type = match frame.actions[step.index] {
            PreviewAction::SetValue { .. } => "SET_VALUE",
            PreviewAction::Wait(_) => "WAIT",
            PreviewAction::Notify => "NOTIFY",
        };
        let (prediction, reason, wait) = match step.outcome {
            PredictedOutcome::WouldAdmit => ("WOULD_ADMIT", "GUARDS_SATISFIED", None),
            PredictedOutcome::WouldSkip(reason) => ("WOULD_SKIP", reason, None),
            PredictedOutcome::WouldFail(reason) => ("WOULD_FAIL", reason, None),
            PredictedOutcome::WouldWait { until } => ("WOULD_WAIT", "WAIT_UNTIL", Some(until)),
            PredictedOutcome::WouldSkipDeadline => ("WOULD_SKIP", "EXECUTION_DEADLINE", None),
        };
        let mut output = json!({"index":step.index,"type":action_type,"plannedAt":utc_text(step.planned_at),
            "predictedOutcome":prediction,"reasonCode":reason});
        if let Some(until) = wait { output["waitUntil"] = json!(utc_text(until)); }
        output
    }).collect();
    let mut warnings = Vec::new();
    if !frame.enabled {
        warnings.push(json!({"code":"RULE_NOT_ENABLED","severity":"INFO","messageKey":"rule.simulation.notEnabled"}));
    }
    if timeline
        .iter()
        .any(|step| step["reasonCode"] == "GUARD_UNKNOWN")
    {
        warnings.push(json!({"code":"GUARD_UNKNOWN","severity":"WARNING","messageKey":"rule.simulation.guardUnknown"}));
    }
    if cancelled() {
        return Err(PreviewError::BudgetExceeded);
    }
    let input_hash: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
    Ok(json!({
        "schemaVersion":1,"traceVersion":1,"simulation":true,"workspaceId":request.workspace_id,
        "source":source_out,
        "input":{"mode":mode,"snapshotAt":utc_text(snapshot_at),"simulatedAt":utc_text(simulated_at),
            "inputHash":input_hash,"sampleCount":sample_count,"pointRefs":refs},
        "conditionTrace":ConditionTraceDocument::from(result.condition_trace),
        "triggerTrace":{"type":kind,"outcome":outcome,"reasonCode":trigger_reason},
        "actionTimeline":timeline,"warnings":warnings,"evaluatedAt":utc_text(simulated_at)
    }))
}

type InputFacts = (Vec<Value>, Vec<Value>, Vec<ThresholdSample>, usize);

/// Chuẩn hóa mẫu supplied theo thứ tự request, scope của frame và clock logic.
fn supplied_facts(
    frame: &mut DryRunFrame,
    samples: Vec<SampleInput>,
    simulated_at: DateTime<Utc>,
    cancelled: &mut impl FnMut() -> bool,
) -> Result<InputFacts, PreviewError> {
    if samples.len() > 1000 {
        return Err(PreviewError::InvalidInput);
    }
    let count = samples.len();
    let mut evidence = Vec::with_capacity(count);
    let mut threshold = Vec::new();
    let mut previous = None;
    for (index, sample) in samples.into_iter().enumerate() {
        if cancelled() {
            return Err(PreviewError::BudgetExceeded);
        }
        if previous.is_some_and(|previous| previous > sample.received_at)
            || sample.received_at > simulated_at
        {
            return Err(PreviewError::InvalidInput);
        }
        previous = Some(sample.received_at);
        let binding = StreamBinding {
            device_id: sample.device_id,
            stream: sample.stream,
        };
        if !frame.sample_bindings.contains(&binding) {
            return Err(PreviewError::InvalidInput);
        }
        let schema = frame
            .stream_types
            .get(&binding)
            .ok_or(PreviewError::InvalidInput)?;
        let scalar = sample_scalar(schema, sample.value.get())?;
        let (measurement, quality) = match (
            sample.quality,
            sample.time_basis,
            scalar.as_ref(),
            sample.observed_at,
        ) {
            (SampleQuality::Good, SampleClock::Device, Some(value), Some(observed_at)) => (
                Measurement::Good {
                    value: value.clone(),
                    observed_at,
                    received_at: sample.received_at,
                },
                "GOOD",
            ),
            (SampleQuality::Null, _, None, _) => (Measurement::Null, "NULL"),
            (SampleQuality::ServerTime, SampleClock::Server, Some(_), _) => {
                (Measurement::ClockUnsynced, "SERVER_TIME")
            }
            _ => return Err(PreviewError::InvalidInput),
        };
        if matches!(&frame.trigger, PreviewTrigger::Threshold { binding: key, .. } if key == &binding)
        {
            threshold.push(ThresholdSample {
                order: SampleOrder {
                    received_at: sample.received_at,
                    envelope_id: Uuid::nil(),
                    point_index: index as u32,
                },
                reading: threshold_reading(&measurement),
            });
        }
        evidence.push(json!([
            binding.device_id,
            binding.stream,
            utc_text(sample.received_at),
            sample.observed_at.map(utc_text),
            quality,
            if sample.time_basis == SampleClock::Device {
                "DEVICE"
            } else {
                "SERVER"
            },
            scalar.as_ref().map(tagged_value)
        ]));
        frame
            .condition_snapshot
            .measurements
            .insert(binding, measurement);
    }
    Ok((evidence, Vec::new(), threshold, count))
}

/// Xây provenance LIVE từ đúng điểm giữ lại, giữ absence/purge cùng marker thay thế.
fn live_facts(frame: &DryRunFrame) -> Result<InputFacts, PreviewError> {
    let mut evidence = Vec::with_capacity(frame.measurements.len());
    let mut refs = Vec::new();
    let mut threshold = Vec::new();
    for point in &frame.measurements {
        let key = StreamBinding {
            device_id: point.device_id,
            stream: point.stream.clone(),
        };
        let availability = match (
            point.marker_sequence,
            point.envelope_id,
            point.point_index,
            point.received_at,
        ) {
            (None, None, None, _) => "ABSENT",
            (Some(_), None, None, _) => "PURGED",
            (Some(_), Some(envelope), Some(index), Some(received_at))
                if (0..10).contains(&index) =>
            {
                refs.push(
                    json!({"deviceId":key.device_id,"stream":key.stream,"envelopeId":envelope,
                    "pointIndex":index,"receivedAt":utc_text(received_at)}),
                );
                if let Some(measurement) = frame.condition_snapshot.measurements.get(&key)
                    && matches!(&frame.trigger, PreviewTrigger::Threshold { binding, .. } if binding == &key)
                {
                    threshold.push(ThresholdSample {
                        order: SampleOrder {
                            received_at,
                            envelope_id: envelope,
                            point_index: index as u32,
                        },
                        reading: threshold_reading(measurement),
                    });
                }
                "RETAINED"
            }
            _ => return Err(PreviewError::StorageFacts),
        };
        let literal = point
            .numeric_literal
            .as_deref()
            .map(str::to_owned)
            .or_else(|| point.value.as_ref().map(Value::to_string));
        let value = match literal {
            None => None,
            Some(literal) => {
                let kind = frame
                    .stream_types
                    .get(&key)
                    .ok_or(PreviewError::StorageFacts)?;
                sample_scalar(kind, &literal).map_err(|_| PreviewError::StorageFacts)?
            }
        };
        evidence.push(json!([
            key.device_id,
            key.stream,
            point.template_version_id,
            point.marker_sequence.map(|value| value.to_string()),
            point.eligible_sequence.map(|value| value.to_string()),
            availability,
            point.envelope_id,
            point.point_index,
            point.received_at.map(utc_text),
            point.observed_at.map(utc_text),
            point.quality,
            point.clock_basis,
            point.eligibility,
            value.as_ref().map(tagged_value)
        ]));
    }
    let count = refs.len();
    Ok((evidence, refs, threshold, count))
}

/// Gọi lại cùng policy threshold hoặc lịch đã pin, giữ UNKNOWN khi thiếu transition.
fn trigger_decision(
    frame: &DryRunFrame,
    samples: &[ThresholdSample],
    published_at: DateTime<Utc>,
    simulated_at: DateTime<Utc>,
    cancelled: &mut impl FnMut() -> bool,
) -> Result<(&'static str, &'static str, &'static str), PreviewError> {
    match &frame.trigger {
        PreviewTrigger::Manual => Ok(("MANUAL", "ELIGIBLE", "MANUAL_PREVIEW")),
        PreviewTrigger::Connectivity { .. } => {
            Ok(("CONNECTIVITY", "UNKNOWN", "TRANSITION_UNAVAILABLE"))
        }
        PreviewTrigger::Threshold {
            binding,
            operator,
            value,
            clear_operator,
            clear_value,
            hold_seconds,
        } => {
            let kind = frame
                .stream_types
                .get(binding)
                .ok_or(PreviewError::StorageFacts)?;
            let policy = ThresholdPolicy {
                trigger: compile_predicate(kind, operator, value)
                    .map_err(|_| PreviewError::StorageFacts)?,
                clear: compile_predicate(kind, clear_operator, clear_value)
                    .map_err(|_| PreviewError::StorageFacts)?,
                hold_seconds: *hold_seconds,
                cooldown_seconds: frame.cooldown_seconds,
            };
            let decisions = simulate_threshold_until(&policy, samples, simulated_at, cancelled)
                .map_err(|error| match error {
                    ThresholdSimulationError::Cancelled => PreviewError::BudgetExceeded,
                    ThresholdSimulationError::InvalidSampleTime { .. } => {
                        PreviewError::InvalidInput
                    }
                    _ => PreviewError::StorageFacts,
                })?;
            let (outcome, reason) = match decisions.last() {
                Some(ThresholdDecision::Fired { .. }) => ("ELIGIBLE", "THRESHOLD_FIRED"),
                Some(ThresholdDecision::SkippedCooldown) => ("INELIGIBLE", "COOLDOWN"),
                Some(ThresholdDecision::HoldStarted | ThresholdDecision::HoldAdvanced) => {
                    ("INELIGIBLE", "HOLD_INCOMPLETE")
                }
                Some(ThresholdDecision::Ineligible) | None => {
                    ("UNKNOWN", "MEASUREMENT_UNAVAILABLE")
                }
                Some(_) => ("INELIGIBLE", "THRESHOLD_NOT_FIRED"),
            };
            Ok(("THRESHOLD", outcome, reason))
        }
        PreviewTrigger::Schedule {
            mode,
            timezone,
            local_time,
            date,
            weekdays,
        } => {
            let pin = frame.calendar.ok_or(PreviewError::StorageFacts)?;
            let calendar =
                rule_calendar::pinned(pin.policy_version, pin.tzdb_version, pin.artifact_sha256)
                    .ok_or(PreviewError::StorageFacts)?;
            let zone = calendar.zone(timezone).ok_or(PreviewError::StorageFacts)?;
            let local = frame
                .condition_snapshot
                .local_times
                .get(timezone)
                .ok_or(PreviewError::StorageFacts)?;
            let time = NaiveTime::parse_from_str(local_time, "%H:%M")
                .map_err(|_| PreviewError::StorageFacts)?;
            let mode = match mode.as_str() {
                "ONCE" => ScheduleMode::Once(
                    NaiveDate::parse_from_str(
                        date.as_deref().ok_or(PreviewError::StorageFacts)?,
                        "%Y-%m-%d",
                    )
                    .map_err(|_| PreviewError::StorageFacts)?,
                ),
                "DAILY" => ScheduleMode::Daily,
                "WEEKLY" => {
                    let days = [
                        Weekday::Sun,
                        Weekday::Mon,
                        Weekday::Tue,
                        Weekday::Wed,
                        Weekday::Thu,
                        Weekday::Fri,
                        Weekday::Sat,
                    ];
                    let selected = weekdays
                        .as_ref()
                        .ok_or(PreviewError::StorageFacts)?
                        .iter()
                        .map(|day| {
                            days.get(usize::from(*day))
                                .copied()
                                .ok_or(PreviewError::StorageFacts)
                        })
                        .collect::<Result<Vec<_>, _>>()?;
                    ScheduleMode::Weekly(selected)
                }
                _ => return Err(PreviewError::StorageFacts),
            };
            let decision = resolve_occurrence(
                &mode,
                local.date(),
                zone.to_utc(local.date().and_time(time)),
                published_at,
            )
            .map_err(|_| PreviewError::StorageFacts)?;
            let (outcome, reason) = match decision {
                CalendarDecision::DstGap => ("INELIGIBLE", "DST_GAP"),
                CalendarDecision::DueAt(due)
                    if check_schedule_due(due, simulated_at) == DueDecision::WithinGrace =>
                {
                    ("ELIGIBLE", "SCHEDULE_DUE")
                }
                _ => ("INELIGIBLE", "SCHEDULE_NOT_DUE"),
            };
            Ok(("SCHEDULE", outcome, reason))
        }
    }
}

/// Chiếu guard facts hiện có cho từng action, không coi ONLINE là bằng chứng được phép gửi.
fn action_facts(
    frame: &DryRunFrame,
) -> Result<(Vec<SimulationAction<&'static str>>, Vec<Value>), PreviewError> {
    let mut guards = Vec::new();
    let mut actions = Vec::with_capacity(frame.actions.len());
    for (index, action) in frame.actions.iter().enumerate() {
        actions.push(match action {
            PreviewAction::Wait(seconds) => SimulationAction::Wait(*seconds),
            PreviewAction::Notify => SimulationAction::Notify(PredictedGuard::Admit),
            PreviewAction::SetValue { device_id, stream } => {
                let device = frame
                    .devices
                    .iter()
                    .find(|device| device.device_id == *device_id)
                    .ok_or(PreviewError::StorageFacts)?;
                let (guard, reason) = target_guard(device);
                guards.push(json!([
                    index,
                    device_id,
                    stream,
                    device.lifecycle,
                    device.connectivity,
                    device.maintenance,
                    true,
                    null,
                    null,
                    reason
                ]));
                SimulationAction::SetValue(guard)
            }
        });
    }
    Ok((actions, guards))
}

/// Trả lỗi dự báo từ trạng thái đã biết, giữ guard chưa chứng minh là UNKNOWN.
fn target_guard(device: &FrozenDevice) -> (PredictedGuard<&'static str>, &'static str) {
    let reason = if device.lifecycle != "ACTIVE" {
        Some("DEVICE_INACTIVE")
    } else if device.connectivity.as_deref() == Some("OFFLINE") {
        Some("DEVICE_OFFLINE")
    } else if device
        .maintenance
        .as_deref()
        .is_some_and(|value| value != "NONE")
    {
        Some("DEVICE_MAINTENANCE")
    } else {
        None
    };
    reason.map_or(
        (PredictedGuard::Skip("GUARD_UNKNOWN"), "GUARD_UNKNOWN"),
        |reason| (PredictedGuard::Fail(reason), reason),
    )
}

/// Dùng raw decimal để tránh làm tròn số trước khi so sánh hoặc tạo input hash.
fn sample_scalar(kind: &str, raw: &str) -> Result<Option<SampleValue>, PreviewError> {
    let scalar = match (kind, raw) {
        (_, "null") => return Ok(None),
        ("BOOLEAN", "true") => SampleValue::Boolean(true),
        ("BOOLEAN", "false") => SampleValue::Boolean(false),
        ("ENUM", text) if text.starts_with('"') => SampleValue::Enum(EnumValue::Text(
            serde_json::from_str(text).map_err(|_| PreviewError::InvalidInput)?,
        )),
        ("NUMBER" | "ENUM", literal) => {
            let decimal = DecimalLiteral::new(literal).ok_or(PreviewError::InvalidInput)?;
            if kind == "NUMBER" {
                SampleValue::Number(decimal)
            } else {
                SampleValue::Enum(EnumValue::Number(decimal))
            }
        }
        _ => return Err(PreviewError::InvalidInput),
    };
    Ok(Some(scalar))
}

/// Encode số theo canonical decimal và giữ kiểu enum/boolean đúng scalar thiết bị.
fn tagged_value(value: &SampleValue) -> Value {
    match value {
        SampleValue::Number(value) | SampleValue::Enum(EnumValue::Number(value)) => {
            json!(["NUMBER", value.json_number()])
        }
        SampleValue::Boolean(value) => json!(value),
        SampleValue::Enum(EnumValue::Text(value)) => json!(value),
    }
}

/// Một marker không dùng được reset hold thay vì rơi về mẫu đủ điều kiện cũ.
fn threshold_reading(measurement: &Measurement) -> SampleReading {
    match measurement {
        Measurement::Good {
            value, observed_at, ..
        } => SampleReading::Eligible {
            value: value.clone(),
            observed_at: *observed_at,
        },
        _ => SampleReading::UnusableMarker,
    }
}

/// Canonical UTC với tối đa sáu chữ số và bỏ các số không dư.
fn utc_text(at: DateTime<Utc>) -> String {
    let mut text = at.format("%Y-%m-%dT%H:%M:%S%.6f").to_string();
    let length = text.trim_end_matches('0').trim_end_matches('.').len();
    text.truncate(length);
    text.push('Z');
    text
}

/// Bắt buộc field observedAt có mặt, nhưng chấp nhận null từ clock chưa đồng bộ.
fn nullable_time<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<DateTime<Utc>>, D::Error> {
    Option::<String>::deserialize(deserializer)?
        .map(|wire| {
            parse_utc(&wire).ok_or_else(|| serde::de::Error::custom("expected UTC timestamp"))
        })
        .transpose()
}

/// Kiểm timestamp bắt buộc giống nullable version, giữ wire UTC chặt.
fn required_time<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<DateTime<Utc>, D::Error> {
    let wire = String::deserialize(deserializer)?;
    parse_utc(&wire).ok_or_else(|| serde::de::Error::custom("expected UTC timestamp"))
}

/// Parse RFC3339 UTC với năm bốn chữ số và tối đa sáu chữ số phần lẻ.
pub fn parse_utc(wire: &str) -> Option<DateTime<Utc>> {
    let prefix = wire.strip_suffix('Z')?;
    if prefix.len() < 19
        || prefix.as_bytes().get(10) != Some(&b'T')
        || !prefix.as_bytes()[..4].iter().all(u8::is_ascii_digit)
        || (prefix.len() > 19
            && (prefix.as_bytes().get(19) != Some(&b'.')
                || !(21..=26).contains(&prefix.len())
                || !prefix.as_bytes()[20..].iter().all(u8::is_ascii_digit)))
    {
        return None;
    }
    DateTime::parse_from_rfc3339(wire)
        .ok()
        .map(|at| at.to_utc())
}
