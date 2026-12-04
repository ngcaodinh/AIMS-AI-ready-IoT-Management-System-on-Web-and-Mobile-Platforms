//! Wire FEAT-TN-012/016/017; các hàm chỉ kiểm payload, quyền transport do caller xác minh.

use crate::{device_canonical, input::StrictValue};
use chrono::{DateTime, SecondsFormat, Utc};
use iot_domain::{
    command_deadline::command_expiry_ms,
    command_result::normalize_manual_resolution_reason,
    telemetry_time::{TelemetrySampleTime, classify_new_sample_time},
    template::{StreamDirection, StreamDraft, StreamType, StreamValue, valid_stream_key},
    template_value::DecimalLiteral,
};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use uuid::Uuid;

const MAX_DEVICE_BYTES: usize = 4096;
const MAX_COMMAND_BYTES: usize = 65_536;
const MAX_SAFE_INTEGER: u64 = 9_007_199_254_740_991;

#[derive(Debug, PartialEq, Eq)]
pub enum DeviceWireError {
    TooLarge,
    Malformed,
    InvalidEnvelope,
    InvalidPoint(usize),
    InvalidCommand,
    InvalidResult,
    InvalidAcknowledgement,
}

/// Manual reconciliation input alone carries no actor or Device result authority.
pub struct AcknowledgeUnknownRequest {
    pub reason: String,
    pub observed_value: Option<StreamValue>,
}

impl AcknowledgeUnknownRequest {
    /// Parse the exact FEAT019 object and hash the validated original body.
    pub fn parse_with_hash(bytes: &[u8]) -> Result<(Self, [u8; 32]), DeviceWireError> {
        let wire = bounded_json(bytes, MAX_COMMAND_BYTES)?;
        let invalid = || DeviceWireError::InvalidAcknowledgement;
        let fields = object(&wire, &["reason", "observedValue"]).ok_or_else(invalid)?;
        let reason = fields
            .get("reason")
            .and_then(Value::as_str)
            .and_then(normalize_manual_resolution_reason)
            .ok_or_else(invalid)?;
        let observed_value = fields
            .get("observedValue")
            .map(|value| scalar(value).ok_or_else(invalid))
            .transpose()?;
        let digest = device_canonical::body_hash(&wire).map_err(|_| invalid())?;
        Ok((
            Self {
                reason,
                observed_value,
            },
            digest,
        ))
    }

    /// Check optional manual observation against the current pinned actuator capability.
    #[must_use]
    pub fn matches_observation(&self, stream: &StreamDraft) -> bool {
        self.observed_value
            .as_ref()
            .is_none_or(|value| stream.accepts_set_value(value))
    }
}

/// Envelope có identity đã parse nhưng chưa có authority hoặc durable receipt.
#[derive(Debug)]
pub struct TelemetryEnvelope {
    pub boot_id: Uuid,
    pub message_id: Uuid,
    pub sequence: u64,
    pub observed_at: Option<DateTime<Utc>>,
    pub readings: Vec<TelemetryReading>,
    wire: Value,
}

#[derive(Debug)]
pub struct TelemetryReading {
    pub key: String,
    pub value: Option<StreamValue>,
}

#[derive(Debug)]
pub struct ValidatedTelemetryPoint<'a> {
    pub reading: &'a TelemetryReading,
    pub sample_time: TelemetrySampleTime,
}

/** Đọc JSON giới hạn byte và từ chối khóa trùng trước khi nhận dạng message. */
fn bounded_json(bytes: &[u8], limit: usize) -> Result<Value, DeviceWireError> {
    if bytes.len() > limit {
        return Err(DeviceWireError::TooLarge);
    }
    serde_json::from_slice::<StrictValue>(bytes)
        .map(|value| value.0)
        .map_err(|_| DeviceWireError::Malformed)
}

/** Chỉ nhận thuộc tính đã duyệt và để caller kiểm required theo thứ tự nghiệp vụ. */
fn object<'a>(value: &'a Value, fields: &[&str]) -> Option<&'a Map<String, Value>> {
    let object = value.as_object()?;
    object
        .keys()
        .all(|key| fields.contains(&key.as_str()))
        .then_some(object)
}

/** Nhận UUID dạng chuẩn hyphenated từ wire, giữ nguyên text gốc cho dedupe. */
fn uuid(value: &Value) -> Option<Uuid> {
    let text = value.as_str()?;
    (text.len() == 36).then_some(())?;
    Uuid::parse_str(text).ok()
}

/** Chỉ nhận UTC Z; telemetry cho phần lẻ đến ba chữ số, result yêu cầu đúng ba. */
fn timestamp(value: &Value, exact_millis: bool) -> Option<DateTime<Utc>> {
    let text = value.as_str()?;
    let prefix = text.strip_suffix('Z')?;
    let fraction = prefix.split_once('.').map(|(_, digits)| digits);
    if exact_millis && fraction.is_none_or(|digits| digits.len() != 3) {
        return None;
    }
    if fraction.is_some_and(|digits| {
        !(1..=3).contains(&digits.len()) || !digits.bytes().all(|b| b.is_ascii_digit())
    }) {
        return None;
    }
    if prefix.as_bytes().get(10) != Some(&b'T') {
        return None;
    }
    DateTime::parse_from_rfc3339(text)
        .ok()
        .map(|time| time.to_utc())
}

/** Giữ scalar typed và chặn integer ngoài miền JSON an toàn trước khi chiếu số hữu hạn. */
fn scalar(value: &Value) -> Option<StreamValue> {
    match value {
        Value::Bool(value) => Some(StreamValue::Boolean(*value)),
        Value::String(value) if !value.contains('\0') => Some(StreamValue::Text(value.clone())),
        Value::Number(number) => {
            let float = number.as_f64()?;
            if !float.is_finite() || (float.fract() == 0.0 && float.abs() > MAX_SAFE_INTEGER as f64)
            {
                return None;
            }
            DecimalLiteral::new(&number.to_string()).map(StreamValue::Number)
        }
        _ => None,
    }
}

impl TelemetryEnvelope {
    /** Đọc FEAT012 wire; kiểm phần cấu trúc trước lookup và không diễn giải clock của thiết bị. */
    pub fn parse(bytes: &[u8]) -> Result<Self, DeviceWireError> {
        let wire = bounded_json(bytes, MAX_DEVICE_BYTES)?;
        let invalid = || DeviceWireError::InvalidEnvelope;
        let fields = object(
            &wire,
            &["bootId", "messageId", "seq", "observedAt", "values"],
        )
        .ok_or_else(invalid)?;
        let boot_id = fields.get("bootId").and_then(uuid).ok_or_else(invalid)?;
        let message_id = fields.get("messageId").and_then(uuid).ok_or_else(invalid)?;
        // Miền safe integer bảo toàn đồng nhất của 42 và 42.0 trong vector dedupe FEAT013.
        let sequence = fields
            .get("seq")
            .and_then(Value::as_f64)
            .filter(|n| *n >= 0.0 && *n <= MAX_SAFE_INTEGER as f64 && n.fract() == 0.0)
            .ok_or_else(invalid)? as u64;
        let observed_at = fields
            .get("observedAt")
            .map(|time| timestamp(time, false).ok_or_else(invalid))
            .transpose()?;
        let values = fields
            .get("values")
            .and_then(Value::as_array)
            .filter(|items| (1..=10).contains(&items.len()))
            .ok_or_else(invalid)?;
        let mut keys = BTreeSet::new();
        let mut readings = Vec::with_capacity(values.len());
        for (index, item) in values.iter().enumerate() {
            let error = || DeviceWireError::InvalidPoint(index);
            let item = object(item, &["key", "value"]).ok_or_else(error)?;
            let key = item
                .get("key")
                .and_then(Value::as_str)
                .filter(|key| valid_stream_key(key))
                .ok_or_else(error)?;
            if !keys.insert(key) {
                return Err(error());
            }
            let raw = item.get("value").ok_or_else(error)?;
            let value = if raw.is_null() {
                None
            } else {
                Some(scalar(raw).ok_or_else(error)?)
            };
            readings.push(TelemetryReading {
                key: key.to_owned(),
                value,
            });
        }
        Ok(Self {
            boot_id,
            message_id,
            sequence,
            observed_at,
            readings,
            wire,
        })
    }

    /** Trả wire tree với thứ tự mảng và text gốc, không đưa metadata DB vào input cho JCS. */
    #[must_use]
    pub fn wire(&self) -> &Value {
        &self.wire
    }

    /** Băm wire đã parse, giữ array và timestamp string, không lấy field do server suy ra. */
    pub fn body_hash(&self) -> Result<[u8; 32], DeviceWireError> {
        device_canonical::body_hash(&self.wire).map_err(|_| DeviceWireError::InvalidEnvelope)
    }

    /** Chỉ kiểm mẫu mới sau lookup receipt; clock và pinned streams phải đến từ phiên đã xác minh. */
    pub fn validate_new<'a>(
        &'a self,
        streams: &[StreamDraft],
        received_at: DateTime<Utc>,
        clock_synced: bool,
    ) -> Result<Vec<ValidatedTelemetryPoint<'a>>, DeviceWireError> {
        let classify = |is_null| {
            classify_new_sample_time(
                self.observed_at.map(|time| time.timestamp_millis()),
                received_at.timestamp_millis(),
                clock_synced,
                is_null,
            )
            .ok_or(DeviceWireError::InvalidEnvelope)
        };
        let non_null_time = classify(false)?;
        let null_time = classify(true)?;
        self.readings
            .iter()
            .enumerate()
            .map(|(index, reading)| {
                let error = || DeviceWireError::InvalidPoint(index);
                let stream = streams
                    .iter()
                    .find(|stream| stream.key == reading.key)
                    .ok_or_else(error)?;
                if let Some(value) = &reading.value {
                    if !accepts_telemetry_scalar(stream, value) {
                        return Err(error());
                    }
                }
                Ok(ValidatedTelemetryPoint {
                    reading,
                    sample_time: if reading.value.is_some() {
                        non_null_time
                    } else {
                        null_time
                    },
                })
            })
            .collect()
    }
}

/** Kiểm scalar theo đúng pin; enum dùng nguyên text, không xấp xỉ number thành enum. */
fn accepts_telemetry_scalar(stream: &StreamDraft, value: &StreamValue) -> bool {
    match (stream.data_type, value) {
        (StreamType::Number, StreamValue::Number(number)) => {
            number.finite_float().is_some_and(|n| {
                stream.minimum.is_none_or(|min| n >= min)
                    && stream.maximum.is_none_or(|max| n <= max)
            })
        }
        (StreamType::Boolean, StreamValue::Boolean(_)) => true,
        (StreamType::Enum, StreamValue::Text(_)) => stream.enum_values.contains(value),
        (StreamType::String, StreamValue::Text(text))
            if stream.direction == StreamDirection::Read =>
        {
            text.chars().count()
                <= usize::try_from(stream.string_max_length.unwrap_or(256).min(256)).unwrap_or(0)
        }
        _ => false,
    }
}

/// Chỉ chứa ý định từ HTTP; không chọn actor/workspace, approval hoặc publish.
#[derive(Debug)]
pub struct SetValueRequest {
    pub key: String,
    pub value: StreamValue,
}

/// MQTT wire projection from an immutable admission; delivery still requires a current attempt.
pub struct CommandDispatch<'a> {
    pub command_id: Uuid,
    pub actuator_key: &'a str,
    pub requested: &'a Value,
    pub issued_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub correlation_id: Uuid,
}

impl CommandDispatch<'_> {
    /// Preserve the original TTL and timestamps; this method grants no transport authority.
    pub fn encode(&self) -> Result<Vec<u8>, DeviceWireError> {
        if !valid_stream_key(self.actuator_key)
            || scalar(self.requested).is_none()
            || self.issued_at.timestamp_subsec_nanos() % 1_000_000 != 0
            || self.expires_at.timestamp_subsec_nanos() % 1_000_000 != 0
            || command_expiry_ms(self.issued_at.timestamp_millis())
                != Some(self.expires_at.timestamp_millis())
        {
            return Err(DeviceWireError::InvalidCommand);
        }
        let packet = serde_json::json!({
            "commandId": self.command_id,
            "type": "SET_VALUE",
            "params": {"key": self.actuator_key, "value": self.requested},
            "issuedAt": self.issued_at.to_rfc3339_opts(SecondsFormat::Millis, true),
            "expiresAt": self.expires_at.to_rfc3339_opts(SecondsFormat::Millis, true),
            "correlationId": self.correlation_id,
        });
        serde_json::to_vec(&packet).map_err(|_| DeviceWireError::InvalidCommand)
    }
}

/// Khóa ghi/tra cùng ý định FEAT018; workspace và actor lấy từ fence, không từ request body.
pub struct CommandIntentKey {
    pub route: String,
    pub digest: [u8; 32],
}

impl CommandIntentKey {
    /// Param: device, key — selector UUID và exact header; không chuẩn hóa chữ hoặc khoảng trắng của key.
    /// Output: namespace POST v1 và SHA-256 của key; None nếu header không đúng contract.
    pub fn parse(device: Uuid, key: &str) -> Option<Self> {
        if !valid_idempotency_key(key) {
            return None;
        }
        Some(Self {
            route: format!("POST /api/v1/devices/{device}/commands"),
            digest: Sha256::digest(key.as_bytes()).into(),
        })
    }
}

impl SetValueRequest {
    /** Phân tích command body theo FEAT016; capability được kiểm trong scope của command. */
    pub fn parse(bytes: &[u8]) -> Result<Self, DeviceWireError> {
        let wire = bounded_json(bytes, MAX_COMMAND_BYTES)?;
        Self::from_wire(&wire)
    }

    /// Trả typed intent và hash canonical cho ledger, giữ nguyên cursor/key ngoài body.
    pub fn parse_with_hash(bytes: &[u8]) -> Result<(Self, [u8; 32]), DeviceWireError> {
        let wire = bounded_json(bytes, MAX_COMMAND_BYTES)?;
        let intent = Self::from_wire(&wire)?;
        let hash =
            device_canonical::body_hash(&wire).map_err(|_| DeviceWireError::InvalidCommand)?;
        Ok((intent, hash))
    }

    /// Dựng command typed từ cây JSON đã kiểm strict, trước khi authorize capability.
    fn from_wire(wire: &Value) -> Result<Self, DeviceWireError> {
        let bad = || DeviceWireError::InvalidCommand;
        let root = object(wire, &["type", "params"]).ok_or_else(bad)?;
        if root.get("type").and_then(Value::as_str) != Some("SET_VALUE") {
            return Err(bad());
        }
        let params = root
            .get("params")
            .and_then(|value| object(value, &["key", "value"]))
            .ok_or_else(bad)?;
        let key = params
            .get("key")
            .and_then(Value::as_str)
            .filter(|key| valid_stream_key(key))
            .ok_or_else(bad)?;
        let value = params.get("value").and_then(scalar).ok_or_else(bad)?;
        Ok(Self {
            key: key.to_owned(),
            value,
        })
    }

    /** Require pinned writable capability; không suy quyền thực thi từ direction của stream. */
    #[must_use]
    pub fn matches_writable_stream(&self, stream: &StreamDraft) -> bool {
        self.key == stream.key && stream.accepts_set_value(&self.value)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ResultKind {
    Accepted,
    Succeeded,
    Failed,
}

/// Evidence đã parse, chưa được chấp nhận bởi command ledger hoặc actuator snapshot.
#[derive(Debug)]
pub struct CommandResult {
    pub command_id: Uuid,
    pub kind: ResultKind,
    pub code: String,
    pub reported: Option<SetValueRequest>,
    pub applied_at: Option<DateTime<Utc>>,
    wire: Value,
}

impl CommandResult {
    /// Read exact validated optional wire fields for the classifier's stored snapshot.
    pub(crate) fn receipt_fields(&self) -> (&'static str, Option<&Value>, Option<&Value>) {
        let phase = match self.kind {
            ResultKind::Accepted => "ACCEPTED",
            ResultKind::Succeeded => "SUCCEEDED",
            ResultKind::Failed => "FAILED",
        };
        (phase, self.wire.get("reported"), self.wire.get("appliedAt"))
    }

    /** Kiểm bounded result017 gồm phase/resultCode, one-key read-back và exact millisecond UTC. */
    pub fn parse(bytes: &[u8]) -> Result<Self, DeviceWireError> {
        const FAILURE_CODES: &[&str] = &[
            "EXPIRED",
            "CLOCK_UNSYNCED",
            "CAPABILITY_INVALID",
            "DEVICE_MAINTENANCE",
            "APPLY_FAILED",
            "READBACK_FAILED",
            "READBACK_MISMATCH",
        ];
        let wire = bounded_json(bytes, MAX_DEVICE_BYTES)?;
        let bad = || DeviceWireError::InvalidResult;
        let root = object(
            &wire,
            &["commandId", "state", "resultCode", "reported", "appliedAt"],
        )
        .ok_or_else(bad)?;
        let command_id = root.get("commandId").and_then(uuid).ok_or_else(bad)?;
        let code = root
            .get("resultCode")
            .and_then(Value::as_str)
            .ok_or_else(bad)?;
        let applied_at = root
            .get("appliedAt")
            .map(|value| timestamp(value, true).ok_or_else(bad))
            .transpose()?;
        let reported = root
            .get("reported")
            .map(|raw| {
                let reports = raw
                    .as_object()
                    .filter(|map| map.len() == 1)
                    .ok_or_else(bad)?;
                let (key, value) = reports.iter().next().ok_or_else(bad)?;
                if !valid_stream_key(key) {
                    return Err(bad());
                }
                Ok(SetValueRequest {
                    key: key.clone(),
                    value: scalar(value).ok_or_else(bad)?,
                })
            })
            .transpose()?;
        let kind = match root.get("state").and_then(Value::as_str) {
            Some("ACCEPTED")
                if code == "ACCEPTED" && reported.is_none() && applied_at.is_none() =>
            {
                ResultKind::Accepted
            }
            Some("SUCCEEDED")
                if code == "APPLIED" && reported.is_some() && applied_at.is_some() =>
            {
                ResultKind::Succeeded
            }
            Some("FAILED") if FAILURE_CODES.contains(&code) => ResultKind::Failed,
            _ => return Err(bad()),
        };
        Ok(Self {
            command_id,
            kind,
            code: code.to_owned(),
            reported,
            applied_at,
            wire,
        })
    }

    /** Băm packet gốc cho phase ledger; appliedAt vẫn là wire string trong hash. */
    pub fn body_hash(&self) -> Result<[u8; 32], DeviceWireError> {
        device_canonical::body_hash(&self.wire).map_err(|_| DeviceWireError::InvalidResult)
    }

    /** Chỉ nhận observation của actuator đã pin; SUCCEEDED cần đúng giá trị của command này. */
    #[must_use]
    pub fn matches_attempt(&self, requested: &SetValueRequest, stream: &StreamDraft) -> bool {
        if !requested.matches_writable_stream(stream) {
            return false;
        }
        self.reported
            .as_ref()
            .map_or(self.kind != ResultKind::Succeeded, |report| {
                report.key == requested.key
                    && report.matches_writable_stream(stream)
                    && (self.kind != ResultKind::Succeeded || report.value == requested.value)
            })
    }
}

/// Kiểm key theo WF018 trước hashing; không trim hoặc chuẩn hóa intent của client.
#[must_use]
pub fn valid_idempotency_key(key: &str) -> bool {
    (16..=128).contains(&key.len()) && key.bytes().all(|byte| (0x21..=0x7e).contains(&byte))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dispatch_wire_matches_frozen_shape_and_rejects_renewed_ttl() {
        let contract: Value =
            serde_json::from_str(include_str!("../../contracts/fixtures/api/command.v1.json"))
                .unwrap();
        let example = contract["examples"]
            .as_array()
            .unwrap()
            .iter()
            .find(|case| case["name"] == "mqtt-dispatch")
            .unwrap();
        let payload = &example["payload"];
        let mut command = CommandDispatch {
            command_id: uuid(&payload["commandId"]).unwrap(),
            actuator_key: "fan",
            requested: &Value::Bool(true),
            issued_at: timestamp(&payload["issuedAt"], true).unwrap(),
            expires_at: timestamp(&payload["expiresAt"], true).unwrap(),
            correlation_id: uuid(&payload["correlationId"]).unwrap(),
        };
        let wire: Value = serde_json::from_slice(&command.encode().unwrap()).unwrap();
        assert_eq!(&wire, payload);
        command.expires_at += chrono::TimeDelta::milliseconds(1);
        assert_eq!(command.encode(), Err(DeviceWireError::InvalidCommand));
    }

    #[test]
    fn acknowledgement_is_strict_and_keeps_manual_provenance_out_of_wire() {
        let (ack, hash) = AcknowledgeUnknownRequest::parse_with_hash(
            br#"{"observedValue":false,"reason":"  e\u0301tat observ\u00e9  "}"#,
        )
        .unwrap();
        assert_eq!(ack.reason, "état observé");
        assert_eq!(ack.observed_value, Some(StreamValue::Boolean(false)));
        let (_, reordered) = AcknowledgeUnknownRequest::parse_with_hash(
            br#"{"reason":"  e\u0301tat observ\u00e9  ","observedValue":false}"#,
        )
        .unwrap();
        assert_eq!(hash, reordered);
        for rejected in [
            br#"{"reason":"x","observedValue":null}"#.as_slice(),
            br#"{"reason":"   "}"#,
            br#"{"reason":"x","actorId":"client"}"#,
            br#"{"reason":"x","reason":"y"}"#,
        ] {
            assert!(AcknowledgeUnknownRequest::parse_with_hash(rejected).is_err());
        }
        assert!(
            AcknowledgeUnknownRequest::parse_with_hash(
                serde_json::json!({"reason":"🙂".repeat(1000)})
                    .to_string()
                    .as_bytes()
            )
            .is_ok()
        );
        assert!(
            AcknowledgeUnknownRequest::parse_with_hash(
                serde_json::json!({"reason":"🙂".repeat(1001)})
                    .to_string()
                    .as_bytes()
            )
            .is_err()
        );
    }

    /// Giữ route canonical và digest byte-exact cho writer/lookup, không trộn request hash vào khóa.
    #[test]
    fn command_intent_key_uses_exact_route_and_header_digest() {
        let upper = Uuid::parse_str("CAFECAFE-1234-4321-1234-CAFECAFE1234").unwrap();
        let key = CommandIntentKey::parse(upper, "CaseSensitive-012345").unwrap();
        assert_eq!(
            key.route,
            "POST /api/v1/devices/cafecafe-1234-4321-1234-cafecafe1234/commands"
        );
        assert_eq!(
            key.digest,
            [
                0x57, 0xff, 0x04, 0xbb, 0x9f, 0x6c, 0xa1, 0x8a, 0xe9, 0x2e, 0x57, 0xe5, 0x6e, 0x4e,
                0xef, 0x6e, 0x08, 0xb0, 0xa1, 0x3d, 0xcb, 0xd7, 0xb0, 0x48, 0x06, 0xb1, 0x19, 0x49,
                0x32, 0x29, 0xdf, 0x24,
            ]
        );
        assert_ne!(
            key.digest,
            CommandIntentKey::parse(upper, "casesensitive-012345")
                .unwrap()
                .digest
        );
        assert!(CommandIntentKey::parse(upper, "CaseSensitive-012345 ").is_none());
    }

    /// Envelope giữ null/zero, từ chối duplicate, dạng nested và số nguyên không an toàn.
    #[test]
    fn strict_telemetry_wire() {
        let head = r#""bootId":"11111111-1111-4111-8111-111111111111","messageId":"22222222-2222-4222-8222-222222222222","seq":42"#;
        for (readings, expected) in [
            (
                r#"[{"key":"fan","value":0},{"key":"temp","value":null}]"#,
                None,
            ),
            (
                r#"[{"key":"fan","value":9007199254740992}]"#,
                Some(DeviceWireError::InvalidPoint(0)),
            ),
            (
                r#"[{"key":"fan","value":0},{"key":"fan","value":null}]"#,
                Some(DeviceWireError::InvalidPoint(1)),
            ),
            (
                r#"[{"key":"fan","value":0,"value":1}]"#,
                Some(DeviceWireError::Malformed),
            ),
            (
                r#"[{"key":"fan","value":{"value":1}}]"#,
                Some(DeviceWireError::InvalidPoint(0)),
            ),
        ] {
            let body = format!(r#"{{{head},"values":{readings}}}"#);
            let result = TelemetryEnvelope::parse(body.as_bytes());
            assert_eq!(result.as_ref().err(), expected.as_ref());
            if let Ok(envelope) = result {
                assert!(matches!(
                    envelope.readings[0].value,
                    Some(StreamValue::Number(_))
                ));
                assert_eq!(envelope.readings[1].value, None);
            }
        }
        assert_eq!(
            TelemetryEnvelope::parse(&[b' '; 4097]).unwrap_err(),
            DeviceWireError::TooLarge
        );
    }

    /// Result thành công yêu cầu một report và milliseconds; ACCEPTED không mang bằng chứng apply.
    #[test]
    fn result_phase_and_command_intent_guards() {
        let head = r#""commandId":"11111111-1111-4111-8111-111111111111""#;
        for (fields, good) in [
            (r#""state":"ACCEPTED","resultCode":"ACCEPTED""#, true),
            (
                r#""state":"ACCEPTED","resultCode":"ACCEPTED","reported":{"fan":false}"#,
                false,
            ),
            (
                r#""state":"SUCCEEDED","resultCode":"APPLIED","reported":{"fan":false},"appliedAt":"2026-09-22T03:00:01.000Z""#,
                true,
            ),
            (
                r#""state":"SUCCEEDED","resultCode":"APPLIED","reported":{"fan":false},"appliedAt":"2026-09-22T03:00:01Z""#,
                false,
            ),
            (r#""state":"FAILED","resultCode":"READBACK_FAILED""#, true),
            (
                r#""state":"FAILED","resultCode":"READBACK_FAILED","reported":{"fan":false,"pump":true}"#,
                false,
            ),
        ] {
            assert_eq!(
                CommandResult::parse(format!("{{{head},{fields}}}").as_bytes()).is_ok(),
                good
            );
        }
        assert!(
            SetValueRequest::parse(br#"{"type":"SET_VALUE","params":{"key":"fan","value":false}}"#)
                .is_ok()
        );
        assert!(
            SetValueRequest::parse(br#"{"type":"SET_VALUE","params":{"key":"fan","value":null}}"#)
                .is_err()
        );
        assert!(valid_idempotency_key("0123456789abcdef"));
        assert!(!valid_idempotency_key("0123456789abcde "));
    }

    /// Một intent giữ cùng hash với object key đảo và số tương đương, khác giá trị là khác hash.
    #[test]
    fn canonical_intent_body_keeps_replay_identity() {
        let parse = |body: &[u8]| SetValueRequest::parse_with_hash(body).unwrap().1;
        let original = parse(br#"{"type":"SET_VALUE","params":{"key":"fan","value":0}}"#);
        assert_eq!(
            original,
            [
                0x87, 0x3f, 0x59, 0xcb, 0x0f, 0x9f, 0xe5, 0x0d, 0xdc, 0xd5, 0xa7, 0x57, 0x93, 0x6a,
                0x7e, 0x51, 0x94, 0x41, 0x4a, 0x09, 0x08, 0xb8, 0x66, 0xed, 0xda, 0xac, 0x7e, 0x78,
                0x4f, 0x92, 0xb5, 0x57,
            ]
        );
        assert_eq!(
            original,
            parse(br#"{"params":{"value":0.0,"key":"fan"},"type":"SET_VALUE"}"#)
        );
        assert_ne!(
            original,
            parse(br#"{"type":"SET_VALUE","params":{"key":"fan","value":1}}"#)
        );
    }
}
