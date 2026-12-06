//! GET CommandDTO cho session scoped, chỉ đọc snapshot đã commit.

use axum::{
    Router,
    body::to_bytes,
    extract::{Path, Request, State},
    http::{HeaderMap, HeaderValue, StatusCode, header},
    middleware,
    response::Response,
    routing::{get, post},
};
use chrono::{DateTime, SecondsFormat, Utc};
use iot_application::command_admission::{AdmissionKey, CommandAdmissionError};
use iot_application::command_read::{
    AcknowledgementError, CommandLedgerRead, RequestedValue, UnknownAcknowledgement,
};
use iot_domain::template::StreamValue;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

use crate::device_messages::{
    AcknowledgeUnknownRequest, CommandIntentKey, SetValueRequest, valid_idempotency_key,
};

use super::{HttpError, HttpState, owner_config, telemetry, templates};

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct FixtureResultProjection {
    reported: Option<BTreeMap<String, bool>>,
    result_code: Option<String>,
    accepted_at: Option<DateTime<Utc>>,
    observed_at: Option<DateTime<Utc>>,
    result_received_at: Option<DateTime<Utc>>,
    resolution_status: Option<String>,
    resolution_reason: Option<String>,
    resolved_by: Option<uuid::Uuid>,
    resolved_at: Option<DateTime<Utc>>,
    manual_observation: Option<serde_json::Value>,
    #[serde(default)]
    late_evidence: Vec<serde_json::Value>,
}

/// Đăng ký GET lab với cache policy của wire v1, kể cả lỗi.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/commands/{id}", get(command))
        .route(
            "/api/v1/commands/{id}/acknowledge-unknown",
            post(acknowledge),
        )
        .route("/api/v1/devices/{id}/commands", post(admission))
        .route("/api/v1/devices/{id}/commands/lookup", get(lookup))
        .layer(middleware::map_response(private_response))
}

/// Resolve the current session and the original admission from its canonical intent.
async fn admission(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers();
    let scope = templates::scope(&state, headers, true).await?;
    let device = templates::exact_uuid(&id, "/path/id", 400)?;
    let key = intent_key(headers, device)?;
    let bytes = command_body(request).await?;
    let (intent, digest) = SetValueRequest::parse_with_hash(&bytes)
        .map_err(|_| HttpError::code(422, "COMMAND_INVALID"))?;
    let original = state
        .command_admission
        .replay_or_deny(
            &scope.proof,
            scope.workspace_id,
            device,
            &intent.key,
            &intent.value,
            &AdmissionKey {
                route: &key.route,
                key_digest: &key.digest,
                request_digest: &digest,
            },
        )
        .await
        .map_err(|error| match error {
            CommandAdmissionError::Application(error) => templates::api_error(error),
            CommandAdmissionError::InvalidCapability => HttpError::code(422, "COMMAND_INVALID"),
            CommandAdmissionError::KeyExpired => HttpError::code(409, "IDEMPOTENCY_KEY_EXPIRED"),
            CommandAdmissionError::State => HttpError::code(409, "DEVICE_STATE_CONFLICT"),
            CommandAdmissionError::Maintenance => HttpError::code(409, "DEVICE_MAINTENANCE"),
            CommandAdmissionError::Offline => HttpError::code(409, "DEVICE_OFFLINE"),
            CommandAdmissionError::ClockUnsynced => HttpError::code(409, "CLOCK_UNSYNCED"),
            CommandAdmissionError::Busy => HttpError::code(409, "DEVICE_BUSY"),
        })?;
    let requested = match intent.value {
        StreamValue::Number(value) => json!(value.finite_float()),
        StreamValue::Boolean(value) => json!(value),
        StreamValue::Text(value) => json!(value),
    };
    Ok(templates::json_response(
        StatusCode::ACCEPTED,
        json!({
            "id":original.command, "workspaceId":scope.workspace_id, "deviceId":device,
            "actuatorKey":intent.key, "type":"SET_VALUE", "source":"MANUAL",
            "state":"ADMITTED", "outcome":"PENDING", "requestedValue":requested, "reported":null,
            "issuedAt":original.issued_at.to_rfc3339_opts(SecondsFormat::AutoSi,true),
            "expiresAt":original.expires_at.to_rfc3339_opts(SecondsFormat::AutoSi,true),
            "revision":1, "resultCode":null, "acceptedAt":null, "completedAt":null,
            "resultReceivedAt":null, "observedAt":null, "provenance":null,
            "resolutionStatus":"UNRESOLVED", "resolutionReason":null, "resolvedBy":null, "resolvedAt":null,
            "manualObservation":null, "lateEvidence":[]
        }),
    ))
}

/// Đọc body JSON có giới hạn vận chuyển trước parser wire hẹp của Command.
async fn command_body(request: Request) -> Result<axum::body::Bytes, HttpError> {
    let mime = super::security::single_header(request.headers(), "content-type")?.unwrap_or("");
    if !mime
        .split(';')
        .next()
        .is_some_and(|value| value.trim().eq_ignore_ascii_case("application/json"))
    {
        return Err(HttpError::validation(415, "", "CONTENT_TYPE"));
    }
    to_bytes(request.into_body(), 65_536)
        .await
        .map_err(|_| HttpError::validation(413, "", "BODY_TOO_LARGE"))
}

/// Đọc đúng một Idempotency-Key và giữ namespace POST cho cả admission lẫn lookup.
fn intent_key(headers: &HeaderMap, device: uuid::Uuid) -> Result<CommandIntentKey, HttpError> {
    CommandIntentKey::parse(device, idempotency_key(headers)?)
        .ok_or_else(|| HttpError::code(400, "IDEMPOTENCY_KEY_INVALID"))
}

/// Từ chối khóa vắng, trùng hoặc sai định dạng trước khi tính digest.
fn idempotency_key(headers: &HeaderMap) -> Result<&str, HttpError> {
    let mut fields = headers.get_all("idempotency-key").iter();
    fields
        .next()
        .ok_or_else(|| HttpError::code(400, "IDEMPOTENCY_KEY_REQUIRED"))?
        .to_str()
        .ok()
        .filter(|value| valid_idempotency_key(value))
        .filter(|_| fields.next().is_none())
        .ok_or_else(|| HttpError::code(400, "IDEMPOTENCY_KEY_INVALID"))
}

/// Xác nhận UNKNOWN của đúng Command qua CAS/idempotency và trả DTO snapshot đã commit.
async fn acknowledge(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let scope = templates::scope(&state, request.headers(), true).await?;
    let command = templates::exact_uuid(&id, "/path/id", 400)?;
    let revision = owner_config::if_match(request.headers(), 9_007_199_254_740_991)?;
    let key_digest = Sha256::digest(idempotency_key(request.headers())?.as_bytes()).into();
    let body = command_body(request).await?;
    let (acknowledgement, request_digest) = AcknowledgeUnknownRequest::parse_with_hash(&body)
        .map_err(|_| HttpError::validation(422, "", "FORMAT"))?;
    let observation = acknowledgement.observed_value.map(|value| match value {
        StreamValue::Number(number) => number.json_number().to_owned(),
        StreamValue::Boolean(value) => value.to_string(),
        StreamValue::Text(value) => json!(value).to_string(),
    });
    let snapshot = state
        .command_read
        .acknowledge(
            &scope.proof,
            scope.workspace_id,
            UnknownAcknowledgement {
                command,
                revision,
                key_digest: &key_digest,
                request_digest: &request_digest,
                reason: &acknowledgement.reason,
                observation_json: observation.as_deref(),
            },
        )
        .await
        .map_err(acknowledgement_error)?;
    let body: serde_json::Value =
        serde_json::from_str(&snapshot).map_err(|_| HttpError::unavailable())?;
    Ok(templates::json_response(StatusCode::OK, body))
}

/// Giữ mã lỗi OpenAPI cố định; chỉ phản hồi currentRevision từ CAS đã authorize.
fn acknowledgement_error(error: AcknowledgementError) -> HttpError {
    match error {
        AcknowledgementError::Application(error) => templates::api_error(error),
        AcknowledgementError::VersionConflict(revision) => HttpError {
            details: json!({"currentRevision": revision}),
            ..HttpError::code(412, "VERSION_CONFLICT")
        },
        AcknowledgementError::KeyExpired => HttpError::code(409, "IDEMPOTENCY_KEY_EXPIRED"),
        AcknowledgementError::NotUnknown => HttpError::code(409, "COMMAND_NOT_UNKNOWN"),
        AcknowledgementError::AlreadyResolved => HttpError::code(409, "COMMAND_ALREADY_RESOLVED"),
        AcknowledgementError::InvalidObservation => {
            HttpError::validation(422, "/observedValue", "INCOMPATIBLE")
        }
    }
}

/// Tra cứu ý định đã commit với scope hiện hành mà không thay đổi admission hay TTL.
async fn lookup(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Result<Response, HttpError> {
    let scope = templates::scope(&state, &headers, false).await?;
    let device = templates::exact_uuid(&id, "/path/id", 400)?;
    let key = intent_key(&headers, device)?;
    let row = state
        .command_read
        .lookup(
            &scope.proof,
            scope.workspace_id,
            device,
            &key.route,
            &key.digest,
        )
        .await
        .map_err(templates::api_error)?
        .ok_or_else(|| HttpError::code(404, "COMMAND_INTENT_NOT_FOUND"))?;
    command_response(row)
}

/// Param: response — kết quả protected, không cache ở browser hoặc proxy.
async fn private_response(mut response: Response) -> Response {
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    response
}

/// Param: state, id, headers — session đầy đủ, workspace và selector Command.
async fn command(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Result<Response, HttpError> {
    if headers.contains_key(header::AUTHORIZATION)
        && headers.get_all(header::COOKIE).iter().any(|value| {
            value.to_str().is_ok_and(|cookie| {
                cookie
                    .split(';')
                    .any(|part| part.trim().starts_with("iot_session="))
            })
        })
    {
        return Err(HttpError::code(400, "AUTH_AMBIGUOUS"));
    }
    let (proof, workspace) = telemetry::read_scope(&state, &headers).await?;
    let id = templates::exact_uuid(&id, "/path/id", 400)?;
    let row = state
        .command_read
        .get(&proof, workspace, id)
        .await
        .map_err(templates::api_error)?;
    command_response(row)
}

/// Serialize current ledger đã authorize cho GET và lookup bằng cùng DTO.
fn command_response(row: CommandLedgerRead) -> Result<Response, HttpError> {
    let requested = match row.requested {
        RequestedValue::Number(value) => json!(value),
        RequestedValue::Boolean(value) => json!(value),
        RequestedValue::Text(value) => json!(value),
    };
    // Routine lab chỉ chiếu dữ kiện allowlist; ứng dụng không đọc snapshot receipt thô.
    let result: FixtureResultProjection = row
        .fixture_result
        .as_deref()
        .map(serde_json::from_str)
        .transpose()
        .map_err(|_| HttpError::code(503, "SERVICE_UNAVAILABLE"))?
        .unwrap_or_default();
    let provenance = result.reported.as_ref().map(|_| "DEVICE_RESULT");
    Ok(templates::json_response(
        StatusCode::OK,
        json!({
            "id":row.id, "workspaceId":row.workspace_id, "deviceId":row.device_id,
            "actuatorKey":row.actuator_key, "type":"SET_VALUE", "source":row.source,
            "state":row.state, "outcome":row.outcome, "requestedValue":requested, "reported":result.reported,
            "issuedAt":row.issued_at.to_rfc3339_opts(SecondsFormat::AutoSi,true),
            "expiresAt":row.expires_at.to_rfc3339_opts(SecondsFormat::AutoSi,true), "revision":row.revision,
            "resultCode":result.result_code, "acceptedAt":result.accepted_at,
            "completedAt":row.completed_at.map(|time| time.to_rfc3339_opts(SecondsFormat::AutoSi,true)),
            "resultReceivedAt":result.result_received_at, "observedAt":result.observed_at, "provenance":provenance,
            "resolutionStatus":result.resolution_status.as_deref().unwrap_or("UNRESOLVED"),
            "resolutionReason":result.resolution_reason,"resolvedBy":result.resolved_by,"resolvedAt":result.resolved_at,
            "manualObservation":result.manual_observation,"lateEvidence":result.late_evidence
        }),
    ))
}
