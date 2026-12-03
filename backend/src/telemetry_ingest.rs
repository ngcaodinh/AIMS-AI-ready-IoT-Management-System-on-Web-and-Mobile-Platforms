//! Điều phối ingestion core, tách khỏi MQTT và nguồn clock/credential thật.

use crate::device_messages::{DeviceWireError, TelemetryEnvelope};
use iot_application::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
    telemetry_history::StoredValue,
    telemetry_ingest::{
        IngestOutcome, IngestPoint, TelemetryIdentity, TelemetryIngress, TelemetryTransaction,
    },
    template_ports::TemplateDigest,
};
use iot_domain::template::StreamValue;

#[derive(Debug, PartialEq, Eq)]
pub enum IngestError {
    Wire(DeviceWireError),
    Storage(ApplicationError),
}

impl From<ApplicationError> for IngestError {
    /// Giữ lỗi commit UNKNOWN riêng với kết quả nghiệp vụ và không phát STORED.
    fn from(error: ApplicationError) -> Self {
        Self::Storage(error)
    }
}

impl From<DeviceWireError> for IngestError {
    /// Giữ lỗi wire typed để transport sau này ánh xạ receipt theo contract.
    fn from(error: DeviceWireError) -> Self {
        Self::Wire(error)
    }
}

/**
 * Xử lý một packet từ adapter đã xác thực và trả STORED chỉ sau commit.
 * Input
 * Param: store — transaction adapter cùng kho với pin và receipt.
 * Param: digest — bộ xác minh snapshot template hiện hành.
 * Param: ingress — proof server về credential/boot/clock, không được dựng từ JSON.
 * Param: payload — bytes telemetry chưa tin cậy.
 * Errors: wire không hợp lệ, lỗi adapter hoặc kết quả commit chưa rõ.
 */
pub async fn store_telemetry<
    S: DeviceStore<Transaction: TelemetryTransaction>,
    D: TemplateDigest,
>(
    store: &S,
    digest: &D,
    ingress: &TelemetryIngress,
    payload: &[u8],
) -> Result<IngestOutcome, IngestError> {
    let envelope = TelemetryEnvelope::parse(payload)?;
    if envelope.boot_id != ingress.boot {
        return Ok(IngestOutcome::Blocked);
    }
    let mut tx = store.begin_device().await?;
    let Some(fence) = tx.fence_telemetry(ingress).await? else {
        return Ok(IngestOutcome::Blocked);
    };
    let identity = TelemetryIdentity {
        message: envelope.message_id,
        sequence: envelope.sequence as i64,
        digest: envelope.body_hash()?,
        observed_at: envelope.observed_at,
    };
    if let Some(stored) = tx.telemetry_receipt(ingress, identity.message).await? {
        let result = if stored == identity.digest {
            IngestOutcome::Stored {
                message_id: identity.message,
                replay: true,
            }
        } else {
            IngestOutcome::Conflict
        };
        tx.commit_device().await?;
        return Ok(result);
    }
    // Baseline lưu floor 0 kể cả chưa compact; chỉ floor dương chứng minh frontier đã dịch.
    if fence.source_sequence_floor > 0 && identity.sequence <= fence.source_sequence_floor {
        return Err(DeviceWireError::InvalidEnvelope.into());
    }
    let pinned = tx
        .pinned_schema(ingress.workspace, fence.template_version)
        .await?;
    if pinned.workspace_id != ingress.workspace
        || pinned.template_version_id != fence.template_version
        || pinned.content_digest != digest.content_digest(&pinned.content.canonical_bytes())
    {
        return Err(ApplicationError::Unavailable.into());
    }
    let streams = &pinned.content.draft().streams;
    let points = envelope
        .validate_new(streams, ingress.received_at, ingress.clock_synced)?
        .into_iter()
        .map(|validated| {
            let stream = streams
                .iter()
                .find(|s| s.key == validated.reading.key)
                .ok_or(ApplicationError::Unavailable)?;
            let value = match &validated.reading.value {
                Some(StreamValue::Number(number)) => Some(StoredValue::Number(
                    number.finite_float().ok_or(ApplicationError::Unavailable)?,
                )),
                Some(StreamValue::Boolean(value)) => Some(StoredValue::Boolean(*value)),
                Some(StreamValue::Text(value)) => Some(StoredValue::Text(value.clone())),
                None => None,
            };
            Ok(IngestPoint {
                key: stream.key.clone(),
                data_type: stream.data_type,
                value,
                time: validated.sample_time,
            })
        })
        .collect::<Result<Vec<_>, ApplicationError>>()?;
    tx.insert_telemetry(ingress, &identity, &fence, &points)
        .await?;
    tx.commit_device().await?;
    Ok(IngestOutcome::Stored {
        message_id: identity.message,
        replay: false,
    })
}
