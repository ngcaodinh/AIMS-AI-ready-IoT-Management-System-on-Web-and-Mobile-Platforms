use super::{HttpError, HttpState, security, sessions, templates};
use axum::http::HeaderMap;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{identity::SessionProof, workspace::WorkspaceAdmission};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug)]
pub(super) struct InvalidCursor;

/// Hạn cursor theo FEAT-TN-067 §8.4, tính bằng giây từ DB clock sau khóa.
pub(super) const CURSOR_TTL_SECONDS: i64 = 600;
pub(super) const CURSOR_SORT: &str = "createdAt:desc,id:desc";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Cursor {
    version: u8,
    actor: Uuid,
    workspace: Uuid,
    epochs: [i64; 3],
    sort: String,
    issued_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    last_time: DateTime<Utc>,
    last_id: Uuid,
}

/** Lấy các epoch từ admission hiện hành để cursor không sống qua thay đổi quyền. */
pub(super) fn epochs(scope: &WorkspaceAdmission) -> [i64; 3] {
    [
        scope.grant_generation,
        scope.workspace_authorization_version,
        scope.membership_authorization_version,
    ]
}

/** Verify chữ ký và route/scope/sort/expiry trước dùng tuple; client không cung cấp authority. */
pub(super) fn decode_cursor(
    key: &[u8; 32],
    purpose: &[u8],
    token: Option<&str>,
    scope: &WorkspaceAdmission,
    now: DateTime<Utc>,
) -> Result<Option<(DateTime<Utc>, Uuid)>, InvalidCursor> {
    let Some(token) = token else { return Ok(None) };
    let invalid = InvalidCursor;
    let cursor: Cursor = decode_signed(key, purpose, token)?;
    if cursor.version != 1
        || cursor.actor != scope.user_id
        || cursor.workspace != scope.workspace_id
        || cursor.epochs != epochs(scope)
        || cursor.sort != CURSOR_SORT
        || cursor.issued_at > now
        || now >= cursor.expires_at
        || cursor
            .issued_at
            .checked_add_signed(TimeDelta::seconds(CURSOR_TTL_SECONDS))
            != Some(cursor.expires_at)
    {
        return Err(invalid);
    }
    Ok(Some((cursor.last_time, cursor.last_id)))
}

/** Ký tuple cuối mà không đóng gói DTO, credential hoặc title vào cursor. */
pub(super) fn encode_cursor(
    key: &[u8; 32],
    purpose: &[u8],
    last: (DateTime<Utc>, Uuid),
    scope: &WorkspaceAdmission,
    now: DateTime<Utc>,
) -> Result<String, HttpError> {
    let cursor = Cursor {
        version: 1,
        actor: scope.user_id,
        workspace: scope.workspace_id,
        epochs: epochs(scope),
        sort: CURSOR_SORT.to_owned(),
        issued_at: now,
        expires_at: now
            .checked_add_signed(TimeDelta::seconds(CURSOR_TTL_SECONDS))
            .ok_or_else(HttpError::unavailable)?,
        last_time: last.0,
        last_id: last.1,
    };
    encode_signed(key, purpose, &cursor).map_err(|_| HttpError::unavailable())
}

/// Ký cursor có payload theo schema của từng purpose bằng cùng envelope đã dùng trước đó.
pub(super) fn encode_signed(
    key: &[u8; 32],
    purpose: &[u8],
    cursor: &impl Serialize,
) -> Result<String, InvalidCursor> {
    let data = URL_SAFE_NO_PAD.encode(serde_json::to_vec(cursor).map_err(|_| InvalidCursor)?);
    let tag = security::sign(key, purpose, data.as_bytes());
    Ok(format!("{data}.{tag}"))
}

/// Xác minh chữ ký trước deserialize và chặn token quá lớn, chung cho các cursor nội bộ.
pub(super) fn decode_signed<T: serde::de::DeserializeOwned>(
    key: &[u8; 32],
    purpose: &[u8],
    token: &str,
) -> Result<T, InvalidCursor> {
    if token.len() > 1024 {
        return Err(InvalidCursor);
    }
    let (data, tag) = token.split_once('.').ok_or(InvalidCursor)?;
    if !security::verify(key, purpose, data.as_bytes(), tag) {
        return Err(InvalidCursor);
    }
    let bytes = URL_SAFE_NO_PAD.decode(data).map_err(|_| InvalidCursor)?;
    serde_json::from_slice(&bytes).map_err(|_| InvalidCursor)
}

/** Dùng IAM transport hiện có; workspace selector được resolve lại trong transaction. */
pub(super) async fn session_scope(
    state: &HttpState,
    headers: &HeaderMap,
    mutation: bool,
) -> Result<(SessionProof, Uuid), HttpError> {
    let (proof, transport, session) = sessions::inspect(state, headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    if mutation {
        sessions::check_mutation(state, headers, transport, &session)?;
    }
    let workspace = security::single_header(headers, "x-workspace-id")
        .map_err(|_| HttpError::code(400, "INVALID_WORKSPACE_CONTEXT"))?
        .ok_or_else(|| HttpError::code(400, "WORKSPACE_REQUIRED"))?;
    let workspace_id = templates::exact_uuid(workspace, "/headers/X-Workspace-Id", 400)
        .map_err(|_| HttpError::code(400, "INVALID_WORKSPACE_CONTEXT"))?;
    Ok((proof, workspace_id))
}
/** Đọc duy nhất một strong ETag dương trong miền số nguyên an toàn của client. */
pub(super) fn if_match(headers: &HeaderMap, max_revision: i64) -> Result<i64, HttpError> {
    let invalid = || HttpError::code(400, "INVALID_IF_MATCH");
    let value = security::single_header(headers, "if-match")
        .map_err(|_| invalid())?
        .ok_or_else(|| HttpError::code(428, "PRECONDITION_REQUIRED"))?;
    value
        .trim_matches([' ', '\t'])
        .strip_prefix('"')
        .and_then(|rest| rest.strip_suffix('"'))
        .filter(|digits| {
            !digits.starts_with('0') && digits.bytes().all(|byte| byte.is_ascii_digit())
        })
        .and_then(|digits| digits.parse::<i64>().ok())
        .filter(|revision| (1..=max_revision).contains(revision))
        .ok_or_else(invalid)
}
