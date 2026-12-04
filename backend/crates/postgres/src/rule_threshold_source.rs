//! Đọc telemetry.stored v1 và provenance 025 bên trong, cùng snapshot.

use std::collections::HashSet;

use chrono::{DateTime, SecondsFormat, Utc};
use iot_application::error::ApplicationError;
use iot_domain::rule_threshold::{SampleOrder, SampleReading, ThresholdSample};
use serde::Deserialize;
use sqlx::{Row, types::Json};
use uuid::Uuid;

use crate::{PgIdentityStore, rule_evaluation::parse_value, storage_error};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct StoredEnvelopeV1 {
    event_id: Uuid,
    workspace_id: Uuid,
    device_id: Uuid,
    envelope_id: Uuid,
    boot_id: String,
    message_id: String,
    point_ids: Vec<Uuid>,
    eligible_point_ids: Vec<Uuid>,
    received_at: String,
}

impl PgIdentityStore {
    /**
     * Đọc source đã commit theo workspace/occurrence và binding immutable.
     * Output: điểm phù hợp với classification gốc; None nếu không có source cho binding.
     * Errors: shape/lineage sai hoặc thiếu sidecar legacy; caller giữ event chưa ACK.
     */
    pub async fn read_committed_threshold_sample(
        &self,
        workspace: Uuid,
        event_id: Uuid,
        device: Uuid,
        stream: &str,
    ) -> Result<Option<ThresholdSample>, ApplicationError> {
        read_sample(&self.pool, workspace, event_id, device, stream).await
    }
}

/// Đọc provenance và point qua pool hoặc transaction giữ Device và source fence.
pub(crate) async fn read_sample(
    executor: impl sqlx::PgExecutor<'_>,
    workspace: Uuid,
    event_id: Uuid,
    device: Uuid,
    stream: &str,
) -> Result<Option<ThresholdSample>, ApplicationError> {
    let row = sqlx::query(
            "SELECT e.event_key,e.payload,v.envelope_id,v.point_count,v.boot_id,v.message_id,v.received_at,
                 p.point_index,p.observed_at,p.quality,p.value_type,
                 coalesce(to_jsonb(p.numeric_value),to_jsonb(p.boolean_value),to_jsonb(p.text_value)) AS value,
                 encode(substring(sha256(uuid_send(p.envelope_id)||int4send(p.point_index)) from 1 for 16),'hex')::uuid AS point_id,
                 s.schema_version,s.classification
             FROM public.outbox_events e
             LEFT JOIN public.telemetry_envelopes v ON v.workspace_id=e.workspace_id AND v.device_id=$3
               AND v.envelope_id=CASE WHEN e.payload->>'envelopeId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                                      THEN (e.payload->>'envelopeId')::uuid END
             LEFT JOIN public.telemetry_points p ON (p.workspace_id,p.envelope_id,p.device_id)
                 =(v.workspace_id,v.envelope_id,v.device_id) AND p.stream_key=$4
             LEFT JOIN public.rule_threshold_point_provenance s
                 ON (s.workspace_id,s.device_id,s.envelope_id,s.point_index)
                    =(p.workspace_id,p.device_id,p.envelope_id,p.point_index)
             WHERE e.workspace_id=$1 AND e.outbox_event_id=$2
               AND e.event_type='telemetry.stored' AND e.payload_schema_version=1
               AND e.payload->>'deviceId'=$3::uuid::text",
        )
        .bind(workspace).bind(event_id).bind(device).bind(stream)
        .fetch_optional(executor).await.map_err(storage_error)?;
    let Some(row) = row else { return Ok(None) };
    let Json(event) = row
        .try_get::<Json<StoredEnvelopeV1>, _>("payload")
        .map_err(storage_error)?;
    let received_at: DateTime<Utc> = row.try_get("received_at").map_err(storage_error)?;
    let count: i32 = row.try_get("point_count").map_err(storage_error)?;
    let unique: HashSet<_> = event.point_ids.iter().copied().collect();
    let eligible: HashSet<_> = event.eligible_point_ids.iter().copied().collect();
    if event.event_id != event_id
        || event.workspace_id != workspace
        || event.device_id != device
        || event.envelope_id
            != row
                .try_get::<Uuid, _>("envelope_id")
                .map_err(storage_error)?
        || event.boot_id != row.try_get::<&str, _>("boot_id").map_err(storage_error)?
        || event.message_id
            != row
                .try_get::<&str, _>("message_id")
                .map_err(storage_error)?
        || event.received_at != received_at.to_rfc3339_opts(SecondsFormat::Millis, true)
        || row.try_get::<&str, _>("event_key").map_err(storage_error)?
            != format!("telemetry.stored:{}", event.envelope_id)
        || !(1..=10).contains(&count)
        || event.point_ids.len() != count as usize
        || unique.len() != event.point_ids.len()
        || eligible.len() != event.eligible_point_ids.len()
        || !eligible.is_subset(&unique)
    {
        return Err(ApplicationError::Unavailable);
    }
    let point_index: Option<i32> = row.try_get("point_index").map_err(storage_error)?;
    let Some(point_index) = point_index else {
        return Ok(None);
    };
    let point_id: Uuid = row.try_get("point_id").map_err(storage_error)?;
    let point_index = u32::try_from(point_index).map_err(|_| ApplicationError::Unavailable)?;
    if event.point_ids.get(point_index as usize) != Some(&point_id)
        || row
            .try_get::<Option<i16>, _>("schema_version")
            .map_err(storage_error)?
            != Some(1)
    {
        return Err(ApplicationError::Unavailable);
    }
    let classification = row
        .try_get::<&str, _>("classification")
        .map_err(storage_error)?;
    let reading = match (classification, eligible.contains(&point_id)) {
        ("ELIGIBLE", true)
            if row.try_get::<&str, _>("quality").map_err(storage_error)? == "GOOD" =>
        {
            let Json(value) = row
                .try_get::<Json<sqlx::types::JsonValue>, _>("value")
                .map_err(storage_error)?;
            SampleReading::Eligible {
                value: parse_value(row.try_get("value_type").map_err(storage_error)?, &value)?,
                observed_at: row.try_get("observed_at").map_err(storage_error)?,
            }
        }
        ("UNUSABLE_MARKER", false) => SampleReading::UnusableMarker,
        ("HISTORY_ONLY", false) => SampleReading::HistoryOnly,
        _ => return Err(ApplicationError::Unavailable),
    };
    Ok(Some(ThresholdSample {
        order: SampleOrder {
            received_at,
            envelope_id: event.envelope_id,
            point_index,
        },
        reading,
    }))
}
