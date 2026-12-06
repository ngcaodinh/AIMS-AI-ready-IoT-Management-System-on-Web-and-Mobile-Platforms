//! FEAT-TN-038: ACK và resolve có response riêng, không đụng Notification.readAt.

use super::{
    HttpError, HttpState,
    templates::{exact_uuid, json_response, scope},
};
use axum::{
    Router,
    body::to_bytes,
    extract::{Path, Request, State},
    http::{StatusCode, header::CONTENT_TYPE},
    response::Response,
    routing::post,
};
use iot_application::event_mutation::EventMutationSnapshot;
use iot_domain::event::{EventOperation, ResolutionReason};
use serde::Deserialize;
use serde_json::json;
use uuid::Uuid;

// Giới hạn transport cho JSON có tối đa 500 Unicode code point sau chuẩn hóa.
const MAX_RESOLVE_BYTES: usize = 8192;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ResolveInput {
    reason: String,
}

/// Mount các mutation Event trong composition lab để kiểm provider trước rollout.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/events/{id}/ack", post(acknowledge))
        .route("/api/v1/events/{id}/resolve", post(resolve))
}

/**
 * ACK bodyless cho Event có resource permission hiện hành; không đọc hay sửa inbox.
 * Input: state/request chứa session workspace và CSRF; id là locator Event.
 * Output: transition committed hoặc replay 200, lỗi validation/scope trỏ actor hiện hành.
 */
async fn acknowledge(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let admitted = scope(&state, request.headers(), true).await?;
    let event_id = exact_uuid(&id, "/id", 400)?;
    if to_bytes(request.into_body(), 0).await.is_err() {
        return Err(HttpError::validation(422, "/", "UNSUPPORTED_VALUE"));
    }
    let correlation = Uuid::new_v4();
    let (snapshot, idempotent) = state
        .auth
        .transition_event(
            &admitted.proof,
            admitted.workspace_id,
            event_id,
            &EventOperation::Acknowledge,
            correlation,
        )
        .await
        .map_err(|error| HttpError::from(error).correlated(correlation))?;
    Ok(mutation_response(snapshot, idempotent, correlation))
}

/**
 * Resolve một lần từ OPEN/ACKNOWLEDGED sau session/workspace/CSRF check.
 * Input: state, id và request chứa duy nhất lý do resolve; actor và giờ đến từ server.
 * Output: projection của winner; retry hợp lệ lý do khác vẫn giữ reason ban đầu.
 */
async fn resolve(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let admitted = scope(&state, request.headers(), true).await?;
    let event_id = exact_uuid(&id, "/id", 400)?;
    let content_type = request
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|value| value.to_str().ok());
    if !content_type.is_some_and(|value| {
        value
            .split(';')
            .next()
            .is_some_and(|media| media.trim().eq_ignore_ascii_case("application/json"))
    }) {
        return Err(reason_invalid());
    }
    let body = to_bytes(request.into_body(), MAX_RESOLVE_BYTES)
        .await
        .map_err(|_| reason_invalid())?;
    let input: ResolveInput = serde_json::from_slice(&body).map_err(|_| reason_invalid())?;
    let reason = ResolutionReason::parse(&input.reason).ok_or_else(reason_invalid)?;
    let correlation = Uuid::new_v4();
    let (snapshot, idempotent) = state
        .auth
        .transition_event(
            &admitted.proof,
            admitted.workspace_id,
            event_id,
            &EventOperation::Resolve(reason),
            correlation,
        )
        .await
        .map_err(|error| HttpError::from(error).correlated(correlation))?;
    Ok(mutation_response(snapshot, idempotent, correlation))
}

/// Mã lỗi lý do không lặp lại nội dung chưa tin cậy từ request.
fn reason_invalid() -> HttpError {
    HttpError::code(422, "EVENT_REASON_INVALID")
}

/// Chiếu đúng các trường Mutation v1; không lộ inbox khác, target fanout hoặc RuleRuntime.
fn mutation_response(
    snapshot: EventMutationSnapshot,
    idempotent: bool,
    correlation: Uuid,
) -> Response {
    json_response(
        StatusCode::OK,
        json!({
            "schemaVersion": 1,
            "eventId": snapshot.event_id,
            "state": snapshot.state.as_str(),
            "acknowledgedAt": snapshot.acknowledged_at,
            "acknowledgedBy": snapshot.acknowledged_by,
            "resolvedAt": snapshot.resolved_at,
            "resolvedBy": snapshot.resolved_by,
            "resolutionReason": snapshot.resolution_reason,
            "revision": snapshot.revision,
            "updatedAt": snapshot.updated_at,
            "correlationId": correlation,
            "idempotent": idempotent,
        }),
    )
}
