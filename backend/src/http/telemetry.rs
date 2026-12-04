//! FEAT-TN-014 HTTP history; cursor opaque chỉ được giải sau admission của page.

use super::{HttpError, HttpState, security, sessions, templates};
use axum::{
    Router,
    extract::{Path, Query, State, rejection::QueryRejection},
    http::{HeaderMap, HeaderValue, StatusCode, header::CACHE_CONTROL},
    middleware,
    response::Response,
    routing::get,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use iot_application::telemetry_history::{
    HistoryContinuation, HistoryFailure, HistoryFilter, HistoryItem, StoredValue,
};
use iot_domain::{
    identity::SessionProof,
    telemetry_history::{Aggregate, HistoryRange, Resolution},
    telemetry_time::{TelemetryQuality, TelemetryTimeBasis},
    workspace::WorkspaceAdmission,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

const PURPOSE: &[u8] = b"device-telemetry-history-v1:";

/** Đăng ký history riêng trong integrated-lab; không thay authority của device registry. */
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/devices/{id}/telemetry", get(history))
        .route(
            "/api/v1/devices/{id}/telemetry/export",
            get(super::telemetry_export::export),
        )
        .layer(middleware::map_response(private_response))
}

/** Giữ cùng chính sách cache cho mọi response của telemetry, kể cả lỗi xác thực hoặc query. */
async fn private_response(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("private, no-store"));
    response
}

/** Kiểm session hiện tại rồi parse workspace theo mã lỗi của hai route đọc telemetry. */
pub(super) async fn read_scope(
    state: &HttpState,
    headers: &HeaderMap,
) -> Result<(SessionProof, Uuid), HttpError> {
    let (proof, _, session) = sessions::inspect(state, headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    let workspace = security::single_header(headers, "x-workspace-id")
        .map_err(|_| HttpError::code(400, "INVALID_WORKSPACE_CONTEXT"))?
        .ok_or_else(|| HttpError::code(400, "WORKSPACE_REQUIRED"))?;
    let workspace = templates::exact_uuid(workspace, "/headers/X-Workspace-Id", 400)
        .map_err(|_| HttpError::code(400, "INVALID_WORKSPACE_CONTEXT"))?;
    Ok((proof, workspace))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct QueryWire {
    from: Option<String>,
    to: Option<String>,
    stream: Option<String>,
    resolution: Option<String>,
    aggregate: Option<String>,
    cursor: Option<String>,
    limit: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Cursor {
    version: u8,
    actor: Uuid,
    workspace: Uuid,
    device: Uuid,
    epochs: [i64; 3],
    fingerprint: String,
    issued_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    snapshot_at: DateTime<Utc>,
    upper_sequence: i64,
    expected_source_count: i64,
    last_at: DateTime<Utc>,
    last_point: Option<Uuid>,
}

/** Tên resolution chính xác của artifact dùng chung. */
pub(super) fn resolution_name(value: Resolution) -> &'static str {
    match value {
        Resolution::Raw => "RAW",
        Resolution::Minute => "MINUTE",
        Resolution::Hour => "HOUR",
    }
}

/** Tên aggregate chính xác, case-sensitive. */
fn aggregate_name(value: Aggregate) -> &'static str {
    match value {
        Aggregate::Min => "min",
        Aggregate::Max => "max",
        Aggregate::Avg => "avg",
        Aggregate::Count => "count",
    }
}

/** Trả range canonical theo DTO shared, giữ nguyên [from,to). */
fn range_value(value: HistoryRange) -> Value {
    json!({"from":value.from(),"to":value.to()})
}

/** Băm đầy đủ filter đã chuẩn hóa để token không tiết lộ hoặc thay đổi input. */
fn fingerprint(filter: &HistoryFilter) -> String {
    let value = json!([
        range_value(filter.range),
        filter.stream,
        resolution_name(filter.resolution),
        filter.aggregate.map(aggregate_name)
    ]);
    security::encode_hex(&Sha256::digest(value.to_string()))
}

/** Epochs current IAM phải thay đổi cursor sau quyền revoke/regrant. */
fn epochs(scope: &WorkspaceAdmission) -> [i64; 3] {
    [
        scope.grant_generation,
        scope.workspace_authorization_version,
        scope.membership_authorization_version,
    ]
}

/** Kiểm signature, tenant, Device, quyền và expiry trước đọc watermark/keyset. */
fn decode(
    key: &[u8; 32],
    raw: Option<&str>,
    scope: &WorkspaceAdmission,
    device: Uuid,
    filter: &HistoryFilter,
    now: DateTime<Utc>,
) -> Result<Option<HistoryContinuation>, HistoryFailure> {
    let Some(raw) = raw else { return Ok(None) };
    if raw.len() > 1600 {
        return Err(HistoryFailure::CursorInvalid);
    }
    let (data, tag) = raw.split_once('.').ok_or(HistoryFailure::CursorInvalid)?;
    if !security::verify(key, PURPOSE, data.as_bytes(), tag) {
        return Err(HistoryFailure::CursorInvalid);
    }
    let bytes = URL_SAFE_NO_PAD
        .decode(data)
        .map_err(|_| HistoryFailure::CursorInvalid)?;
    let cursor: Cursor =
        serde_json::from_slice(&bytes).map_err(|_| HistoryFailure::CursorInvalid)?;
    if cursor.version != 1
        || cursor.actor != scope.user_id
        || cursor.workspace != scope.workspace_id
        || cursor.device != device
        || cursor.epochs != epochs(scope)
        || cursor.fingerprint != fingerprint(filter)
        || cursor.snapshot_at > cursor.issued_at
        || cursor.issued_at > now
        || cursor.expires_at <= now
        || cursor.issued_at.checked_add_signed(TimeDelta::minutes(10)) != Some(cursor.expires_at)
        || cursor.upper_sequence < 0
        || cursor.expected_source_count < 0
        || cursor.last_point.is_some() != (filter.resolution == Resolution::Raw)
    {
        return Err(HistoryFailure::CursorInvalid);
    }
    Ok(Some(HistoryContinuation {
        snapshot_at: cursor.snapshot_at,
        upper_sequence: cursor.upper_sequence,
        expected_source_count: cursor.expected_source_count,
        last_at: cursor.last_at,
        last_point: cursor.last_point,
    }))
}

/** Ký continuation scoped; TTL neo snapshot gốc để phân trang không tự kéo dài cửa sổ. */
fn encode(
    key: &[u8; 32],
    value: HistoryContinuation,
    scope: &WorkspaceAdmission,
    device: Uuid,
    filter: &HistoryFilter,
) -> Result<String, HttpError> {
    let cursor = Cursor {
        version: 1,
        actor: scope.user_id,
        workspace: scope.workspace_id,
        device,
        epochs: epochs(scope),
        fingerprint: fingerprint(filter),
        issued_at: value.snapshot_at,
        expires_at: value
            .snapshot_at
            .checked_add_signed(TimeDelta::minutes(10))
            .ok_or_else(HttpError::unavailable)?,
        snapshot_at: value.snapshot_at,
        upper_sequence: value.upper_sequence,
        expected_source_count: value.expected_source_count,
        last_at: value.last_at,
        last_point: value.last_point,
    };
    let encoded =
        URL_SAFE_NO_PAD.encode(serde_json::to_vec(&cursor).map_err(|_| HttpError::unavailable())?);
    let tag = security::sign(key, PURPOSE, encoded.as_bytes());
    Ok(format!("{encoded}.{tag}"))
}

/** Parse UTC bắt buộc Z và quyết định 422 bằng path cố định của query parameter. */
pub(super) fn bound(text: Option<&str>, path: &'static str) -> Result<DateTime<Utc>, HttpError> {
    let text = text
        .filter(|text| text.ends_with('Z') && text.as_bytes().get(10) == Some(&b'T'))
        .ok_or_else(|| HttpError::validation(422, path, "FORMAT"))?;
    DateTime::parse_from_rfc3339(text)
        .map(|time| time.to_utc())
        .map_err(|_| HttpError::validation(422, path, "FORMAT"))
}

/** Chuyển failure history thành mã hợp đồng đã pin; lỗi storage vẫn generic. */
pub(super) fn failure(error: HistoryFailure) -> HttpError {
    match error {
        HistoryFailure::InvalidQuery => HttpError::validation(422, "", "FORMAT"),
        HistoryFailure::InvalidStream => HttpError::code(422, "INVALID_STREAM"),
        HistoryFailure::UnsupportedAggregate => HttpError::code(422, "AGGREGATE_UNSUPPORTED"),
        HistoryFailure::TooLarge => HttpError::code(422, "QUERY_TOO_LARGE"),
        HistoryFailure::CursorInvalid => HttpError::code(400, "CURSOR_INVALID"),
        HistoryFailure::Application(error) => templates::api_error(error),
    }
}

/** Giữ zero, null, quality và khoảng trống theo typed item, không dùng truthiness. */
fn item_value(item: HistoryItem, aggregate: Option<Aggregate>) -> Value {
    match item {
        HistoryItem::Raw(point) => {
            let value = match point.value {
                Some(StoredValue::Number(n)) => json!(n),
                Some(StoredValue::Boolean(b)) => json!(b),
                Some(StoredValue::Text(s)) => json!(s),
                None => Value::Null,
            };
            let quality = match point.quality {
                TelemetryQuality::Good => "GOOD",
                TelemetryQuality::Null => "NULL",
                TelemetryQuality::ServerTime => "SERVER_TIME",
            };
            let basis = match point.time_basis {
                TelemetryTimeBasis::Device => "DEVICE",
                TelemetryTimeBasis::Server => "SERVER",
            };
            json!({"pointId":point.point_id,"effectiveAt":point.effective_at,"observedAt":point.observed_at,
                "receivedAt":point.received_at,"value":value,"quality":quality,"timeBasis":basis})
        }
        HistoryItem::Bucket(window, bucket) => {
            json!({"bucketStart":window.starts_at,"bucketEnd":window.ends_at,
            "value":aggregate.and_then(|op|bucket.value(op)),"min":bucket.min,"max":bucket.max,"avg":bucket.avg,
            "count":bucket.count(),"nullCount":bucket.null_count,"gap":bucket.is_gap(),"partial":window.partial,
            "qualityCounts":{"GOOD":bucket.good_count,"NULL":bucket.null_count,"SERVER_TIME":bucket.server_time_count}})
        }
    }
}

/** GET scoped history, trả toàn series metadata và trang đã xác minh trước khi serializing. */
async fn history(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    query: Result<Query<QueryWire>, QueryRejection>,
) -> Result<Response, HttpError> {
    let (proof, workspace) = read_scope(&state, &headers).await?;
    let device = templates::exact_uuid(&id, "/id", 400)?;
    let Query(query) = query.map_err(|_| HttpError::validation(400, "", "FORMAT"))?;
    let range = HistoryRange::new(
        bound(query.from.as_deref(), "/from")?,
        bound(query.to.as_deref(), "/to")?,
    )
    .map_err(|e| failure(e.into()))?;
    let resolution = parse_resolution(query.resolution.as_deref())?;
    let aggregate = parse_aggregate(query.aggregate.as_deref())?;
    let stream = query
        .stream
        .ok_or_else(|| HttpError::validation(422, "/stream", "REQUIRED"))?;
    let limit = query
        .limit
        .as_deref()
        .unwrap_or("20")
        .parse::<usize>()
        .map_err(|_| HttpError::validation(422, "/limit", "FORMAT"))?;
    let filter = HistoryFilter {
        range,
        stream,
        resolution,
        aggregate,
    };
    let page = state
        .telemetry_history
        .page(
            &proof,
            workspace,
            device,
            filter,
            limit,
            |authority, filter, now| {
                decode(
                    &state.signing_key,
                    query.cursor.as_deref(),
                    authority,
                    device,
                    filter,
                    now,
                )
            },
        )
        .await
        .map_err(failure)?;
    let next_cursor = page
        .next
        .map(|c| encode(&state.signing_key, c, &page.scope, device, &page.filter))
        .transpose()?;
    let items: Vec<_> = page
        .items
        .into_iter()
        .map(|item| item_value(item, page.filter.aggregate))
        .collect();
    Ok(templates::json_response(
        StatusCode::OK,
        json!({"deviceId":device,
        "stream":page.filter.stream,"unit":page.unit,"resolution":resolution_name(page.filter.resolution),
        "aggregate":page.filter.aggregate.map(aggregate_name),"requestedRange":range_value(page.filter.range),
        "coverageRange":page.coverage.map(range_value),"retentionTruncated":page.coverage!=Some(page.filter.range),
        "snapshotAt":page.snapshot_at,"totalItems":page.total_items,"items":items,"nextCursor":next_cursor}),
    ))
}

/** Đọc đúng tên resolution từ query history và export, mặc định RAW. */
pub(super) fn parse_resolution(input: Option<&str>) -> Result<Resolution, HttpError> {
    Ok(match input.unwrap_or("RAW") {
        "RAW" => Resolution::Raw,
        "MINUTE" => Resolution::Minute,
        "HOUR" => Resolution::Hour,
        _ => return Err(HttpError::validation(422, "/resolution", "ENUM")),
    })
}

/** Đọc phép aggregate tùy chọn; service xác thực tương thích với resolution và kiểu stream. */
pub(super) fn parse_aggregate(input: Option<&str>) -> Result<Option<Aggregate>, HttpError> {
    Ok(match input {
        Some("min") => Some(Aggregate::Min),
        Some("max") => Some(Aggregate::Max),
        Some("avg") => Some(Aggregate::Avg),
        Some("count") => Some(Aggregate::Count),
        None => None,
        Some(_) => return Err(HttpError::validation(422, "/aggregate", "ENUM")),
    })
}
