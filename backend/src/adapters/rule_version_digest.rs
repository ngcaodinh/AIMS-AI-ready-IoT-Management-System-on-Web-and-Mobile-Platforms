//! Digest FEAT030-B của definition và binding pins immutable, độc lập UUID/version counter.

use std::collections::BTreeMap;

use iot_application::{error::ApplicationError, rule_draft::RulePublicationPin};
use iot_domain::{rule_schedule::CalendarProfile, template_value::DecimalLiteral};
use serde_json::{Value, json, value::RawValue};

/// Tính hash v1 từ definition, binding pins và profile lịch; giữ literal thập phân exact.
pub fn rule_version_digest(
    definition: &str,
    pins: &[RulePublicationPin],
    calendar: Option<CalendarProfile>,
) -> Result<[u8; 32], ApplicationError> {
    let raw: &RawValue =
        serde_json::from_str(definition).map_err(|_| ApplicationError::Unavailable)?;
    let value = canonical_definition(raw, None)?;
    let mut pins: Vec<_> = pins.iter().collect();
    pins.sort_unstable_by(|left, right| left.path.cmp(&right.path));
    let pins: Vec<_> = pins
        .into_iter()
        .map(|pin| {
            json!([
                pin.path,
                pin.kind,
                pin.device_id,
                pin.template_version,
                pin.stream
            ])
        })
        .collect();
    crate::device_canonical::body_hash(&json!([
        "aims/rule-version-content/v1",
        value,
        pins,
        calendar.map(CalendarProfile::digest_fields)
    ]))
    .map_err(|_| ApplicationError::Unavailable)
}

/// Duyệt definition đã validate, giữ thứ tự AST/action và chỉ gắn tag cho numeric operand.
pub(crate) fn canonical_definition(
    raw: &RawValue,
    field: Option<&str>,
) -> Result<Value, ApplicationError> {
    let source = raw.get();
    match source.as_bytes().first() {
        Some(b'{') => {
            let fields: BTreeMap<String, Box<RawValue>> =
                serde_json::from_str(source).map_err(|_| ApplicationError::Unavailable)?;
            fields
                .into_iter()
                .map(|(key, value)| {
                    let value = canonical_definition(&value, Some(key.as_str()))?;
                    Ok((key, value))
                })
                .collect::<Result<serde_json::Map<_, _>, _>>()
                .map(Value::Object)
        }
        Some(b'[') if field == Some("weekdays") => {
            let mut days: Vec<u8> =
                serde_json::from_str(source).map_err(|_| ApplicationError::Unavailable)?;
            days.sort_unstable();
            Ok(json!(days))
        }
        Some(b'[') => {
            let items: Vec<Box<RawValue>> =
                serde_json::from_str(source).map_err(|_| ApplicationError::Unavailable)?;
            items
                .iter()
                .map(|item| canonical_definition(item, None))
                .collect::<Result<Vec<_>, _>>()
                .map(Value::Array)
        }
        Some(b'-' | b'0'..=b'9') if matches!(field, Some("value" | "clearValue")) => {
            let value = DecimalLiteral::new(source).ok_or(ApplicationError::Unavailable)?;
            Ok(json!(["NUMBER", value.json_number()]))
        }
        _ => serde_json::from_str(source).map_err(|_| ApplicationError::Unavailable),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};

    /// Kiểm hai vector canonical, gồm decimal threshold và UUID/pin giữ nguyên.
    #[test]
    fn frozen_publication_vectors_match() {
        let vectors: Value = serde_json::from_str(include_str!(
            "../../../contracts/fixtures/rule/version-content.v1.json"
        ))
        .unwrap();
        for (index, vector) in vectors.as_array().unwrap().iter().enumerate() {
            let canonical = vector["canonical"].as_str().unwrap();
            let expected = vector["sha256"].as_str().unwrap();
            assert_eq!(format!("{:x}", Sha256::digest(canonical)), expected);
            let frame: Value = serde_json::from_str(canonical).unwrap();
            let definition = frame[1]
                .to_string()
                .replace(r#"["NUMBER","3e1"]"#, "30.00")
                .replace(r#"["NUMBER","32"]"#, "32.000");
            let pins = if index == 0 {
                Vec::new()
            } else {
                let pin = &frame[2][0];
                vec![RulePublicationPin {
                    path: pin[0].as_str().unwrap().into(),
                    kind: "TRIGGER",
                    device_id: pin[2].as_str().unwrap().parse().unwrap(),
                    template_version: pin[3].as_str().unwrap().parse().unwrap(),
                    stream: Some(pin[4].as_str().unwrap().into()),
                }]
            };
            let actual = rule_version_digest(&definition, &pins, None).unwrap();
            assert_eq!(
                actual
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect::<String>(),
                expected
            );
        }
    }
}
