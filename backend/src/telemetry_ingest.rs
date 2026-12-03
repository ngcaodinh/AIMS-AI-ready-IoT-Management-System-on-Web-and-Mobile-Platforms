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

/// Kết quả trong transaction chưa commit; chỉ caller đã xác nhận COMMIT mới được phát STORED.
#[derive(Debug, PartialEq, Eq)]
pub enum StagedTelemetry {
    Inserted { message_id: uuid::Uuid },
    Replayed { message_id: uuid::Uuid },
    Conflict,
    Blocked,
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
    let result = match stage_telemetry(&mut tx, digest, ingress, &envelope).await? {
        StagedTelemetry::Inserted { message_id } => IngestOutcome::Stored {
            message_id,
            replay: false,
        },
        StagedTelemetry::Replayed { message_id } => IngestOutcome::Stored {
            message_id,
            replay: true,
        },
        StagedTelemetry::Conflict => IngestOutcome::Conflict,
        StagedTelemetry::Blocked => return Ok(IngestOutcome::Blocked),
    };
    tx.commit_device().await?;
    Ok(result)
}

/**
 * Ghi telemetry vào transaction của consumer để cursor, quyết định và presence có thể commit cùng.
 * Input
 * Param: tx — transaction do caller sở hữu; caller phải nối fence slot trước mọi khóa Workspace → Device.
 * Param: digest — bộ xác minh immutable template pin.
 * Param: ingress — provenance và thời điểm đã xác thực, vẫn phải đối chiếu dưới fence DB.
 * Param: envelope — payload đã parse strict; nội dung và boot chưa được coi là hợp lệ.
 * Output: kết quả tạm trong transaction. Không cấp quyền ACK hoặc phát STORED.
 * Errors: caller phải rollback khi xảy ra lỗi ghi hoặc chưa xác định được authority.
 */
pub async fn stage_telemetry<T: TelemetryTransaction, D: TemplateDigest>(
    tx: &mut T,
    digest: &D,
    ingress: &TelemetryIngress,
    envelope: &TelemetryEnvelope,
) -> Result<StagedTelemetry, IngestError> {
    if envelope.boot_id != ingress.boot {
        return Ok(StagedTelemetry::Blocked);
    }
    let Some(fence) = tx.fence_telemetry(ingress).await? else {
        return Ok(StagedTelemetry::Blocked);
    };
    let identity = TelemetryIdentity {
        message: envelope.message_id,
        sequence: envelope.sequence as i64,
        digest: envelope.body_hash()?,
        observed_at: envelope.observed_at,
    };
    if let Some(stored) = tx.telemetry_receipt(ingress, identity.message).await? {
        return Ok(if stored == identity.digest {
            StagedTelemetry::Replayed {
                message_id: identity.message,
            }
        } else {
            StagedTelemetry::Conflict
        });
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
    Ok(StagedTelemetry::Inserted {
        message_id: identity.message,
    })
}
