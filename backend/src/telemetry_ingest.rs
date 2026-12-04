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
use iot_postgres::{IngressDecision, JournalSlot, PgIdentityStore};
use serde::Serialize;
use std::num::NonZeroUsize;
use uuid::Uuid;

use crate::adapters::ingress_record::{
    BrokerBinding, IngressRecord, IngressRecordKey, IngressTopic, LifecycleRecord,
};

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

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
pub enum TelemetryReceipt {
    Stored {
        #[serde(rename = "messageId")]
        message_id: Uuid,
    },
    Rejected {
        #[serde(rename = "messageId")]
        message_id: Uuid,
        #[serde(rename = "errorCode")]
        error_code: TelemetryReceiptError,
        #[serde(rename = "pointIndex", skip_serializing_if = "Option::is_none")]
        point_index: Option<usize>,
    },
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum TelemetryReceiptError {
    MessageIdConflict,
    TelemetryInvalid,
}

/// Nguồn gốc nội bộ lúc commit; publisher phải đối chiếu lại binding và boot hiện hành.
pub struct ScopedTelemetryReceipt {
    pub journal_key: IngressRecordKey,
    pub binding: BrokerBinding,
    pub boot: Uuid,
    pub payload: TelemetryReceipt,
}

/// ACK chỉ được trả khi DB xác nhận commit; producer MQTT và STORED delivery là hai boundary khác.
pub enum JournalProgress {
    Empty,
    UnsupportedTopic,
    Unresolved,
    LifecycleCommitted {
        ack: String,
    },
    PresenceCommitted {
        ack: String,
    },
    TelemetryCommitted {
        ack: String,
        result: StagedTelemetry,
        receipt: Option<ScopedTelemetryReceipt>,
    },
}

/// Consume one Result head with the separately provisioned lab consumer.
///
/// The database routine reads the same head and settles the typed ledger and cursor atomically.
/// A return value is available for the consumer only after confirmed commit.
#[cfg(feature = "integrated-lab")]
pub async fn consume_fixture_command_result(
    store: &PgIdentityStore,
    slot: &JournalSlot<'_>,
    budget: NonZeroUsize,
) -> Result<Option<String>, IngestError> {
    let mut tx = store.begin_device().await?;
    let Some(head) = tx.lock_next_ingress(slot).await? else {
        return Ok(None);
    };
    let Ok(record) = IngressRecord::decode(head.record.as_bytes(), budget) else {
        return Ok(None);
    };
    if !head.eligible
        || record.topic != IngressTopic::Results
        || !matches_journal_slot(&record.key, slot)
    {
        return Ok(None);
    }
    let ack = tx
        .stage_fixture_command_result(record.key.sequence.get())
        .await?;
    tx.commit_device().await?;
    Ok(Some(ack))
}

/** Điều phối đúng một head để lifecycle, presence và telemetry giữ nguyên thứ tự prefix.
 * Input
 * Param: store — kho PostgreSQL dùng danh tính consumer.
 * Param: digest — bộ kiểm snapshot template cho telemetry.
 * Param: slot — term và incarnation hiện hành đã xác minh.
 * Param: budget — giới hạn byte của bản ghi journal.
 * Output: chỉ trả ACK sau commit; dừng ở head chưa đủ bằng chứng hoặc chưa có xử lý.
 */
pub async fn consume_journal_head<D: TemplateDigest>(
    store: &PgIdentityStore,
    digest: &D,
    slot: &JournalSlot<'_>,
    budget: NonZeroUsize,
) -> Result<JournalProgress, IngestError> {
    let mut tx = store.begin_device().await?;
    let Some(head) = tx.lock_next_ingress(slot).await? else {
        return Ok(JournalProgress::Empty);
    };
    if let Ok(record) = LifecycleRecord::decode(head.record.as_bytes(), budget) {
        if !matches_journal_slot(&record.key, slot) {
            return Ok(JournalProgress::Unresolved);
        }
        let ack = tx
            .stage_ingress_lifecycle(slot, record.key.sequence.get())
            .await?;
        tx.commit_device().await?;
        return Ok(JournalProgress::LifecycleCommitted { ack });
    }
    let Ok(record) = IngressRecord::decode(head.record.as_bytes(), budget) else {
        // Không suy đoán khóa để ACK bản ghi sai định dạng.
        return Ok(JournalProgress::Unresolved);
    };
    if !matches_journal_slot(&record.key, slot) {
        return Ok(JournalProgress::Unresolved);
    }
    match record.topic {
        IngressTopic::Hello | IngressTopic::Heartbeat => {
            let sequence = record.key.sequence.get();
            let ack = if head.eligible {
                let Some(ack) = tx.stage_ingress_presence(slot, sequence).await? else {
                    return Ok(JournalProgress::Unresolved);
                };
                ack
            } else {
                tx.stage_ingress_decision(slot, sequence, IngressDecision::StaleAuthority)
                    .await?
            };
            tx.commit_device().await?;
            return Ok(JournalProgress::PresenceCommitted { ack });
        }
        IngressTopic::Telemetry => {}
        IngressTopic::Results | IngressTopic::OtaStatus => {
            return Ok(JournalProgress::UnsupportedTopic);
        }
    }
    let (decision, result, receipt) = if !head.eligible {
        (
            IngressDecision::StaleAuthority,
            StagedTelemetry::Blocked,
            None,
        )
    } else {
        let Some(source) = tx
            .journal_telemetry_source(
                slot,
                record.binding.workspace_id,
                record.binding.device_id,
                record.binding.credential_generation.get(),
                record.received_at,
            )
            .await?
        else {
            return Ok(JournalProgress::Unresolved);
        };
        let (decision, result, payload) = match TelemetryEnvelope::parse(&record.payload) {
            Err(_) => (
                IngressDecision::InvalidPayload,
                StagedTelemetry::Blocked,
                None,
            ),
            Ok(envelope) if envelope.boot_id != source.boot => {
                (IngressDecision::Ineligible, StagedTelemetry::Blocked, None)
            }
            Ok(envelope) => match stage_telemetry(&mut tx, digest, &source, &envelope).await {
                Ok(result @ StagedTelemetry::Inserted { message_id }) => {
                    tx.stage_journal_telemetry_activity(&source).await?;
                    (
                        IngressDecision::Applied,
                        result,
                        Some(TelemetryReceipt::Stored { message_id }),
                    )
                }
                Ok(result @ StagedTelemetry::Replayed { message_id }) => (
                    IngressDecision::Duplicate,
                    result,
                    Some(TelemetryReceipt::Stored { message_id }),
                ),
                Ok(result @ StagedTelemetry::Conflict) => (
                    IngressDecision::InvalidPayload,
                    result,
                    Some(TelemetryReceipt::Rejected {
                        message_id: envelope.message_id,
                        error_code: TelemetryReceiptError::MessageIdConflict,
                        point_index: None,
                    }),
                ),
                Ok(StagedTelemetry::Blocked) => return Ok(JournalProgress::Unresolved),
                Err(IngestError::Wire(DeviceWireError::InvalidPoint(index))) => (
                    IngressDecision::InvalidPayload,
                    StagedTelemetry::Blocked,
                    Some(TelemetryReceipt::Rejected {
                        message_id: envelope.message_id,
                        error_code: TelemetryReceiptError::TelemetryInvalid,
                        point_index: Some(index),
                    }),
                ),
                Err(IngestError::Wire(_)) => (
                    IngressDecision::InvalidPayload,
                    StagedTelemetry::Blocked,
                    None,
                ),
                Err(error) => return Err(error),
            },
        };
        (
            decision,
            result,
            payload.map(|payload| (payload, source.boot)),
        )
    };
    let ack = tx
        .stage_ingress_decision(slot, record.key.sequence.get(), decision)
        .await?;
    tx.commit_device().await?;
    Ok(JournalProgress::TelemetryCommitted {
        ack,
        result,
        receipt: receipt.map(|(payload, boot)| ScopedTelemetryReceipt {
            journal_key: record.key,
            binding: record.binding,
            boot,
            payload,
        }),
    })
}

/// Param: key, slot — chỉ dùng sequence nếu khóa thuộc đúng prefix đã khóa trong DB.
fn matches_journal_slot(key: &IngressRecordKey, slot: &JournalSlot<'_>) -> bool {
    key.broker_slot == slot.name
        && key.term.get() == slot.term
        && key.incarnation == slot.incarnation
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
