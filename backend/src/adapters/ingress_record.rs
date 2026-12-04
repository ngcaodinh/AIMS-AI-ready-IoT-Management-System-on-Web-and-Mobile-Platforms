//! Giải mã bản ghi v1 từ kênh journal đã xác thực, trước khi đối chiếu authority hiện hành.

use std::{
    fmt,
    marker::PhantomData,
    num::{NonZeroI64, NonZeroUsize},
};

use base64::{Engine as _, engine::general_purpose::STANDARD};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, de};
use uuid::Uuid;

/// Khóa journal trong một incarnation; sequence chỉ có ý nghĩa trong prefix hiện hành.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct IngressRecordKey {
    pub broker_slot: String,
    #[serde(deserialize_with = "counter")]
    pub term: NonZeroI64,
    #[serde(deserialize_with = "canonical_uuid")]
    pub incarnation: Uuid,
    #[serde(deserialize_with = "counter")]
    pub sequence: NonZeroI64,
}

/// Snapshot do broker đã xác thực cung cấp; không tự cấp quyền ghi khi đọc lại từ journal.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BrokerBinding {
    #[serde(deserialize_with = "canonical_uuid")]
    pub workspace_id: Uuid,
    #[serde(deserialize_with = "canonical_uuid")]
    pub device_id: Uuid,
    #[serde(deserialize_with = "canonical_uuid")]
    pub credential_id: Uuid,
    #[serde(deserialize_with = "counter")]
    pub credential_generation: NonZeroI64,
    pub principal: String,
    pub client_id: String,
    #[serde(deserialize_with = "canonical_uuid")]
    pub connection_id: Uuid,
}

/// Hướng publish đã được v1 cho phép; OTA giữ namespace riêng của contract.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum IngressTopic {
    Hello,
    Heartbeat,
    Telemetry,
    Results,
    OtaStatus,
}

/// Bản ghi đã kiểm shape, chưa admit hoặc ACK; cố ý không có Debug cho payload.
pub struct IngressRecord {
    pub key: IngressRecordKey,
    pub append_id: Uuid,
    pub binding: BrokerBinding,
    pub topic: IngressTopic,
    pub received_at: DateTime<Utc>,
    pub payload: Vec<u8>,
}

/// Transition do control tạo trong prefix, không phải payload của thiết bị.
#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "UPPERCASE")]
pub enum LifecycleKind {
    Open,
    Close,
}

/// Bản ghi lifecycle v1 giữ nguyên binding và revision ghi cùng journal.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LifecycleRecord {
    schema_version: u64,
    #[serde(rename = "type")]
    pub kind: LifecycleKind,
    #[serde(rename = "recordKey", deserialize_with = "object")]
    pub key: IngressRecordKey,
    #[serde(deserialize_with = "canonical_uuid")]
    pub append_id: Uuid,
    #[serde(deserialize_with = "object")]
    pub binding: BrokerBinding,
    #[serde(deserialize_with = "counter")]
    pub fence_revision: NonZeroI64,
}

impl LifecycleRecord {
    /// Param: bytes, max_record_bytes — object từ journal đã xác thực và giới hạn byte.
    /// Output: OPEN hoặc CLOSE v1 đúng shape, chưa đối chiếu authority hay áp dụng.
    pub fn decode(
        bytes: &[u8],
        max_record_bytes: NonZeroUsize,
    ) -> Result<Self, IngressRecordError> {
        let record: Self = decode_object(bytes, max_record_bytes)?;
        validate_common(record.schema_version, &record.key, &record.binding)?;
        Ok(record)
    }
}

/// Lỗi hình dạng được tách khỏi quyền/lease/decision của transaction.
#[derive(Debug, PartialEq, Eq)]
pub enum IngressRecordError {
    RecordTooLarge,
    InvalidRecord,
    UnsupportedVersion,
    InvalidTopic,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct IngressWire {
    schema_version: u64,
    #[serde(rename = "type")]
    kind: String,
    #[serde(deserialize_with = "object")]
    record_key: IngressRecordKey,
    #[serde(deserialize_with = "canonical_uuid")]
    append_id: Uuid,
    #[serde(deserialize_with = "object")]
    binding: BrokerBinding,
    topic: String,
    qos: u8,
    retain: bool,
    received_at: String,
    payload_base64: String,
}

impl IngressRecord {
    /**
     * Giải mã INGRESS v1 từ kênh journal đã xác thực, xác minh topic thuộc chính binding.
     * Input
     * Param: bytes — JSON journal; không gọi bằng dữ liệu MQTT của thiết bị.
     * Param: max_record_bytes — budget byte của consumer, kiểm trước khi cấp phát payload.
     * Output: giữ đúng bytes và receivedAt gốc để caller kiểm authority và ghi quyết định.
     * Errors: sai version, scope/topic, QoS/retain hoặc định dạng không được diễn giải thành admission.
     */
    pub fn decode(
        bytes: &[u8],
        max_record_bytes: NonZeroUsize,
    ) -> Result<Self, IngressRecordError> {
        let wire: IngressWire = decode_object(bytes, max_record_bytes)?;
        validate_common(wire.schema_version, &wire.record_key, &wire.binding)?;
        if wire.kind != "INGRESS" || wire.qos != 1 || wire.retain {
            return Err(IngressRecordError::InvalidRecord);
        }
        let prefix = format!("iot/v1/devices/{}/", wire.binding.device_id);
        let topic = match wire.topic.strip_prefix(&prefix) {
            Some("hello") => IngressTopic::Hello,
            Some("heartbeat") => IngressTopic::Heartbeat,
            Some("telemetry") => IngressTopic::Telemetry,
            Some("results") => IngressTopic::Results,
            Some("ota/status") => IngressTopic::OtaStatus,
            _ => return Err(IngressRecordError::InvalidTopic),
        };
        let received_at =
            received_at(&wire.received_at).ok_or(IngressRecordError::InvalidRecord)?;
        let payload = STANDARD
            .decode(wire.payload_base64)
            .map_err(|_| IngressRecordError::InvalidRecord)?;
        Ok(Self {
            key: wire.record_key,
            append_id: wire.append_id,
            binding: wire.binding,
            topic,
            received_at,
            payload,
        })
    }
}

/// Param: bytes, max_bytes — đọc đúng một JSON object, giới hạn trước khi parse.
fn decode_object<'a, T: Deserialize<'a>>(
    bytes: &'a [u8],
    max_bytes: NonZeroUsize,
) -> Result<T, IngressRecordError> {
    if bytes.len() > max_bytes.get() {
        return Err(IngressRecordError::RecordTooLarge);
    }
    let mut json = serde_json::Deserializer::from_slice(bytes);
    let result = object(&mut json).map_err(|_| IngressRecordError::InvalidRecord)?;
    json.end().map_err(|_| IngressRecordError::InvalidRecord)?;
    Ok(result)
}

/// Param: version, key, binding — kiểm quy tắc v1 chung cho publish và lifecycle.
fn validate_common(
    version: u64,
    key: &IngressRecordKey,
    binding: &BrokerBinding,
) -> Result<(), IngressRecordError> {
    if version != 1 {
        return Err(IngressRecordError::UnsupportedVersion);
    }
    let slot = key.broker_slot.as_bytes();
    if slot.len() > 63
        || !slot
            .first()
            .is_some_and(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
        || !slot
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
        || [binding.principal.as_str(), binding.client_id.as_str()]
            .into_iter()
            .any(|alias| !(1..=128).contains(&alias.chars().count()))
    {
        return Err(IngressRecordError::InvalidRecord);
    }
    Ok(())
}

/// Param: deserializer — bắt buộc JSON object, đồng thời giữ kiểm tra trường trùng của Serde.
fn object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(deserializer: D) -> Result<T, D::Error> {
    struct Object<T>(PhantomData<T>);

    impl<'de, T: Deserialize<'de>> de::Visitor<'de> for Object<T> {
        type Value = T;

        /// Param: formatter — mô tả dạng wire khi đầu vào không phải object.
        fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter.write_str("a journal object")
        }

        /// Param: map — các trường object được kiểm tra theo schema của struct.
        fn visit_map<M: de::MapAccess<'de>>(self, map: M) -> Result<T, M::Error> {
            T::deserialize(de::value::MapAccessDeserializer::new(map))
        }
    }

    deserializer.deserialize_map(Object(PhantomData))
}

/// Param: deserializer — counter wire dạng chuỗi thập phân dương, nằm trong PostgreSQL bigint.
fn counter<'de, D: Deserializer<'de>>(deserializer: D) -> Result<NonZeroI64, D::Error> {
    let raw = String::deserialize(deserializer)?;
    if raw.starts_with('0') || !raw.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err(de::Error::custom("noncanonical bigint"));
    }
    raw.parse().map_err(|_| de::Error::custom("invalid bigint"))
}

/// Param: deserializer — UUID wire viết thường, đủ dấu gạch theo dạng đã freeze.
fn canonical_uuid<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Uuid, D::Error> {
    let raw = String::deserialize(deserializer)?;
    let parsed = Uuid::parse_str(&raw).map_err(|_| de::Error::custom("invalid UUID"))?;
    if parsed.to_string() != raw {
        return Err(de::Error::custom("noncanonical UUID"));
    }
    Ok(parsed)
}

/// Param: value — UTC RFC 3339 từ journal, không chấp nhận offset hay độ chính xác ngoài micro giây.
fn received_at(value: &str) -> Option<DateTime<Utc>> {
    let time = value.strip_suffix('Z')?;
    let (second, fraction) = time
        .split_once('.')
        .map_or((time, None), |(s, f)| (s, Some(f)));
    if second.len() != 19
        || second.as_bytes().get(10) != Some(&b'T')
        || fraction.is_some_and(|digits| {
            !(1..=6).contains(&digits.len()) || !digits.bytes().all(|byte| byte.is_ascii_digit())
        })
    {
        return None;
    }
    let parsed = value.parse::<DateTime<Utc>>().ok()?;
    if parsed.timestamp_subsec_nanos() >= 1_000_000_000 {
        return None;
    }
    Some(parsed)
}

#[cfg(test)]
mod tests;
