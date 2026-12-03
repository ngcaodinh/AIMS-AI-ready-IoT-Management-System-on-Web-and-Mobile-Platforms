//! HTTP M2 cho lời mời workspace, giữ cùng session và quyền hiện hành với 003.

use super::{HttpError, HttpState, no_store, security, sessions};
use axum::{
    Json, Router,
    extract::{Path, Query, RawQuery, Request, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{delete, get},
};
use chrono::{DateTime, Utc};
use iot_application::{
    auth_read::SessionInspection,
    error::ApplicationError,
    invitation_ports::{InvitationMutationError, InvitationRevision},
};
use iot_domain::{
    idempotency::IdempotencyKey,
    identity::SessionProof,
    invitation_management::{
        InvitationCursor, InvitationStatus, InvitationView, WorkspaceInvitationIssue,
    },
    workspace::WorkspaceRole,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;
use uuid::Uuid;

const CURSOR_SCOPE: &[u8] = b"workspace-invitations-v1:";
const CURSOR_AUTHORITY: &[u8] = b"workspace-invitations-authority-v1:";
const INVITATION_SORT: &str = "ISSUED_AT_DESC_ID_DESC";
const USED_INVITATION_MESSAGE: &str = "Không thể thu hồi lời mời đã được sử dụng.";

/// Trang đầu mặc định PENDING, tiếp tục bằng cursor đã ký và cùng filter.
struct InvitationQuery {
    status: InvitationStatus,
    limit: i64,
    cursor: Option<String>,
}

/// Payload phân trang không mang email, token, digest, hoặc grant gốc.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SignedInvitationCursor {
    user_id: Uuid,
    workspace_id: Uuid,
    status: String,
    sort: String,
    limit: i64,
    issued_at: DateTime<Utc>,
    invitation_id: Uuid,
    authority_tag: String,
    expires_at: i64,
}

/// Đăng ký ba thao tác quản trị của M2 dưới workspace trên path.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route(
            "/api/v1/workspaces/{id}/invitations",
            get(list).post(create),
        )
        .route(
            "/api/v1/workspaces/{id}/invitations/{invitationId}",
            delete(revoke),
        )
}

/// Đặt request vào session 001 full, và kiểm origin/CSRF cho mutation dùng cookie.
async fn full_session(
    state: &HttpState,
    headers: &HeaderMap,
    mutation: bool,
) -> Result<(SessionProof, SessionInspection), HttpError> {
    let (proof, transport, session) =
        sessions::inspect_metadata_admission(state, headers, async |proof, transport| {
            state
                .auth
                .inspect_session_with_context_error(proof, transport, false)
                .await
        })
        .await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    if mutation {
        sessions::check_mutation(state, headers, transport, &session)?;
    }
    Ok((proof, session))
}

/// Dùng workspace từ path, từ chối selector phụ sai hoặc không cùng tenant.
fn scoped_workspace(path: &str, headers: &HeaderMap) -> Result<Uuid, HttpError> {
    let workspace =
        Uuid::parse_str(path).map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    if let Some(header) = security::single_header(headers, "x-workspace-id")? {
        let selected = Uuid::parse_str(header)
            .map_err(|_| HttpError::validation(400, "/headers/X-Workspace-Id", "FORMAT"))?;
        if selected != workspace {
            return Err(HttpError::code(403, "WORKSPACE_MISMATCH"));
        }
    }
    Ok(workspace)
}

/// Giữ đúng một key FEAT018 16–128 byte ASCII hiển thị, phân biệt thiếu và sai.
fn invitation_key(headers: &HeaderMap) -> Result<IdempotencyKey, HttpError> {
    let invalid = || HttpError::code(400, "IDEMPOTENCY_KEY_INVALID");
    let key = security::single_header(headers, "idempotency-key")
        .map_err(|_| invalid())?
        .ok_or_else(|| HttpError::code(400, "IDEMPOTENCY_KEY_REQUIRED"))?;
    if !key.bytes().all(|byte| (0x21..=0x7e).contains(&byte)) {
        return Err(invalid());
    }
    IdempotencyKey::new(key).ok_or_else(invalid)
}

/// Phân loại một strong quoted i64 có OWS mà chưa trả lỗi trước kiểm quyền và visibility.
fn invitation_revision(headers: &HeaderMap) -> InvitationRevision {
    let value = match security::single_header(headers, "if-match") {
        Ok(Some(value)) => value.trim_matches([' ', '\t']),
        Ok(None) => return InvitationRevision::Missing,
        Err(_) => return InvitationRevision::Invalid,
    };
    let Some(value) = value
        .strip_prefix('"')
        .and_then(|value| value.strip_suffix('"'))
    else {
        return InvitationRevision::Invalid;
    };
    if value.is_empty()
        || value.starts_with('0')
        || !value.bytes().all(|byte| byte.is_ascii_digit())
    {
        return InvitationRevision::Invalid;
    }
    value
        .parse::<i64>()
        .map_or(InvitationRevision::Invalid, InvitationRevision::Supplied)
}

/**
 * Phát lời mời qua service current Admin, strict email/role và key bắt buộc.
 * Input
 * Param: state — service và khóa transport của instance.
 * Param: id — scope workspace lấy từ path.
 * Param: request — header session/key và JSON chưa tin cậy.
 * Output: 201/token sau commit đầu hoặc 200/metadata khi replay.
 */
async fn create(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let (proof, _) = full_session(&state, request.headers(), true).await?;
    let workspace = scoped_workspace(&id, request.headers())?;
    let key = invitation_key(request.headers())?;
    let fields = super::read_json(request).await?;
    super::allowed_fields(&fields, &["email", "role"])?;
    let email = super::string_field(&fields, "email", "/email")?;
    let role = match super::string_field(&fields, "role", "/role")? {
        "ADMIN" => WorkspaceRole::Admin,
        "USER" => WorkspaceRole::User,
        _ => return Err(HttpError::validation(422, "/role", "ENUM")),
    };
    let correlation_id = Uuid::new_v4();
    let result = state
        .auth
        .create_workspace_invitation(&proof, workspace, email, role, &key, correlation_id)
        .await
        .map_err(|error| mutation_error(error).correlated(correlation_id))?;
    Ok(issue_response(result))
}

/**
 * Đọc metadata trong tenant hiện hành và chỉ phát continuation cùng actor/filter/authority.
 * Input
 * Param: state — service và signing key HMAC trong tiến trình.
 * Param: headers — session và selector phụ chưa tin cậy.
 * Param: id — workspace trên path.
 * Param: raw_query — bộ lọc, giới hạn và token tiếp trang.
 * Output: InvitationPage không chứa token hoặc digest.
 */
async fn list(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    RawQuery(raw_query): RawQuery,
) -> Result<Response, HttpError> {
    let (proof, session) = full_session(&state, &headers, false).await?;
    let workspace = scoped_workspace(&id, &headers)?;
    let query = parse_query(raw_query.as_deref())?;
    let cursor = query
        .cursor
        .as_deref()
        .map(|value| decode_cursor(&state.signing_key, value))
        .transpose()?;
    // Cursor chỉ chọn keyset. Guard hiện hành luôn chạy trong transaction của service.
    if cursor.as_ref().is_some_and(|value| {
        value.user_id != session.user_id
            || value.workspace_id != workspace
            || value.status != status_name(query.status)
            || value.sort != INVITATION_SORT
            || value.limit != query.limit
    }) {
        return Err(cursor_invalid());
    }
    let after = cursor.as_ref().map(|value| InvitationCursor {
        issued_at: value.issued_at,
        invitation_id: value.invitation_id,
    });
    let page = state
        .auth
        .list_invitations(
            &proof,
            workspace,
            Some(query.status),
            after.as_ref(),
            query.limit,
        )
        .await
        .map_err(application_error)?;
    if cursor.as_ref().is_some_and(|value| {
        !security::verify(
            &state.signing_key,
            CURSOR_AUTHORITY,
            page.authority_fingerprint.as_bytes(),
            &value.authority_tag,
        )
    }) {
        return Err(cursor_invalid());
    }
    let next_cursor = page
        .next_cursor
        .map(|after| {
            let value = SignedInvitationCursor {
                user_id: session.user_id,
                workspace_id: workspace,
                status: status_name(query.status).to_owned(),
                sort: INVITATION_SORT.to_owned(),
                limit: query.limit,
                issued_at: after.issued_at,
                invitation_id: after.invitation_id,
                authority_tag: security::sign(
                    &state.signing_key,
                    CURSOR_AUTHORITY,
                    page.authority_fingerprint.as_bytes(),
                ),
                expires_at: session.expires_at.timestamp(),
            };
            encode_cursor(&state.signing_key, &value)
        })
        .transpose()?;
    let items: Vec<Value> = page.entries.iter().map(invitation_json).collect();
    Ok(json_response(
        StatusCode::OK,
        json!({"items":items,"nextCursor":next_cursor}),
    ))
}

/**
 * Thu hồi một invitation trong tenant bằng CAS sau current Admin và row visibility.
 * Input
 * Param: state — service nhận precondition đã parse.
 * Param: path — workspace và invitation ID cùng scope.
 * Param: request — session, If-Match và body phải rỗng.
 * Output: 204 sau commit hoặc lỗi ổn định, no-store.
 */
async fn revoke(
    State(state): State<HttpState>,
    Path(path): Path<(String, String)>,
    request: Request,
) -> Result<Response, HttpError> {
    let (proof, _) = full_session(&state, request.headers(), true).await?;
    let workspace = scoped_workspace(&path.0, request.headers())?;
    let invitation =
        Uuid::parse_str(&path.1).map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    let revision = invitation_revision(request.headers());
    super::require_empty_body(request)
        .await
        .map_err(|_| HttpError::code(400, "VALIDATION_ERROR"))?;
    let correlation_id = Uuid::new_v4();
    match state
        .auth
        .revoke_workspace_invitation(&proof, workspace, invitation, revision, correlation_id)
        .await
    {
        Ok(()) => {
            let mut response = StatusCode::NO_CONTENT.into_response();
            no_store(&mut response);
            Ok(response)
        }
        Err(InvitationMutationError::Application(ApplicationError::InvalidTransition)) => {
            Ok(used_invitation_response(correlation_id))
        }
        Err(error) => Err(mutation_error(error).correlated(correlation_id)),
    }
}

/// Parse query strict, reject key trùng và dùng cận trang đã duyệt.
fn parse_query(raw: Option<&str>) -> Result<InvitationQuery, HttpError> {
    let Query(fields) = Query::<Vec<(String, String)>>::try_from_uri(
        &format!("/?{}", raw.unwrap_or(""))
            .parse()
            .map_err(|_| HttpError::validation(422, "/", "FORMAT"))?,
    )
    .map_err(|_| HttpError::validation(422, "/", "FORMAT"))?;
    let mut query = InvitationQuery {
        status: InvitationStatus::Pending,
        limit: 20,
        cursor: None,
    };
    let mut seen = HashSet::new();
    for (name, value) in fields {
        if !seen.insert(name.clone()) {
            return Err(HttpError::validation(422, "/", "DUPLICATE_FIELD"));
        }
        match name.as_str() {
            "status" => {
                query.status = match value.as_str() {
                    "PENDING" => InvitationStatus::Pending,
                    "USED" => InvitationStatus::Used,
                    "REVOKED" => InvitationStatus::Revoked,
                    "EXPIRED" => InvitationStatus::Expired,
                    _ => return Err(HttpError::validation(422, "/status", "ENUM")),
                }
            }
            "limit" => {
                query.limit = value
                    .parse()
                    .ok()
                    .filter(|limit| (1..=100).contains(limit))
                    .ok_or_else(|| HttpError::validation(422, "/limit", "RANGE"))?
            }
            "cursor" if !value.is_empty() => query.cursor = Some(value),
            "cursor" => return Err(cursor_invalid()),
            _ => return Err(HttpError::validation(422, "/", "UNSUPPORTED_VALUE")),
        }
    }
    Ok(query)
}

/// Giữ mã lỗi cursor chung cho chữ ký, hạn, actor hoặc selector sai.
fn cursor_invalid() -> HttpError {
    HttpError::code(400, "CURSOR_INVALID")
}

/// Xác minh chữ ký trước khi tin payload, từ chối cursor quá hạn hoặc quá kích thước.
fn decode_cursor(key: &[u8; 32], value: &str) -> Result<SignedInvitationCursor, HttpError> {
    if value.len() > 4096 {
        return Err(cursor_invalid());
    }
    let (payload, tag) = value.split_once('.').ok_or_else(cursor_invalid)?;
    if !security::verify(key, CURSOR_SCOPE, payload.as_bytes(), tag) {
        return Err(cursor_invalid());
    }
    let bytes = security::decode_hex(payload).ok_or_else(cursor_invalid)?;
    let cursor: SignedInvitationCursor =
        serde_json::from_slice(&bytes).map_err(|_| cursor_invalid())?;
    if cursor.expires_at <= Utc::now().timestamp() {
        return Err(cursor_invalid());
    }
    Ok(cursor)
}

/// Ký keyset sau khi service trả trang hợp lệ, namespace riêng với cursor 003.
fn encode_cursor(key: &[u8; 32], cursor: &SignedInvitationCursor) -> Result<String, HttpError> {
    let payload =
        security::encode_hex(&serde_json::to_vec(cursor).map_err(|_| HttpError::unavailable())?);
    Ok(format!(
        "{payload}.{}",
        security::sign(key, CURSOR_SCOPE, payload.as_bytes())
    ))
}

/// Chuyển trạng thái domain thành enum đã khóa trong InvitationDTO và query.
fn status_name(status: InvitationStatus) -> &'static str {
    match status {
        InvitationStatus::Pending => "PENDING",
        InvitationStatus::Used => "USED",
        InvitationStatus::Revoked => "REVOKED",
        InvitationStatus::Expired => "EXPIRED",
    }
}

/// Chỉ lấy trường wire của metadata, giữ clock/issuer/grant nội bộ ngoài DTO.
fn invitation_json(item: &InvitationView) -> Value {
    let metadata = &item.metadata;
    json!({
        "id": metadata.invitation_id, "workspaceId": metadata.workspace_id,
        "email": metadata.email_normalized,
        "role": match metadata.role { WorkspaceRole::Admin => "ADMIN", WorkspaceRole::User => "USER" },
        "status": status_name(item.status), "expiresAt": metadata.expires_at,
        "usedAt": metadata.used_at, "revokedAt": metadata.revoked_at, "revision": metadata.revision
    })
}

/// Token chỉ được mở lúc serialize 201; cùng receipt trả metadata 200.
fn issue_response(result: WorkspaceInvitationIssue) -> Response {
    let invitation = invitation_json(&result.invitation);
    match result.token {
        Some(token) => json_response(
            StatusCode::CREATED,
            json!({"invitation":invitation,"invitationToken":token.expose()}),
        ),
        None => json_response(
            StatusCode::OK,
            json!({"invitation":invitation,"secretAvailable":false}),
        ),
    }
}

/// Dùng thông báo USED chuẩn và correlation của chính request.
fn used_invitation_response(correlation_id: Uuid) -> Response {
    json_response(
        StatusCode::CONFLICT,
        json!({"error":{
            "code":"INVALID_TRANSITION","message":USED_INVITATION_MESSAGE,"details":{},"correlationId":correlation_id
        }}),
    )
}

/// Gắn no-store và nosniff cho mỗi projection JSON.
fn json_response(status: StatusCode, body: Value) -> Response {
    let mut response = (status, Json(body)).into_response();
    no_store(&mut response);
    response
}

/// Giữ mã lỗi intent/precondition riêng với lỗi session/authority/storage.
fn mutation_error(error: InvitationMutationError) -> HttpError {
    match error {
        InvitationMutationError::Application(error) => application_error(error),
        InvitationMutationError::AuthContextMismatch => {
            HttpError::code(409, "AUTH_CONTEXT_MISMATCH")
        }
        InvitationMutationError::IdempotencyConflict => {
            HttpError::code(409, "IDEMPOTENCY_CONFLICT")
        }
        InvitationMutationError::MissingRevision => HttpError::code(428, "PRECONDITION_REQUIRED"),
        InvitationMutationError::InvalidRevision => HttpError::code(400, "INVALID_IF_MATCH"),
    }
}

/// Ánh xạ lỗi đã lọc từ lượt đọc; kiểm tra session dùng mapping context chung.
fn application_error(error: ApplicationError) -> HttpError {
    match error {
        ApplicationError::Forbidden => HttpError::code(403, "FORBIDDEN"),
        ApplicationError::InvitationExists => HttpError::code(409, "INVITATION_EXISTS"),
        ApplicationError::MemberExists => HttpError::code(409, "MEMBER_EXISTS"),
        ApplicationError::StaleRevision => HttpError::code(412, "VERSION_CONFLICT"),
        ApplicationError::InvalidInput => HttpError::validation(422, "/email", "FORMAT"),
        error => sessions::session_admission_error(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::to_bytes, http::HeaderValue};
    use iot_domain::{identity::SecretString, invitation_management::InvitationMetadata};

    /// Kiểm transport thật, tiêm lỗi đã lọc từ adapter tại admission chung của cả ba route.
    #[tokio::test]
    async fn workspace_invitation_admission_separates_web_context_from_storage() {
        use iot_domain::identity::ClientType;
        use sqlx::postgres::{PgConnectOptions, PgPoolOptions};

        let pool = PgPoolOptions::new().connect_lazy_with(PgConnectOptions::new());
        let state = HttpState::new(pool, [7; 32], "https://m2.example.invalid")
            .await
            .ok()
            .expect("compose test HTTP state");
        let token = "a".repeat(64);
        let mut web = HeaderMap::new();
        web.insert(
            "cookie",
            HeaderValue::from_str(&format!("iot_session={token}")).unwrap(),
        );
        web.insert(
            "x-auth-context-id",
            HeaderValue::from_str(&Uuid::nil().to_string()).unwrap(),
        );
        web.insert(
            "origin",
            HeaderValue::from_static("https://foreign.example.invalid"),
        );
        let mut bearer = HeaderMap::new();
        bearer.insert(
            "authorization",
            HeaderValue::from_str(&format!("Bearer {token}")).unwrap(),
        );
        for (headers, transport) in [(&web, ClientType::Web), (&bearer, ClientType::Android)] {
            let error =
                sessions::inspect_metadata_admission(&state, headers, async |_, resolved| {
                    assert!(resolved.matches_transport(transport));
                    Err(ApplicationError::Conflict)
                })
                .await
                .err()
                .expect("storage conflict");
            assert_eq!((error.status, error.code), (503, "SERVICE_UNAVAILABLE"));
        }
        let error = sessions::inspect_metadata_admission(&state, &web, async |proof, resolved| {
            assert!(resolved.matches_transport(ClientType::Web));
            assert_eq!(proof.expected_context, Some(Uuid::nil()));
            Err(ApplicationError::AuthContextMismatch)
        })
        .await
        .err()
        .expect("Web auth context mismatch");
        assert_eq!((error.status, error.code), (409, "AUTH_CONTEXT_MISMATCH"));
    }

    /// Giữ phân loại lỗi của bước đọc list, kể cả lỗi context ở lần kiểm dưới khóa.
    #[test]
    fn workspace_invitation_list_maps_only_typed_web_context_to_context_conflict() {
        for (input, expected) in [
            (ApplicationError::Conflict, (503, "SERVICE_UNAVAILABLE")),
            (
                ApplicationError::AuthContextMismatch,
                (409, "AUTH_CONTEXT_MISMATCH"),
            ),
            (
                ApplicationError::InvitationExists,
                (409, "INVITATION_EXISTS"),
            ),
            (ApplicationError::Forbidden, (403, "FORBIDDEN")),
        ] {
            let error = application_error(input);
            assert_eq!((error.status, error.code), expected);
        }
    }

    /// Đối chiếu header syntax với oracle đã khóa mà không cần kết nối cơ sở dữ liệu.
    #[test]
    fn request_headers_preserve_pinned_error_boundaries() {
        let mut headers = HeaderMap::new();
        assert_eq!(
            invitation_key(&headers).err().map(|error| error.code),
            Some("IDEMPOTENCY_KEY_REQUIRED")
        );
        assert!(matches!(
            invitation_revision(&headers),
            InvitationRevision::Missing
        ));
        headers.insert(
            "idempotency-key",
            HeaderValue::from_static("fixture intent 001"),
        );
        assert_eq!(
            invitation_key(&headers).err().map(|error| error.code),
            Some("IDEMPOTENCY_KEY_INVALID")
        );
        headers.insert(
            "idempotency-key",
            HeaderValue::from_static("fixture-intent-001"),
        );
        assert!(invitation_key(&headers).is_ok());
        for (length, valid) in [(15, false), (16, true), (128, true), (129, false)] {
            let key = format!("!{}~", "a".repeat(length - 2));
            headers.insert("idempotency-key", HeaderValue::from_str(&key).unwrap());
            assert_eq!(invitation_key(&headers).is_ok(), valid);
        }
        headers.insert(
            "idempotency-key",
            HeaderValue::from_static("fixture-intent-001"),
        );
        headers.append(
            "idempotency-key",
            HeaderValue::from_static("fixture-intent-002"),
        );
        assert_eq!(
            invitation_key(&headers).err().map(|error| error.code),
            Some("IDEMPOTENCY_KEY_INVALID")
        );
        headers.insert(
            "if-match",
            HeaderValue::from_static(" \t\"9223372036854775807\" "),
        );
        assert!(matches!(
            invitation_revision(&headers),
            InvitationRevision::Supplied(i64::MAX)
        ));
        for invalid in [
            "\"9223372036854775808\"",
            "\"0\"",
            "W/\"1\"",
            "\"01\"",
            "\"1\", \"2\"",
        ] {
            headers.insert("if-match", HeaderValue::from_static(invalid));
            assert!(matches!(
                invitation_revision(&headers),
                InvitationRevision::Invalid
            ));
        }
        headers.insert("if-match", HeaderValue::from_static("\"1\""));
        headers.append("if-match", HeaderValue::from_static("\"1\""));
        assert!(matches!(
            invitation_revision(&headers),
            InvitationRevision::Invalid
        ));
        assert_eq!(
            mutation_error(InvitationMutationError::InvalidRevision).code,
            "INVALID_IF_MATCH"
        );
        assert_eq!(
            mutation_error(InvitationMutationError::IdempotencyConflict).code,
            "IDEMPOTENCY_CONFLICT"
        );
        let context =
            InvitationMutationError::from(iot_domain::identity::AccessFailure::ContextMismatch);
        assert_eq!(mutation_error(context).code, "AUTH_CONTEXT_MISMATCH");
        assert_eq!(
            mutation_error(InvitationMutationError::Application(
                ApplicationError::Conflict
            ))
            .status,
            503
        );
    }

    /// Chỉ cho cursor nhận đúng namespace đã ký, giữ default và giới hạn trang của M1.
    #[test]
    fn cursor_requires_signature_and_query_stays_bounded() {
        let query = parse_query(None).ok().unwrap();
        assert_eq!(query.status, InvitationStatus::Pending);
        assert_eq!(query.limit, 20);
        assert!(parse_query(Some("status=ACTIVE")).is_err());
        assert!(parse_query(Some("limit=101")).is_err());
        assert!(parse_query(Some("limit=1&limit=1")).is_err());
        let now = Utc::now();
        let key = [0x16; 32];
        let mut cursor = SignedInvitationCursor {
            user_id: Uuid::nil(),
            workspace_id: Uuid::nil(),
            status: "PENDING".to_owned(),
            sort: INVITATION_SORT.to_owned(),
            limit: 20,
            issued_at: now,
            invitation_id: Uuid::nil(),
            authority_tag: security::sign(&key, CURSOR_AUTHORITY, b"authority-fixture"),
            expires_at: now.timestamp() + 60,
        };
        let opaque = encode_cursor(&key, &cursor).ok().unwrap();
        assert!(decode_cursor(&key, &opaque).is_ok());
        assert!(decode_cursor(&[0x17; 32], &opaque).is_err());
        assert!(decode_cursor(&key, &format!("{opaque}0")).is_err());
        cursor.expires_at = now.timestamp() - 1;
        let expired = encode_cursor(&key, &cursor).ok().unwrap();
        assert!(decode_cursor(&key, &expired).is_err());
    }

    /// Đối chiếu replay và USED với DTO/golden, giữ token chỉ trong 201 và no-store.
    #[tokio::test]
    async fn projections_and_used_conflict_match_pinned_envelopes() {
        let now = Utc::now();
        for first in [true, false] {
            let response = issue_response(WorkspaceInvitationIssue {
                invitation: InvitationView {
                    metadata: InvitationMetadata {
                        workspace_id: Uuid::nil(),
                        invitation_id: Uuid::nil(),
                        email_normalized: "fixture@example.invalid".to_owned(),
                        role: WorkspaceRole::User,
                        issued_at: now,
                        expires_at: now,
                        used_at: None,
                        revoked_at: None,
                        expired_at: None,
                        revision: 1,
                    },
                    status: InvitationStatus::Pending,
                },
                token: first.then(|| SecretString::new("A".repeat(43))),
            });
            assert_eq!(
                response.status(),
                if first {
                    StatusCode::CREATED
                } else {
                    StatusCode::OK
                }
            );
            assert_eq!(response.headers()["cache-control"], "no-store");
            let body: Value =
                serde_json::from_slice(&to_bytes(response.into_body(), 4096).await.unwrap())
                    .unwrap();
            assert_eq!(body["invitation"].as_object().unwrap().len(), 9);
            assert_eq!(body.get("invitationToken").is_some(), first);
            if first {
                assert!(body.get("secretAvailable").is_none());
            } else {
                assert_eq!(body.get("secretAvailable"), Some(&Value::Bool(false)));
            }
        }
        let correlation = Uuid::nil();
        let response = used_invitation_response(correlation);
        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert_eq!(response.headers()["cache-control"], "no-store");
        let body: Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 4096).await.unwrap()).unwrap();
        assert_eq!(
            body,
            json!({"error":{
                "code":"INVALID_TRANSITION","message":"Không thể thu hồi lời mời đã được sử dụng.",
                "details":{},"correlationId":correlation
            }})
        );
    }
}
