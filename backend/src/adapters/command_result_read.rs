//! Kiểm dữ kiện result đã đọc từ kho tin cậy, không cấp quyền đọc hoặc ghi.

use chrono::{DateTime, Utc};
use iot_domain::template::StreamValue;
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::{
    device_messages::{CommandResult, ResultKind},
    input::StrictValue,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReceiptClassification {
    Accepted,
    TimelyTerminal,
    LateTerminal,
}

/// Encode the storage fields and keep the UID and digest out of the result body.
pub fn encode_result_snapshot(
    result: &CommandResult,
    classification: ReceiptClassification,
) -> Result<(Value, [u8; 32]), InvalidStoredResult> {
    let (phase, report, applied_at) = result.receipt_fields();
    if (classification == ReceiptClassification::Accepted) != (result.kind == ResultKind::Accepted)
    {
        return Err(InvalidStoredResult);
    }
    let classification = match classification {
        ReceiptClassification::Accepted => "ACCEPTED",
        ReceiptClassification::TimelyTerminal => "TIMELY_TERMINAL",
        ReceiptClassification::LateTerminal => "LATE_TERMINAL",
    };
    let digest = result.body_hash().map_err(|_| InvalidStoredResult)?;
    Ok((
        serde_json::json!({
            "schemaVersion": 1,
            "classification": classification,
            "result": {
                "state": phase,
                "resultCode": result.code,
                "reported": report,
                "appliedAt": applied_at
            }
        }),
        digest,
    ))
}

/// Kết quả đọc đã kiểm typed; receivedAt lấy từ row, không từ JSON hoặc clock request.
pub struct StoredCommandResult {
    pub classification: ReceiptClassification,
    pub result: CommandResult,
    pub received_at: DateTime<Utc>,
    digest: [u8; 32],
    canonical_result: Map<String, Value>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct InvalidStoredResult;

impl StoredCommandResult {
    /// Param: snapshot, phase, received_at, digest — JSON hạn chế và metadata của một receipt đã scope.
    /// Param: command, actuator_key, requested — dữ kiện Command đã authorize để kiểm target và kiểu.
    /// Output: typed result; caller còn phải đối chiếu terminal uniqueness và state hiện hành trước khi chiếu.
    pub fn decode(
        snapshot: &[u8],
        receipt: ReceiptMetadata<'_>,
        target: ResultTarget<'_>,
    ) -> Result<Self, InvalidStoredResult> {
        let decoded = strict_object(snapshot, &["schemaVersion", "classification", "result"])?;
        if decoded["schemaVersion"].as_u64() != Some(1) {
            return Err(InvalidStoredResult);
        }
        let classification = match decoded["classification"].as_str() {
            Some("ACCEPTED") => ReceiptClassification::Accepted,
            Some("TIMELY_TERMINAL") => ReceiptClassification::TimelyTerminal,
            Some("LATE_TERMINAL") => ReceiptClassification::LateTerminal,
            _ => return Err(InvalidStoredResult),
        };
        let stored = decoded["result"]
            .as_object()
            .filter(|value| {
                has_exact_fields(value, &["state", "resultCode", "reported", "appliedAt"])
            })
            .ok_or(InvalidStoredResult)?;
        if stored["state"].as_str() != Some(receipt.phase)
            || (classification == ReceiptClassification::Accepted) != (receipt.phase == "ACCEPTED")
        {
            return Err(InvalidStoredResult);
        }
        // Wire v1 bỏ field optional khi vắng. Storage v1 bắt buộc ghi các field đó bằng null.
        let mut wire = stored.clone();
        for field in ["reported", "appliedAt"] {
            if wire[field].is_null() {
                wire.remove(field);
            }
        }
        wire.insert(
            "commandId".to_owned(),
            Value::String(target.command.to_string()),
        );
        let bytes = serde_json::to_vec(&wire).map_err(|_| InvalidStoredResult)?;
        let result = CommandResult::parse(&bytes).map_err(|_| InvalidStoredResult)?;
        if let Some(reported) = &result.reported {
            if reported.key != target.actuator_key
                || std::mem::discriminant(&reported.value)
                    != std::mem::discriminant(target.requested)
                || (result.kind == ResultKind::Succeeded
                    && !same_value(&reported.value, target.requested))
            {
                return Err(InvalidStoredResult);
            }
        }
        Ok(Self {
            classification,
            result,
            received_at: receipt.received_at,
            digest: receipt.digest.try_into().map_err(|_| InvalidStoredResult)?,
            canonical_result: stored.clone(),
        })
    }

    /// Param: evidence, received_at, digest — riêng row LATE_RESULT đã join đúng scope và resolution.
    /// Output: digest chính xác khi body v1, timestamp và digest đều khớp receipt LATE_TERMINAL.
    pub fn corroborate_late(
        &self,
        evidence: &[u8],
        received_at: DateTime<Utc>,
        digest: &[u8],
    ) -> Result<[u8; 32], InvalidStoredResult> {
        let decoded = strict_object(evidence, &["schemaVersion", "result"])?;
        if self.classification != ReceiptClassification::LateTerminal
            || decoded["schemaVersion"].as_u64() != Some(1)
            || decoded["result"].as_object() != Some(&self.canonical_result)
            || self.received_at != received_at
            || self.digest != digest
        {
            return Err(InvalidStoredResult);
        }
        Ok(self.digest)
    }
}

pub struct ReceiptMetadata<'a> {
    pub phase: &'a str,
    pub received_at: DateTime<Utc>,
    pub digest: &'a [u8],
}

pub struct ResultTarget<'a> {
    pub command: Uuid,
    pub actuator_key: &'a str,
    pub requested: &'a StreamValue,
}

/// Param: bytes, fields — object storage v1 có tập key cố định và budget wire hữu hạn.
fn strict_object(bytes: &[u8], fields: &[&str]) -> Result<Map<String, Value>, InvalidStoredResult> {
    if bytes.len() > 4608 {
        return Err(InvalidStoredResult);
    }
    let StrictValue(Value::Object(value)) =
        serde_json::from_slice(bytes).map_err(|_| InvalidStoredResult)?
    else {
        return Err(InvalidStoredResult);
    };
    has_exact_fields(&value, fields)
        .then_some(value)
        .ok_or(InvalidStoredResult)
}

/// Param: object, fields — kiểm cả required và unknown keys trong storage v1.
fn has_exact_fields(object: &Map<String, Value>, fields: &[&str]) -> bool {
    object.len() == fields.len() && fields.iter().all(|key| object.contains_key(*key))
}

/// So sánh typed read-back; số Command ledger là PostgreSQL float8, không so lexical JSON.
fn same_value(observed: &StreamValue, requested: &StreamValue) -> bool {
    match (observed, requested) {
        (StreamValue::Number(observed), StreamValue::Number(requested)) => observed
            .finite_float()
            .zip(requested.finite_float())
            .is_some_and(|(a, b)| a == b),
        _ => observed == requested,
    }
}

#[cfg(test)]
mod tests;
