//! HTTP 045 chỉ dùng Android bearer và DTO đã lọc; vault phải được composition cấp.

use super::{
    HttpError, HttpState, allowed_fields, no_store, read_json, require_empty_body, security,
    sessions, string_field,
};
use axum::{
    Json, Router,
    extract::{Path, Request, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{patch, post},
};
use iot_application::{
    error::ApplicationError,
    push_installations::{
        InstallationSelector, InstallationStatus, InstallationUpdate, PushPermission,
    },
};
use iot_domain::{
    idempotency::IdempotencyKey,
    identity::{ClientType, SecretString, SessionProof},
};
use serde_json::{Map, Value, json};
use uuid::Uuid;

/// Đăng ký ba route chính chủ; lookup chỉ lấy server ID ở PATCH/DELETE.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/me/push-installations", post(register))
        .route("/api/v1/me/push-test", post(admit_push_test))
        .route(
            "/api/v1/me/push-installations/{id}",
            patch(update).delete(disable),
        )
}

/**
 * Admit test chính chủ trong fixture opt-in, theo cap/idempotency và audit transaction.
 * Input: full Android session, workspace header, Idempotency-Key và client installation ID.
 * Output: 202 với notification ID đã lưu; không chứng minh provider nhận, OS hiển thị hay user đọc.
 */
async fn admit_push_test(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Result<Response, HttpError> {
    let proof = android_proof(&state, &headers).await?;
    let workspace = super::preferences::selected_workspace(&headers)?;
    if !state.fixture_push_test_admission || state.push_vault.is_none() {
        return Err(HttpError::code(503, "PUSH_UNAVAILABLE"));
    }
    let fields = read_json(request).await?;
    allowed_fields(&fields, &["installationId"])?;
    let installation = string_field(&fields, "installationId", "/installationId")?
        .parse::<Uuid>()
        .ok()
        .filter(|id| !id.is_nil())
        .ok_or_else(|| HttpError::validation(422, "/installationId", "FORMAT"))?;
    let key = security::single_header(&headers, "idempotency-key")?
        .and_then(IdempotencyKey::new)
        .ok_or_else(|| HttpError::validation(422, "/headers/Idempotency-Key", "FORMAT"))?;
    let correlation = Uuid::new_v4();
    let id = state
        .auth
        .admit_push_test(&proof, workspace, installation, &key, correlation)
        .await
        .map_err(|error| {
            let mapped = match error {
                ApplicationError::PushPermissionRequired => {
                    HttpError::code(409, "PUSH_PERMISSION_REQUIRED")
                }
                ApplicationError::PushInstallationDisabled => {
                    HttpError::code(409, "PUSH_INSTALLATION_DISABLED")
                }
                ApplicationError::PushPreferenceDisabled => {
                    HttpError::code(409, "PUSH_PREFERENCE_DISABLED")
                }
                ApplicationError::AuditUnavailable => HttpError::code(503, "AUDIT_UNAVAILABLE"),
                other => installation_error(other),
            };
            mapped.correlated(correlation)
        })?;
    let mut response = (StatusCode::ACCEPTED, Json(json!({"notificationId":id}))).into_response();
    no_store(&mut response);
    Ok(response)
}

/// POST Android kiểm full session trước khi parse registration và cấp proof mới nếu commit tạo hàng.
async fn register(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Result<Response, HttpError> {
    let proof = android_proof(&state, &headers).await?;
    let fields = read_json(request).await?;
    allowed_fields(
        &fields,
        &[
            "installationId",
            "platform",
            "appVersion",
            "token",
            "permissionStatus",
            "installationSequence",
        ],
    )?;
    let installation_id: Uuid = string_field(&fields, "installationId", "/installationId")?
        .parse()
        .ok()
        .filter(|id: &Uuid| !id.is_nil())
        .ok_or_else(|| HttpError::validation(422, "/installationId", "FORMAT"))?;
    if string_field(&fields, "platform", "/platform")? != "ANDROID" {
        return Err(HttpError::validation(422, "/platform", "FORMAT"));
    }
    let input = parse_update(&fields)?;
    if input.permission != Some(PushPermission::Granted)
        || input.token.is_none()
        || input.app_version.is_none()
    {
        return Err(HttpError::validation(422, "/", "FORMAT"));
    }
    write_installation(
        &state,
        &headers,
        &proof,
        InstallationSelector::Client(installation_id),
        input,
    )
    .await
}

/// PATCH chọn server ID và chỉ áp dụng fields hiện diện sau proof/session/sequence guard.
async fn update(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let proof = android_proof(&state, &headers).await?;
    let id = id
        .parse()
        .map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    let fields = read_json(request).await?;
    allowed_fields(
        &fields,
        &[
            "appVersion",
            "token",
            "permissionStatus",
            "installationSequence",
        ],
    )?;
    let input = parse_update(&fields)?;
    if fields.len() < 2 {
        return Err(HttpError::validation(422, "/", "REQUIRED"));
    }
    write_installation(
        &state,
        &headers,
        &proof,
        InstallationSelector::Server(id),
        input,
    )
    .await
}

/// DELETE bodyless chỉ thu hồi binding của đúng phiên hiện hành và không cần possession proof.
async fn disable(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let proof = android_proof(&state, &headers).await?;
    let id = id
        .parse()
        .map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    require_empty_body(request).await?;
    if state.push_vault.is_none() {
        return Err(HttpError::code(503, "PUSH_UNAVAILABLE"));
    }
    state
        .auth
        .delete_push_installation(&proof, id)
        .await
        .map_err(installation_error)?;
    let mut response = StatusCode::NO_CONTENT.into_response();
    no_store(&mut response);
    Ok(response)
}

/// Chỉ lấy candidate proof của full bearer, application xác minh client type thật dưới session lock.
async fn android_proof(state: &HttpState, headers: &HeaderMap) -> Result<SessionProof, HttpError> {
    let (proof, transport, session) = sessions::inspect(state, headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    if transport != ClientType::Android {
        return Err(HttpError::code(403, "FORBIDDEN"));
    }
    Ok(proof)
}

/// Parse sequence trong miền nguyên JSON an toàn, optional chỉ có nghĩa là field hoàn toàn vắng.
fn parse_update(fields: &Map<String, Value>) -> Result<InstallationUpdate, HttpError> {
    let sequence = fields
        .get("installationSequence")
        .and_then(Value::as_i64)
        .filter(|value| (1..=9_007_199_254_740_991).contains(value))
        .ok_or_else(|| HttpError::validation(422, "/installationSequence", "FORMAT"))?;
    let permission = fields
        .get("permissionStatus")
        .map(|value| {
            value
                .as_str()
                .and_then(PushPermission::parse)
                .ok_or_else(|| HttpError::validation(422, "/permissionStatus", "FORMAT"))
        })
        .transpose()?;
    let app_version = optional_text(fields, "appVersion", "/appVersion")?;
    let token = optional_text(fields, "token", "/token")?.map(SecretString::new);
    Ok(InstallationUpdate {
        sequence,
        token,
        permission,
        app_version,
    })
}

/// Đọc field chuỗi tùy chọn, từ chối null, rỗng và ký tự điều khiển mà không log nội dung.
fn optional_text(
    fields: &Map<String, Value>,
    key: &str,
    path: &'static str,
) -> Result<Option<String>, HttpError> {
    fields
        .get(key)
        .map(|value| {
            value
                .as_str()
                .filter(|value| !value.trim().is_empty() && !value.chars().any(char::is_control))
                .map(str::to_owned)
                .ok_or_else(|| HttpError::validation(422, path, "FORMAT"))
        })
        .transpose()
}

/// Chuyển intent strict cho use case; khóa vault thiếu trả unavailable trước khi ghi token.
async fn write_installation(
    state: &HttpState,
    headers: &HeaderMap,
    session: &SessionProof,
    selector: InstallationSelector,
    intent: InstallationUpdate,
) -> Result<Response, HttpError> {
    let possession = security::single_header(headers, "x-installation-proof")?;
    let vault = state
        .push_vault
        .as_deref()
        .ok_or_else(|| HttpError::code(503, "PUSH_UNAVAILABLE"))?;
    let (installation, proof) = state
        .auth
        .update_push_installation(session, vault, selector, possession, intent)
        .await
        .map_err(installation_error)?;
    Ok(installation_response(installation, proof))
}

/// Chiếu DTO allowlist; token không có mặt kể cả 201, proof chỉ đi cùng create đã commit.
fn installation_response(status: InstallationStatus, proof: Option<SecretString>) -> Response {
    let mut body = json!({
        "id":status.id, "installationId":status.client_id, "platform":"ANDROID",
        "permissionStatus":status.permission.as_str(), "enabled":status.enabled,
        "appVersion":status.app_version, "lastAcceptedSequence":status.sequence,
        "lastRegisteredAt":status.last_registered_at,"updatedAt":status.updated_at,
    });
    let http_status = if let Some(proof) = proof {
        body["installationProof"] = json!(proof.expose());
        StatusCode::CREATED
    } else {
        StatusCode::OK
    };
    let mut response = (http_status, Json(body)).into_response();
    no_store(&mut response);
    response
}

/// Ánh xạ lỗi hữu hạn từ use case; không chiếu owner/digest/token hoặc thông báo lỗi raw.
fn installation_error(error: ApplicationError) -> HttpError {
    match error {
        ApplicationError::PushInstallationStale => {
            HttpError::code(409, "PUSH_INSTALLATION_STALE_UPDATE")
        }
        ApplicationError::PushInstallationSequenceConflict => {
            HttpError::code(409, "PUSH_INSTALLATION_SEQUENCE_CONFLICT")
        }
        ApplicationError::PushTokenConflict => HttpError::code(409, "PUSH_TOKEN_CONFLICT"),
        ApplicationError::PushUnavailable => HttpError::code(503, "PUSH_UNAVAILABLE"),
        other => sessions::session_admission_error(other),
    }
}
