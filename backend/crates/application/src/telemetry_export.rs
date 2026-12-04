//! FEAT-TN-015: đọc snapshot bounded và audit PREPARED trước khi gửi byte.

use crate::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
    telemetry_history::{
        HistoryFailure, HistoryItem, HistoryRead, HistoryService, HistoryTransaction,
    },
    template_ports::TemplateDigest,
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{
    audit_write::{AuditDetail, TelemetryExportAudit},
    identity::{AuditRecord, SessionProof},
    telemetry_history::{Aggregate, EXPORT_CAP, HistoryRange, NumericBucket, Resolution},
    template::{StreamType, valid_stream_key},
};
use std::collections::BTreeSet;
use uuid::Uuid;

pub struct ExportFilter {
    pub range: HistoryRange,
    pub streams: Vec<String>,
    pub resolution: Resolution,
    pub aggregate: Option<Aggregate>,
}

pub struct ExportSeries {
    pub stream: String,
    pub unit: Option<String>,
    pub items: Vec<HistoryItem>,
}

pub struct ExportSnapshot {
    pub coverage: Option<HistoryRange>,
    pub snapshot_at: DateTime<Utc>,
    pub resolution: Resolution,
    pub aggregate: Option<Aggregate>,
    pub series: Vec<ExportSeries>,
}

impl<S: DeviceStore<Transaction: HistoryTransaction>, C: TemplateDigest> HistoryService<S, C> {
    /** Materialize toàn bộ output trong một read snapshot bounded, không giữ transaction khi encode. */
    pub async fn export(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
        mut filter: ExportFilter,
    ) -> Result<ExportSnapshot, HistoryFailure> {
        if !(1..=64).contains(&filter.streams.len())
            || filter.streams.iter().any(|s| !valid_stream_key(s))
            || filter.streams.iter().collect::<BTreeSet<_>>().len() != filter.streams.len()
        {
            return Err(HistoryFailure::InvalidQuery);
        }
        filter.aggregate = match (filter.resolution, filter.aggregate) {
            (Resolution::Raw, None) => None,
            (Resolution::Raw, Some(_)) => return Err(HistoryFailure::InvalidQuery),
            (_, op) => Some(op.unwrap_or(Aggregate::Avg)),
        };
        let mut tx = self.store.begin_device().await?;
        tx.history_snapshot().await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let actor = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_device_scope(workspace, actor.user_id())
            .await?
            .authorize(&actor, false)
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
        let streams = filter
            .streams
            .iter()
            .map(|key| {
                let stream = template
                    .content
                    .draft()
                    .streams
                    .iter()
                    .find(|s| s.key == *key)
                    .ok_or(HistoryFailure::InvalidStream)?;
                if filter.resolution != Resolution::Raw && stream.data_type != StreamType::Number {
                    return Err(HistoryFailure::UnsupportedAggregate);
                }
                Ok(stream)
            })
            .collect::<Result<Vec<_>, _>>()?;
        let snapshot_at = tx.device_now().await?;
        let cutoff = snapshot_at
            .checked_sub_signed(TimeDelta::days(7))
            .ok_or(HistoryFailure::InvalidQuery)?;
        let coverage = filter.range.readable(snapshot_at);
        let upper_sequence = tx.history_watermark(workspace, device).await?;
        let windows = match coverage {
            Some(range) if filter.resolution != Resolution::Raw => {
                let windows = range.buckets(filter.resolution, EXPORT_CAP / streams.len())?;
                Some(windows)
            }
            _ => None,
        };
        let mut series = Vec::with_capacity(streams.len());
        let mut remaining = EXPORT_CAP;
        for stream in streams {
            let items = if let Some(coverage) = coverage {
                let read = HistoryRead {
                    workspace_id: workspace,
                    device_id: device,
                    stream: &stream.key,
                    coverage,
                    received_cutoff: cutoff,
                    upper_sequence,
                };
                if let Some(windows) = &windows {
                    let mut groups = tx.history_numeric(&read, filter.resolution).await?;
                    let items = windows
                        .iter()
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
                            HistoryItem::Bucket(*window, bucket)
                        })
                        .collect();
                    if !groups.is_empty() {
                        return Err(ApplicationError::Unavailable.into());
                    }
                    items
                } else {
                    let points = tx.history_raw(&read, remaining as i64 + 1).await?;
                    if points.len() > remaining {
                        return Err(HistoryFailure::TooLarge);
                    }
                    remaining -= points.len();
                    points.into_iter().map(HistoryItem::Raw).collect()
                }
            } else {
                Vec::new()
            };
            let unit = if filter.aggregate == Some(Aggregate::Count) {
                Some("count".to_owned())
            } else {
                stream.unit.clone()
            };
            series.push(ExportSeries {
                stream: stream.key.clone(),
                unit,
                items,
            });
        }
        let end = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, end, false)
            .map_err(ApplicationError::from)?;
        tx.commit_device().await?;
        Ok(ExportSnapshot {
            coverage,
            snapshot_at,
            resolution: filter.resolution,
            aggregate: filter.aggregate,
            series,
        })
    }

    /** Fence lại quyền xuất và commit DATA_EXPORTED/PREPARED; commit unknown không phát file. */
    pub async fn audit_export(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        request: Uuid,
        audit: TelemetryExportAudit,
    ) -> Result<(), HistoryFailure> {
        if !(1..=64).contains(&audit.streams.len())
            || audit.streams.iter().any(|key| !valid_stream_key(key))
        {
            return Err(HistoryFailure::InvalidQuery);
        }
        let mut tx = self.store.begin_device().await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let actor = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_device_scope(workspace, actor.user_id())
            .await?
            .authorize(&actor, false)
            .map_err(ApplicationError::from)?;
        let pin = tx.device_pin(workspace, audit.device_id).await?;
        if !pin.permits_schema(&scope) {
            return Err(ApplicationError::ResourceNotFound.into());
        }
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        tx.append_device_audit(AuditRecord {
            workspace_id: Some(scope.workspace_id),
            actor_user_id: Some(actor.user_id()),
            session_id: Some(actor.session_id()),
            client_type: actor.client_type(),
            correlation_id: request,
            detail: AuditDetail::TelemetryExportPrepared(audit),
        })
        .await?;
        tx.commit_device().await?;
        Ok(())
    }
}
