//! FEAT-TN-015 HTTP CSV: encode đầy đủ, commit audit rồi mới trả file.

use super::{HttpError, HttpState, telemetry, templates};
use axum::{
    body::Body,
    extract::{Path, Query, State, rejection::QueryRejection},
    http::{
        HeaderMap, HeaderValue, StatusCode,
        header::{CACHE_CONTROL, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_TYPE},
    },
    response::Response,
};
use chrono::{DateTime, SecondsFormat, Utc};
use iot_application::{
    telemetry_export::ExportFilter,
    telemetry_history::{HistoryFailure, HistoryItem, StoredValue},
};
use iot_domain::{
    audit_write::TelemetryExportAudit,
    telemetry_csv::{TelemetryCsvCell as Cell, encode_csv_record},
    telemetry_history::{HistoryRange, Resolution},
    telemetry_time::{TelemetryQuality, TelemetryTimeBasis},
};
use serde::Deserialize;
use serde_json::json;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ExportQuery {
    from: Option<String>,
    to: Option<String>,
    stream: Option<String>,
    resolution: Option<String>,
    aggregate: Option<String>,
}

/** ISO UTC giữ phần lẻ đã lưu và Z; không đưa timezone hiển thị vào CSV hoặc coverage header. */
fn timestamp(value: DateTime<Utc>) -> String {
    value.to_rfc3339_opts(SecondsFormat::AutoSi, true)
}

/** Wire coverage range half-open; None dùng literal none theo pin 0.1.2. */
fn range(value: HistoryRange) -> String {
    format!("{}/{}", timestamp(value.from()), timestamp(value.to()))
}

/** Đặt sort toàn file theo effectiveAt, stream, pointId hoặc bucketStart và stream. */
fn row_key(item: &HistoryItem) -> (DateTime<Utc>, Option<Uuid>) {
    match item {
        HistoryItem::Raw(point) => (point.effective_at, Some(point.point_id)),
        HistoryItem::Bucket(window, _) => (window.starts_at, None),
    }
}

/** Xuất metadata, zero/null, quality và bucket fields theo thứ tự cột đã đóng. */
fn csv(
    snapshot: &iot_application::telemetry_export::ExportSnapshot,
    device: Uuid,
) -> Result<(String, usize), HttpError> {
    const RAW_COLUMNS: &[&str] = &[
        "deviceId",
        "streamKey",
        "observedAt",
        "receivedAt",
        "value",
        "unit",
        "quality",
        "resolution",
        "effectiveAt",
        "timeBasis",
    ];
    const BUCKET_COLUMNS: &[&str] = &[
        "count",
        "nullCount",
        "gap",
        "bucketEnd",
        "partial",
        "qualityCounts",
    ];
    let mut output = String::from("\u{feff}");
    let mut columns: Vec<_> = RAW_COLUMNS
        .iter()
        .map(|column| Cell::Text(column))
        .collect();
    if snapshot.resolution != Resolution::Raw {
        columns.extend(BUCKET_COLUMNS.iter().map(|column| Cell::Text(column)));
    }
    output.push_str(&encode_csv_record(&columns).map_err(|_| HttpError::unavailable())?);
    let mut rows: Vec<_> = snapshot
        .series
        .iter()
        .flat_map(|series| series.items.iter().map(move |item| (series, item)))
        .collect();
    rows.sort_unstable_by(|(left_series, left), (right_series, right)| {
        let (left_time, left_id) = row_key(left);
        let (right_time, right_id) = row_key(right);
        (left_time, left_series.stream.as_str(), left_id).cmp(&(
            right_time,
            right_series.stream.as_str(),
            right_id,
        ))
    });
    let device = device.to_string();
    let resolution = telemetry::resolution_name(snapshot.resolution);
    for (series, item) in &rows {
        let unit = series.unit.as_deref().map_or(Cell::Empty, Cell::Text);
        let row=match item {
            HistoryItem::Raw(point)=>{
                let observed=point.observed_at.map(timestamp);
                let received=timestamp(point.received_at);
                let effective=timestamp(point.effective_at);
                let value=match &point.value {
                    Some(StoredValue::Number(n))=>Cell::Number(*n),
                    Some(StoredValue::Boolean(b))=>Cell::Boolean(*b),
                    Some(StoredValue::Text(s))=>Cell::Text(s),
                    None=>Cell::Empty,
                };
                let quality=match point.quality {
                    TelemetryQuality::Good=>"GOOD",TelemetryQuality::Null=>"NULL",TelemetryQuality::ServerTime=>"SERVER_TIME",
                };
                let basis=match point.time_basis {TelemetryTimeBasis::Device=>"DEVICE",TelemetryTimeBasis::Server=>"SERVER"};
                encode_csv_record(&[Cell::Text(&device),Cell::Text(&series.stream),
                    observed.as_deref().map_or(Cell::Empty,Cell::Text),Cell::Text(&received),value,unit,
                    Cell::Text(quality),Cell::Text(resolution),Cell::Text(&effective),Cell::Text(basis)])
            }
            HistoryItem::Bucket(window,bucket)=>{
                let start=timestamp(window.starts_at);
                let end=timestamp(window.ends_at);
                let value=snapshot.aggregate.and_then(|op|bucket.value(op)).map_or(Cell::Empty,Cell::Number);
                let quality=json!({"GOOD":bucket.good_count,"NULL":bucket.null_count,"SERVER_TIME":bucket.server_time_count}).to_string();
                encode_csv_record(&[Cell::Text(&device),Cell::Text(&series.stream),Cell::Text(&start),Cell::Empty,
                    value,unit,Cell::Text("DERIVED"),Cell::Text(resolution),Cell::Text(&start),Cell::Text("SERVER"),
                    Cell::Count(bucket.count()),Cell::Count(bucket.null_count),Cell::Boolean(bucket.is_gap()),
                    Cell::Text(&end),Cell::Boolean(window.partial),Cell::Text(&quality)])
            }
        }.map_err(|_|HttpError::unavailable())?;
        output.push_str(&row);
    }
    Ok((output, rows.len()))
}

/** GET export dùng same IAM/Device scope, body hoàn chỉnh và subject audit trước bytes. */
pub(super) async fn export(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    query: Result<Query<ExportQuery>, QueryRejection>,
) -> Result<Response, HttpError> {
    let (proof, workspace) = telemetry::read_scope(&state, &headers).await?;
    let device = templates::exact_uuid(&id, "/id", 400)?;
    let Query(query) = query.map_err(|_| HttpError::validation(400, "", "FORMAT"))?;
    let requested = HistoryRange::new(
        telemetry::bound(query.from.as_deref(), "/from")?,
        telemetry::bound(query.to.as_deref(), "/to")?,
    )
    .map_err(|e| telemetry::failure(e.into()))?;
    let resolution = telemetry::parse_resolution(query.resolution.as_deref())?;
    let aggregate = telemetry::parse_aggregate(query.aggregate.as_deref())?;
    let streams = query
        .stream
        .ok_or_else(|| HttpError::validation(422, "/stream", "REQUIRED"))?
        .split(',')
        .map(str::to_owned)
        .collect();
    let filter = ExportFilter {
        range: requested,
        streams,
        resolution,
        aggregate,
    };
    let snapshot = state
        .telemetry_history
        .export(&proof, workspace, device, filter)
        .await
        .map_err(|error| match error {
            HistoryFailure::InvalidStream => HttpError::validation(422, "/stream", "ENUM"),
            other => telemetry::failure(other),
        })?;
    let (body, row_count) = csv(&snapshot, device)?;
    let request = Uuid::new_v4();
    let response = Response::builder()
        .status(StatusCode::OK)
        .header(
            CONTENT_TYPE,
            HeaderValue::from_static("text/csv; charset=utf-8"),
        )
        .header(CACHE_CONTROL, HeaderValue::from_static("private, no-store"))
        .header(
            "x-content-type-options",
            HeaderValue::from_static("nosniff"),
        )
        .header("x-export-requested-range", range(requested))
        .header(
            "x-export-coverage-range",
            snapshot.coverage.map_or_else(|| "none".to_owned(), range),
        )
        .header(
            "x-export-retention-truncated",
            if snapshot.coverage == Some(requested) {
                "false"
            } else {
                "true"
            },
        )
        .header("x-export-row-count", row_count.to_string())
        .header(
            CONTENT_DISPOSITION,
            format!(
                "attachment; filename=\"telemetry-{device}-{}.csv\"",
                snapshot.snapshot_at.format("%Y%m%dT%H%M%SZ")
            ),
        )
        .header(CONTENT_LENGTH, body.len().to_string());
    let bytes = body.len() as u64;
    let response = response
        .body(Body::from(body))
        .map_err(|_| HttpError::unavailable())?;
    let audit = TelemetryExportAudit {
        device_id: device,
        row_count: row_count as u64,
        byte_count: bytes,
        streams: snapshot
            .series
            .iter()
            .map(|series| series.stream.clone())
            .collect(),
        resolution: snapshot.resolution,
        aggregate: snapshot.aggregate,
        requested,
        coverage: snapshot.coverage,
    };
    state
        .telemetry_history
        .audit_export(&proof, workspace, request, audit)
        .await
        .map_err(telemetry::failure)?;
    Ok(response)
}
