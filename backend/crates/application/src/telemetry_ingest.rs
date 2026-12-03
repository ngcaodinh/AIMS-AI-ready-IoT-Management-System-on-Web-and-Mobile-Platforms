//! Port ghi telemetry có fence và thứ tự receipt trước validation động.

use crate::{
    device_ports::DeviceTransaction, error::ApplicationError, telemetry_history::StoredValue,
};
use chrono::{DateTime, Utc};
use iot_domain::{telemetry_time::TelemetrySampleTime, template::StreamType};
use std::future::Future;
use uuid::Uuid;

/// Bằng chứng từ ingress đã xác thực, chưa được coi là current cho đến khi khóa DB.
pub struct TelemetryIngress {
    pub workspace: Uuid,
    pub device: Uuid,
    pub credential_generation: i64,
    pub connection_generation: i64,
    pub boot: Uuid,
    pub clock_synced: bool,
    pub received_at: DateTime<Utc>,
}

pub struct TelemetryIdentity {
    pub message: Uuid,
    pub sequence: i64,
    pub digest: [u8; 32],
    pub observed_at: Option<DateTime<Utc>>,
}

pub struct IngestPoint {
    pub key: String,
    pub data_type: StreamType,
    pub value: Option<StoredValue>,
    pub time: TelemetrySampleTime,
}

#[derive(Debug, PartialEq, Eq)]
pub enum IngestOutcome {
    Stored { message_id: Uuid, replay: bool },
    Conflict,
    Blocked,
}

pub struct FencedTelemetry {
    pub template_version: Uuid,
    pub source_sequence_floor: i64,
}

pub trait TelemetryTransaction: DeviceTransaction {
    /// Kiểm workspace, Device, runtime, generation và boot dưới cùng fence với sequence.
    fn fence_telemetry(
        &mut self,
        ingress: &TelemetryIngress,
    ) -> impl Future<Output = Result<Option<FencedTelemetry>, ApplicationError>> + Send;

    /// Đọc hash của receipt đã commit trong đúng scope dưới Device fence.
    fn telemetry_receipt(
        &mut self,
        ingress: &TelemetryIngress,
        message: Uuid,
    ) -> impl Future<Output = Result<Option<[u8; 32]>, ApplicationError>> + Send;

    /// Ghi receipt, envelope, points, latest và event trong transaction đã khóa, chưa commit.
    fn insert_telemetry(
        &mut self,
        ingress: &TelemetryIngress,
        identity: &TelemetryIdentity,
        fence: &FencedTelemetry,
        points: &[IngestPoint],
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}
