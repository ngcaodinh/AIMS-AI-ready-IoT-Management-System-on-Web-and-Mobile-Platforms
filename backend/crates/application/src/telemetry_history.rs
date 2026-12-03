//! FEAT-TN-014: đọc history theo quyền Device và snapshot có watermark bền vững.

use crate::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
    template_ports::TemplateDigest,
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{
    identity::SessionProof,
    telemetry_history::{
        Aggregate, BucketWindow, HISTORY_CAP, HistoryError, HistoryRange, NumericBucket, Resolution,
    },
    telemetry_time::{TelemetryQuality, TelemetryTimeBasis},
    template::{StreamType, valid_stream_key},
    workspace::WorkspaceAdmission,
};
use std::{collections::BTreeMap, future::Future};
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HistoryFilter {
    pub range: HistoryRange,
    pub stream: String,
    pub resolution: Resolution,
    pub aggregate: Option<Aggregate>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HistoryContinuation {
    pub snapshot_at: DateTime<Utc>,
    pub upper_sequence: i64,
    pub expected_source_count: i64,
    pub last_at: DateTime<Utc>,
    pub last_point: Option<Uuid>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum HistoryFailure {
    InvalidQuery,
    InvalidStream,
    UnsupportedAggregate,
    TooLarge,
    CursorInvalid,
    Application(ApplicationError),
}

impl From<ApplicationError> for HistoryFailure {
    /// Giữ nguyên lỗi admission/storage từ application mà không phản chiếu giá trị SQL.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

impl From<HistoryError> for HistoryFailure {
    /// Phân biệt query sai cận và workload vượt cap.
    fn from(error: HistoryError) -> Self {
        match error {
            HistoryError::InvalidRange => Self::InvalidQuery,
            HistoryError::TooLarge => Self::TooLarge,
        }
    }
}

#[derive(Debug)]
pub enum StoredValue {
    Number(f64),
    Boolean(bool),
    Text(String),
}

#[derive(Debug)]
pub struct RawHistoryPoint {
    pub point_id: Uuid,
    pub effective_at: DateTime<Utc>,
    pub observed_at: Option<DateTime<Utc>>,
    pub received_at: DateTime<Utc>,
    pub value: Option<StoredValue>,
    pub quality: TelemetryQuality,
    pub time_basis: TelemetryTimeBasis,
}

#[derive(Debug)]
pub enum HistoryItem {
    Raw(RawHistoryPoint),
    Bucket(BucketWindow, NumericBucket),
}

pub struct HistoryPage {
    pub filter: HistoryFilter,
    pub unit: Option<String>,
    pub coverage: Option<HistoryRange>,
    pub snapshot_at: DateTime<Utc>,
    pub total_items: usize,
    pub items: Vec<HistoryItem>,
    pub next: Option<HistoryContinuation>,
    pub scope: WorkspaceAdmission,
}

/// Positional scope đã kiểm quyền, pin, clock và retention, truyền qua port SQL dưới cùng transaction.
pub struct HistoryRead<'a> {
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub stream: &'a str,
    pub coverage: HistoryRange,
    pub received_cutoff: DateTime<Utc>,
    pub upper_sequence: i64,
}

pub trait HistoryTransaction: DeviceTransaction {
    /// Bắt đầu consistent read snapshot trước statement IAM đầu tiên.
    fn history_snapshot(&mut self) -> impl Future<Output = Result<(), ApplicationError>> + Send;

    /// Lấy committed high watermark của ledger, không tin timestamp network.
    fn history_watermark(
        &mut self,
        workspace_id: Uuid,
        device_id: Uuid,
    ) -> impl Future<Output = Result<i64, ApplicationError>> + Send;

    /// Đọc tới cap+1 raw points trong thứ tự canonical.
    fn history_raw(
        &mut self,
        input: &HistoryRead<'_>,
        limit: i64,
    ) -> impl Future<Output = Result<Vec<RawHistoryPoint>, ApplicationError>> + Send;

    /// Aggregate numeric trong source snapshot, kèm tổng count dùng để nhận biết cửa sổ đã purge.
    fn history_numeric(
        &mut self,
        input: &HistoryRead<'_>,
        resolution: Resolution,
    ) -> impl Future<Output = Result<BTreeMap<DateTime<Utc>, NumericBucket>, ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct HistoryService<S, C> {
    pub(crate) store: S,
    pub(crate) digest: C,
}

impl<S: DeviceStore<Transaction: HistoryTransaction>, C: TemplateDigest> HistoryService<S, C> {
    /// Dùng chính store IAM/Device và bộ kiểm digest của immutable template hiện có.
    #[must_use]
    pub const fn new(store: S, digest: C) -> Self {
        Self { store, digest }
    }

    /** Kiểm quyền trước cursor và metadata, giữ watermark, chống retention drift và áp cap toàn series. */
    pub async fn page(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
        mut filter: HistoryFilter,
        limit: usize,
        decode: impl FnOnce(
            &WorkspaceAdmission,
            &HistoryFilter,
            DateTime<Utc>,
        ) -> Result<Option<HistoryContinuation>, HistoryFailure>
        + Send,
    ) -> Result<HistoryPage, HistoryFailure> {
        if !(1..=100).contains(&limit) || !valid_stream_key(&filter.stream) {
            return Err(HistoryFailure::InvalidQuery);
        }
        filter.aggregate = match (filter.resolution, filter.aggregate) {
            (Resolution::Raw, None) => None,
            (Resolution::Raw, Some(_)) => return Err(HistoryFailure::InvalidQuery),
            (_, aggregate) => Some(aggregate.unwrap_or(Aggregate::Avg)),
        };
        let mut tx = self.store.begin_device().await?;
        tx.history_snapshot().await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_device_scope(workspace, principal.user_id())
            .await?
            .authorize(&principal, false)
            .map_err(ApplicationError::from)?;
        let pin = tx.device_pin(workspace, device).await?;
        if !pin.permits_schema(&scope) {
            return Err(ApplicationError::ResourceNotFound.into());
        }
        let template = tx.pinned_schema(workspace, pin.template_version_id).await?;
        if template.workspace_id != workspace
            || template.template_version_id != pin.template_version_id
            || self
                .digest
                .content_digest(&template.content.canonical_bytes())
                != template.content_digest
        {
            return Err(ApplicationError::Unavailable.into());
        }
        let stream = template
            .content
            .draft()
            .streams
            .iter()
            .find(|v| v.key == filter.stream)
            .ok_or(HistoryFailure::InvalidStream)?;
        if filter.resolution != Resolution::Raw && stream.data_type != StreamType::Number {
            return Err(HistoryFailure::UnsupportedAggregate);
        }
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        let continuation = decode(&scope, &filter, now)?;
        let snapshot_at = continuation.map_or(now, |c| c.snapshot_at);
        let coverage = filter.range.readable(snapshot_at);
        let upper_sequence = match continuation {
            Some(cursor) => cursor.upper_sequence,
            None => tx.history_watermark(workspace, device).await?,
        };
        let (mut items, source_count) = match coverage {
            None => (Vec::new(), 0),
            Some(coverage) => {
                let received_cutoff = now
                    .checked_sub_signed(TimeDelta::days(7))
                    .ok_or(HistoryFailure::InvalidQuery)?;
                let current = coverage.readable(now);
                if let Some(current) = current {
                    let read = HistoryRead {
                        workspace_id: workspace,
                        device_id: device,
                        stream: &filter.stream,
                        coverage: current,
                        received_cutoff,
                        upper_sequence,
                    };
                    if filter.resolution == Resolution::Raw {
                        let raw = tx.history_raw(&read, HISTORY_CAP as i64 + 1).await?;
                        if raw.len() > HISTORY_CAP {
                            return Err(HistoryFailure::TooLarge);
                        }
                        let count = raw.len() as i64;
                        (raw.into_iter().map(HistoryItem::Raw).collect(), count)
                    } else {
                        let windows = coverage.buckets(filter.resolution, HISTORY_CAP)?;
                        let mut groups = tx.history_numeric(&read, filter.resolution).await?;
                        let count = groups
                            .values()
                            .try_fold(0_i64, |total, b| {
                                i64::try_from(b.count().checked_add(b.null_count)?)
                                    .ok()?
                                    .checked_add(total)
                            })
                            .ok_or(ApplicationError::Unavailable)?;
                        let items = windows
                            .into_iter()
                            .map(|window| {
                                let bucket =
                                    groups.remove(&window.starts_at).unwrap_or(NumericBucket {
                                        min: None,
                                        max: None,
                                        avg: None,
                                        good_count: 0,
                                        null_count: 0,
                                        server_time_count: 0,
                                    });
                                HistoryItem::Bucket(window, bucket)
                            })
                            .collect();
                        if !groups.is_empty() {
                            return Err(ApplicationError::Unavailable.into());
                        }
                        (items, count)
                    }
                } else {
                    // Mất cả coverage không được trả page rỗng thay series đã cấp cursor.
                    if continuation.is_some() {
                        return Err(HistoryFailure::CursorInvalid);
                    }
                    (Vec::new(), 0)
                }
            }
        };
        let total_items = items.len();
        if let Some(cursor) = continuation {
            if source_count != cursor.expected_source_count {
                return Err(HistoryFailure::CursorInvalid);
            }
            let last = (cursor.last_at, cursor.last_point);
            let start = items
                .iter()
                .position(|item| item.key() == last)
                .ok_or(HistoryFailure::CursorInvalid)?
                + 1;
            items.drain(..start);
        }
        let more = items.len() > limit;
        items.truncate(limit);
        let next = if more {
            items.last().map(|item| {
                let (last_at, last_point) = item.key();
                HistoryContinuation {
                    snapshot_at,
                    upper_sequence,
                    expected_source_count: source_count,
                    last_at,
                    last_point,
                }
            })
        } else {
            None
        };
        let end = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, end, false)
            .map_err(ApplicationError::from)?;
        tx.commit_device().await?;
        let unit = if filter.aggregate == Some(Aggregate::Count) {
            Some("count".to_owned())
        } else {
            stream.unit.clone()
        };
        Ok(HistoryPage {
            filter,
            unit,
            coverage,
            snapshot_at,
            total_items,
            items,
            next,
            scope,
        })
    }
}

impl HistoryItem {
    /// Keyset raw theo effectiveAt/point ID, aggregate theo bucket UTC.
    fn key(&self) -> (DateTime<Utc>, Option<Uuid>) {
        match self {
            Self::Raw(point) => (point.effective_at, Some(point.point_id)),
            Self::Bucket(window, _) => (window.starts_at, None),
        }
    }
}
