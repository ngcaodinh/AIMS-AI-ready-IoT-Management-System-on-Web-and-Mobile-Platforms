//! HTTP preference chính chủ với precondition riêng cho profile và workspace.

use super::{
    HttpError, HttpState, allowed_fields, no_store, read_json, security, sessions, string_field,
};
use axum::{
    Json, Router,
    extract::{Request, State},
    http::{HeaderMap, HeaderValue},
    response::{IntoResponse, Response},
    routing::{get, patch},
};
use iot_application::error::ApplicationError;
use iot_domain::preferences::{
    DisplayTimezone, PushSeverity, WorkspacePushPreference, WorkspacePushPreferencePatch,
};
use serde_json::{Value, json};
use uuid::Uuid;

/// Lắp endpoint chính chủ vào router phiên để dùng cùng bảo vệ cookie và bearer.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/me/preferences", patch(patch_profile))
        .route(
            "/api/v1/me/workspace-notification-preferences",
            get(get_workspace_push).patch(patch_workspace_push),
        )
}

/**
 * Đổi múi giờ của account hiện hành qua CAS và audit cùng transaction.
 * Input
 * Param: state — dịch vụ phiên và profile.
 * Param: headers — phiên, Web CSRF và revision của preference.
 * Param: request — JSON chỉ chứa múi giờ hiển thị.
 * Output: projection timezone/revision sau commit và ETag của projection.
 * Errors: phiên, schema, múi giờ, precondition hoặc audit.
 */
async fn patch_profile(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Result<Response, HttpError> {
    let (proof, transport, session) = sessions::inspect(&state, &headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    sessions::check_mutation(&state, &headers, transport, &session)?;
    let fields = read_json(request).await?;
    allowed_fields(&fields, &["displayTimezone"])?;
    let timezone = DisplayTimezone::new(string_field(
        &fields,
        "displayTimezone",
        "/displayTimezone",
    )?)
    .ok_or_else(|| HttpError::code(422, "TIMEZONE_INVALID"))?;
    let revision = super::members::member_if_match(&headers)?;
    let correlation_id = Uuid::new_v4();
    let updated = state
        .auth
        .update_preferences(&proof, &timezone, revision, correlation_id)
        .await
        .map_err(|error| preference_error(error).correlated(correlation_id))?;
    let mut response = Json(json!({
        "displayTimezone": updated.display_timezone,
        "preferencesRevision": updated.revision
    }))
    .into_response();
    response.headers_mut().insert(
        "etag",
        HeaderValue::from_str(&format!("\"{}\"", updated.revision))
            .map_err(|_| HttpError::unavailable())?,
    );
    no_store(&mut response);
    Ok(response)
}

/**
 * Chiếu lỗi preference đã lọc, chỉ trả revision hiện hành cho xung đột CAS.
 * Input
 * Param: error — lỗi do transaction chính chủ trả về.
 * Output: status và mã lỗi cố định, không phản chiếu dữ liệu cá nhân.
 */
fn preference_error(error: ApplicationError) -> HttpError {
    match error {
        ApplicationError::PreferenceRevisionConflict { current_revision } => HttpError {
            details: json!({"currentRevision":current_revision}),
            ..HttpError::code(412, "VERSION_CONFLICT")
        },
        ApplicationError::TimezoneInvalid => HttpError::code(422, "TIMEZONE_INVALID"),
        ApplicationError::AuditUnavailable => HttpError::code(503, "AUDIT_UNAVAILABLE"),
        other => sessions::session_admission_error(other),
    }
}

/**
 * Đọc preference của thành viên hiện hành, kể cả default ảo khi chưa opt-in.
 * Input
 * Param: state — dịch vụ xác thực và đọc preference.
 * Param: headers — session, context Web và tenant selector.
 * Output: projection chỉ chứa preference, không chứa installation hoặc permission.
 * Errors: phiên, workspace, membership hoặc storage.
 */
async fn get_workspace_push(
    State(state): State<HttpState>,
    headers: HeaderMap,
) -> Result<Response, HttpError> {
    let (proof, _, session) = sessions::inspect(&state, &headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    let workspace_id = selected_workspace(&headers)?;
    let preference = state
        .auth
        .workspace_push_preference(&proof, workspace_id, None)
        .await
        .map_err(preference_error)?;
    Ok(workspace_push_response(workspace_id, &preference))
}

/**
 * Cập nhật một hoặc hai trường preference theo workspace, áp CAS trước khi ghi audit.
 * Input
 * Param: state — dịch vụ xác thực và transaction preference.
 * Param: headers — session, CSRF Web, tenant selector và If-Match.
 * Param: request — strict JSON, chỉ chấp nhận hai trường cài đặt được duyệt.
 * Output: projection mới sau commit, gồm effectiveAt theo clock của DB.
 * Errors: quyền, schema, CAS, audit hoặc storage.
 */
async fn patch_workspace_push(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Result<Response, HttpError> {
    let (proof, transport, session) = sessions::inspect(&state, &headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    sessions::check_mutation(&state, &headers, transport, &session)?;
    let workspace_id = selected_workspace(&headers)?;
    // Quyền tenant được xác minh trước validation và được kiểm lại dưới fence khi CAS.
    state
        .auth
        .admit_workspace(&proof, workspace_id, false)
        .await
        .map_err(preference_error)?;
    let fields = read_json(request).await?;
    allowed_fields(&fields, &["pushEnabled", "minSeverity"])?;
    if fields.is_empty() {
        return Err(HttpError::validation(422, "/", "REQUIRED"));
    }
    let push_enabled = match fields.get("pushEnabled") {
        Some(Value::Bool(value)) => Some(*value),
        None => None,
        _ => return Err(HttpError::validation(422, "/pushEnabled", "TYPE")),
    };
    let min_severity = match fields.get("minSeverity") {
        Some(Value::String(value)) => Some(
            PushSeverity::parse(value)
                .ok_or_else(|| HttpError::validation(422, "/minSeverity", "FORMAT"))?,
        ),
        None => None,
        _ => return Err(HttpError::validation(422, "/minSeverity", "TYPE")),
    };
    let patch = WorkspacePushPreferencePatch {
        push_enabled,
        min_severity,
    };
    let revision = super::members::revision_if_match(&headers, true)?;
    let correlation_id = Uuid::new_v4();
    let updated = state
        .auth
        .workspace_push_preference(
            &proof,
            workspace_id,
            Some((&patch, revision, correlation_id)),
        )
        .await
        .map_err(|error| preference_error(error).correlated(correlation_id))?;
    Ok(workspace_push_response(workspace_id, &updated))
}

/**
 * Parse tenant selector mà không cấp quyền truy cập.
 * Input
 * Param: headers — header mạng có thể vắng hoặc không phải UUID.
 * Output: workspace UUID, hoặc 400 khi thiếu/sai định dạng.
 */
pub(super) fn selected_workspace(headers: &HeaderMap) -> Result<Uuid, HttpError> {
    security::single_header(headers, "x-workspace-id")?
        .ok_or_else(|| HttpError::code(400, "WORKSPACE_REQUIRED"))?
        .parse()
        .map_err(|_| HttpError::validation(400, "/workspaceId", "FORMAT"))
}

/**
 * Chiếu đúng DTO preference workspace; thêm no-store cho cả read và write.
 * Input
 * Param: workspace_id — tenant đã authorize.
 * Param: preference — snapshot hiện hành hoặc snapshot ảo revision 0.
 * Output: JSON allowlist và UTC effectiveAt hoặc null.
 */
fn workspace_push_response(workspace_id: Uuid, preference: &WorkspacePushPreference) -> Response {
    let mut response = Json(json!({
        "workspaceId": workspace_id,
        "pushEnabled": preference.push_enabled,
        "minSeverity": preference.min_severity.as_str(),
        "revision": preference.revision,
        "effectiveAt": preference.effective_at,
    }))
    .into_response();
    no_store(&mut response);
    response
}
