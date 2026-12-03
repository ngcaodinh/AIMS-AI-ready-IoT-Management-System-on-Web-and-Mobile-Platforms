//! GET CommandDTO cho session scoped, chỉ đọc snapshot đã commit.

use axum::{
    Router,
    extract::{Path, State},
    http::{HeaderMap, HeaderValue, StatusCode, header},
    middleware,
    response::Response,
    routing::get,
};
use chrono::SecondsFormat;
use iot_application::command_read::RequestedValue;
use serde_json::json;

use super::{HttpError, HttpState, telemetry, templates};

/// Đăng ký GET lab với cache policy của wire v1, kể cả lỗi.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/commands/{id}", get(command))
        .layer(middleware::map_response(private_response))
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
    let requested = match row.requested {
        RequestedValue::Number(value) => json!(value),
        RequestedValue::Boolean(value) => json!(value),
        RequestedValue::Text(value) => json!(value),
    };
    Ok(templates::json_response(
        StatusCode::OK,
        json!({
            "id":row.id, "workspaceId":row.workspace_id, "deviceId":row.device_id,
            "actuatorKey":row.actuator_key, "type":"SET_VALUE", "source":row.source,
            "state":row.state, "outcome":row.outcome, "requestedValue":requested, "reported":null,
            "issuedAt":row.issued_at.to_rfc3339_opts(SecondsFormat::AutoSi,true),
            "expiresAt":row.expires_at.to_rfc3339_opts(SecondsFormat::AutoSi,true), "revision":row.revision,
            "resultCode":null, "acceptedAt":null,
            "completedAt":row.completed_at.map(|time| time.to_rfc3339_opts(SecondsFormat::AutoSi,true)),
            "resultReceivedAt":null, "observedAt":null, "provenance":null,
            "resolutionStatus":"UNRESOLVED", "resolutionReason":null, "resolvedBy":null, "resolvedAt":null,
            "manualObservation":null, "lateEvidence":[]
        }),
    ))
}
