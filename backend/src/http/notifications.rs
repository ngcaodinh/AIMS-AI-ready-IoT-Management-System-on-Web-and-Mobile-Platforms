//! Chỉ mở mục đã có theo chính chủ; không mount list/event producer hoặc xử lý payload như authority.

use super::{
    HttpError, HttpState, no_store, preferences::selected_workspace, require_empty_body, sessions,
};
use axum::{
    Json, Router,
    extract::{Path, Request, State},
    http::HeaderMap,
    response::{IntoResponse, Response},
    routing::{get, post},
};
use iot_application::{
    error::ApplicationError,
    notifications::{NotificationSnapshot, NotificationTarget},
};
use serde_json::{Value, json};
use uuid::Uuid;

/// Đăng ký detail và read riêng, không dùng Event route hoặc quyền Admin như inbox capability.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/notifications/{id}", get(detail))
        .route("/api/v1/notifications/{id}/read", post(read))
}

/// GET resolve notification bằng phiên và workspace selector; không dùng target do client truyền.
async fn detail(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let (proof, _, session) = sessions::inspect(&state, &headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    let workspace_id = selected_workspace(&headers)?;
    let id = id
        .parse()
        .map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    let (recipient, notification) = state
        .auth
        .notification(&proof, workspace_id, id, None)
        .await
        .map_err(sessions::session_admission_error)?;
    Ok(notification_response(
        workspace_id,
        recipient,
        &notification,
    ))
}

/// POST bodyless áp CSRF khi Web và đánh dấu read một lần trong cùng scope đã kiểm.
async fn read(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let (proof, transport, session) = sessions::inspect(&state, &headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    sessions::check_mutation(&state, &headers, transport, &session)?;
    let workspace_id = selected_workspace(&headers)?;
    let id = id
        .parse()
        .map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    require_empty_body(request).await?;
    let correlation = Uuid::new_v4();
    let (recipient, notification) = state
        .auth
        .notification(&proof, workspace_id, id, Some(correlation))
        .await
        .map_err(|error| match error {
            ApplicationError::AuditUnavailable => {
                HttpError::code(503, "AUDIT_UNAVAILABLE").correlated(correlation)
            }
            other => sessions::session_admission_error(other).correlated(correlation),
        })?;
    Ok(notification_response(
        workspace_id,
        recipient,
        &notification,
    ))
}

/// Serialize discriminated NotificationDTO, URL/action/provider/binding không đi vào projection.
fn notification_response(
    workspace_id: Uuid,
    recipient: Uuid,
    notification: &NotificationSnapshot,
) -> Response {
    let mut response =
        Json(notification_wire(workspace_id, recipient, notification)).into_response();
    no_store(&mut response);
    response
}

/// Chiếu một NotificationDTO giống nhau cho list, detail và read; push status chỉ có trên PUSH_TEST.
pub(super) fn notification_wire(
    workspace_id: Uuid,
    recipient: Uuid,
    notification: &NotificationSnapshot,
) -> Value {
    let (kind, route, target) = match notification.target {
        NotificationTarget::Event(id) => ("EVENT", "EVENT", id),
        NotificationTarget::Device(id) => ("EVENT", "DEVICE", id),
        NotificationTarget::Execution(id) => ("EVENT", "EXECUTION", id),
        NotificationTarget::PushTest(id) => ("PUSH_TEST", "NOTIFICATION", id),
    };
    let mut wire = json!({
        "schemaVersion":1,"kind":kind,"workspaceId":workspace_id,
        "notificationId":notification.id,"eventId":notification.event_id,"recipientId":recipient,
        "text":notification.text,"target":{"type":route,"id":target},
        "createdAt":notification.created_at,"readAt":notification.read_at,
        "revision":notification.revision(),"updatedAt":notification.read_at.unwrap_or(notification.created_at)
    });
    if let Some(status) = &notification.push_test_status {
        let mut body = json!({"status":status.status,"attemptCount":status.attempt_count,"updatedAt":status.updated_at});
        if let Some(reason) = &status.reason_code {
            body["reasonCode"] = json!(reason);
        }
        wire["pushTestStatus"] = body;
    }
    wire
}
