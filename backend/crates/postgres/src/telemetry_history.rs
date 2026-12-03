//! PostgreSQL history014: range/tenant/ledger bound và projection typed.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    telemetry_history::{HistoryRead, HistoryTransaction, RawHistoryPoint, StoredValue},
};
use iot_domain::{
    telemetry_history::{NumericBucket, Resolution},
    telemetry_time::{TelemetryQuality, TelemetryTimeBasis},
};
use sqlx::{Row, postgres::PgRow};
use std::collections::BTreeMap;
use uuid::Uuid;

/** Decode dạng typed đã lưu; invalid/missing numeric không được giả thành null hoặc zero. */
fn point(row: &PgRow) -> Result<RawHistoryPoint, ApplicationError> {
    let quality = match row.try_get::<&str, _>("quality").map_err(storage_error)? {
        "GOOD" => TelemetryQuality::Good,
        "NULL" => TelemetryQuality::Null,
        "SERVER_TIME" => TelemetryQuality::ServerTime,
        _ => return Err(ApplicationError::Unavailable),
    };
    let time_basis = match row
        .try_get::<&str, _>("time_basis")
        .map_err(storage_error)?
    {
        "DEVICE" => TelemetryTimeBasis::Device,
        "SERVER" => TelemetryTimeBasis::Server,
        _ => return Err(ApplicationError::Unavailable),
    };
    let number: Option<f64> = row.try_get("numeric_value").map_err(storage_error)?;
    let boolean: Option<bool> = row.try_get("boolean_value").map_err(storage_error)?;
    let text: Option<String> = row.try_get("text_value").map_err(storage_error)?;
    let value = match (
        quality,
        row.try_get::<&str, _>("value_type")
            .map_err(storage_error)?,
        number,
        boolean,
        text,
    ) {
        (TelemetryQuality::Null, _, None, None, None) => None,
        (_, "NUMBER" | "ENUM", Some(n), None, None) if n.is_finite() => {
            Some(StoredValue::Number(n))
        }
        (_, "BOOLEAN", None, Some(b), None) => Some(StoredValue::Boolean(b)),
        (_, "STRING" | "ENUM", None, None, Some(s)) => Some(StoredValue::Text(s)),
        _ => return Err(ApplicationError::Unavailable),
    };
    Ok(RawHistoryPoint {
        point_id: row.try_get("point_id").map_err(storage_error)?,
        effective_at: row.try_get("event_at").map_err(storage_error)?,
        observed_at: row.try_get("observed_at").map_err(storage_error)?,
        received_at: row.try_get("received_at").map_err(storage_error)?,
        value,
        quality,
        time_basis,
    })
}

impl HistoryTransaction for PgUnitOfWork {
    /** Chọn snapshot transaction trước statement bất kỳ để count và page cùng visibility. */
    async fn history_snapshot(&mut self) -> Result<(), ApplicationError> {
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        Ok(())
    }

    /** High watermark lấy từ receipt committed bên trong snapshot hiện tại. */
    async fn history_watermark(
        &mut self,
        workspace_id: Uuid,
        device_id: Uuid,
    ) -> Result<i64, ApplicationError> {
        sqlx::query_scalar(
            "SELECT coalesce(max(ingestion_sequence),0)
            FROM telemetry_receipts WHERE workspace_id=$1 AND device_id=$2",
        )
        .bind(workspace_id)
        .bind(device_id)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)
    }

    /** Point identity ổn định từ khóa composite của DB; bind range/cutoff/watermark trước cap. */
    async fn history_raw(
        &mut self,
        input: &HistoryRead<'_>,
        limit: i64,
    ) -> Result<Vec<RawHistoryPoint>, ApplicationError> {
        // Hash 128-bit của envelope UUID và point index, không dùng giá trị telemetry làm identity.
        let rows=sqlx::query(
            "SELECT encode(substring(sha256(uuid_send(p.envelope_id)||int4send(p.point_index)) from 1 for 16),'hex')::uuid AS point_id,
                    p.event_at,e.observed_at,e.received_at,e.time_basis,p.quality,p.value_type,p.numeric_value,p.boolean_value,p.text_value
             FROM telemetry_points p JOIN telemetry_envelopes e
               ON (p.workspace_id,p.device_id,p.envelope_id)=(e.workspace_id,e.device_id,e.envelope_id)
             WHERE p.workspace_id=$1 AND p.device_id=$2 AND p.stream_key=$3
               AND p.event_at >= $4 AND p.event_at < $5 AND e.received_at >= $6 AND e.ingestion_sequence <= $7
             ORDER BY p.event_at,point_id LIMIT $8")
            .bind(input.workspace_id).bind(input.device_id).bind(input.stream)
            .bind(input.coverage.from()).bind(input.coverage.to()).bind(input.received_cutoff)
            .bind(input.upper_sequence).bind(limit).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        rows.iter().map(point).collect()
    }

    /** Gom numeric theo date_bin UTC; numeric accumulator tránh overflow cộng float8 hữu hạn. */
    async fn history_numeric(
        &mut self,
        input: &HistoryRead<'_>,
        resolution: Resolution,
    ) -> Result<BTreeMap<DateTime<Utc>, NumericBucket>, ApplicationError> {
        let seconds = match resolution {
            Resolution::Minute => 60_i64,
            Resolution::Hour => 3600_i64,
            Resolution::Raw => return Err(ApplicationError::InvalidInput),
        };
        let rows=sqlx::query(
            "SELECT date_bin($8::bigint*interval '1 second',p.event_at,'1970-01-01T00:00:00Z'::timestamptz) AS bucket_start,
                    min(p.numeric_value) AS min_value,max(p.numeric_value) AS max_value,
                    avg(p.numeric_value::numeric)::float8 AS avg_value,
                    count(*) FILTER (WHERE p.quality='GOOD') AS good_count,
                    count(*) FILTER (WHERE p.quality='NULL') AS null_count,
                    count(*) FILTER (WHERE p.quality='SERVER_TIME') AS server_time_count,
                    bool_and(p.value_type='NUMBER') AS numeric_only
             FROM telemetry_points p JOIN telemetry_envelopes e
               ON (p.workspace_id,p.device_id,p.envelope_id)=(e.workspace_id,e.device_id,e.envelope_id)
             WHERE p.workspace_id=$1 AND p.device_id=$2 AND p.stream_key=$3
               AND p.event_at >= $4 AND p.event_at < $5 AND e.received_at >= $6 AND e.ingestion_sequence <= $7
             GROUP BY bucket_start")
            .bind(input.workspace_id).bind(input.device_id).bind(input.stream)
            .bind(input.coverage.from()).bind(input.coverage.to()).bind(input.received_cutoff)
            .bind(input.upper_sequence).bind(seconds).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        rows.into_iter()
            .map(|row| {
                if !row
                    .try_get::<bool, _>("numeric_only")
                    .map_err(storage_error)?
                {
                    return Err(ApplicationError::Unavailable);
                }
                let count = |field| {
                    let number = row.try_get::<i64, _>(field).map_err(storage_error)?;
                    u64::try_from(number).map_err(|_| ApplicationError::Unavailable)
                };
                Ok((
                    row.try_get("bucket_start").map_err(storage_error)?,
                    NumericBucket {
                        min: row.try_get("min_value").map_err(storage_error)?,
                        max: row.try_get("max_value").map_err(storage_error)?,
                        avg: row.try_get("avg_value").map_err(storage_error)?,
                        good_count: count("good_count")?,
                        null_count: count("null_count")?,
                        server_time_count: count("server_time_count")?,
                    },
                ))
            })
            .collect()
    }
}
