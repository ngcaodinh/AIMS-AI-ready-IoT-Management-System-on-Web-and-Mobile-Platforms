//! FEAT-TN-035: route chỉ đọc và cursor keyset có chữ ký theo quyền hiện hành.

use super::{
    HttpError, HttpState, security,
    templates::{exact_uuid, json_response, scope},
};
use axum::{
    Router,
    extract::{Path, Query, RawQuery, State},
    http::{HeaderMap, StatusCode},
    response::Response,
    routing::get,
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_application::rule_history::{EXECUTION_RETENTION, ExecutionStatus, HistoryQuery};
use iot_domain::workspace::WorkspaceAdmission;
use serde::{Deserialize, Serialize};
use serde_json::json;
use uuid::Uuid;

// Tách namespace chữ ký và phiên bản keyset khỏi cursor của các projection khác.
const CURSOR_PURPOSE: &[u8] = b"rule-execution-history-v1:";
const CURSOR_LIFETIME: TimeDelta = TimeDelta::minutes(15);

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Filters {
    from: Option<DateTime<Utc>>,
    to: Option<DateTime<Utc>>,
    status: Option<String>,
    limit: Option<i64>,
    cursor: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Cursor {
    key_version: u8,
    workspace: Uuid,
    actor: Uuid,
    grant_generation: i64,
    workspace_authz: i64,
    membership_authz: i64,
    rule: Uuid,
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    status: Option<String>,
    expiry: DateTime<Utc>,
    before: Option<(DateTime<Utc>, Uuid)>,
}

/// Đăng ký hai route history trong composition lab; giữ HTTP router mặc định chưa rollout.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/rules/{id}/executions", get(list))
        .route("/api/v1/executions/{id}", get(detail))
}

/**
 * Liệt kê decision đã commit theo rule chính chủ và keyset giảm dần.
 * Input: state cung cấp IAM/signing key; headers là phiên/workspace; id và raw là selector/filter.
 * Output: page no-store hoặc lỗi auth, scope, cursor, filter hay dependency.
 */
async fn list(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    RawQuery(raw): RawQuery,
) -> Result<Response, HttpError> {
    let request = scope(&state, &headers, false).await?;
    let rule = exact_uuid(&id, "/id", 400)?;
    let (mut rows, (mut cursor, limit)) = state
        .auth
        .rule_execution_history(&request.proof, request.workspace_id, rule, |scope, now| {
            prepare_query(&state.signing_key, scope, rule, now, raw.as_deref())
        })
        .await?;
    let next_cursor = if rows.len() > limit {
        rows.truncate(limit);
        let last = rows.last().ok_or_else(HttpError::unavailable)?;
        cursor.before = Some((last.created_at, last.execution_id));
        Some(encode_cursor(&state.signing_key, &cursor)?)
    } else {
        None
    };
    let items: Vec<_> = rows.into_iter().map(|row| row.payload).collect();
    Ok(json_response(
        StatusCode::OK,
        json!({"items": items, "nextCursor": next_cursor}),
    ))
}

/**
 * Trả một timeline đã commit của rule chính chủ theo current workspace authorization.
 * Input: state cung cấp dịch vụ; headers là phiên/workspace; id chỉ là locator execution.
 * Output: detail no-store hoặc lỗi đã lọc; foreign/expired/missing cùng 404.
 */
async fn detail(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let request = scope(&state, &headers, false).await?;
    let execution = exact_uuid(&id, "/id", 400)?;
    let projection = state
        .auth
        .rule_execution_detail(&request.proof, request.workspace_id, execution)
        .await?;
    Ok(json_response(StatusCode::OK, projection))
}

/**
 * Chuẩn hóa filter dưới quyền hiện hành, giữ range gốc của page đầu khi dùng cursor.
 * Input: key ký; scope và now từ transaction; rule và raw filter từ request.
 * Output: tham số bind của query kèm cursor đã xác minh hoặc chuẩn bị cho trang đầu.
 */
fn prepare_query(
    key: &[u8; 32],
    scope: &WorkspaceAdmission,
    rule: Uuid,
    now: DateTime<Utc>,
    raw: Option<&str>,
) -> Result<(HistoryQuery, (Cursor, usize)), HttpError> {
    let raw = raw.unwrap_or_default();
    if raw.len() > 4096 {
        return Err(HttpError::validation(422, "/", "TOO_LONG"));
    }
    let Query(filters) = Query::<Filters>::try_from_uri(
        &format!("/?{raw}")
            .parse()
            .map_err(|_| HttpError::validation(422, "/", "FORMAT"))?,
    )
    .map_err(|_| HttpError::validation(422, "/", "FORMAT"))?;
    let limit = filters.limit.unwrap_or(20);
    if !(1..=100).contains(&limit) {
        return Err(HttpError::validation(422, "/limit", "RANGE"));
    }
    let status = filters.status.as_deref().map(parse_status).transpose()?;
    let cursor = if let Some(token) = filters.cursor.as_deref() {
        let cursor = decode_cursor(key, token)?;
        if cursor.key_version != 1
            || cursor.workspace != scope.workspace_id
            || cursor.actor != scope.user_id
            || cursor.grant_generation != scope.grant_generation
            || cursor.workspace_authz != scope.workspace_authorization_version
            || cursor.membership_authz != scope.membership_authorization_version
            || cursor.rule != rule
            || cursor.status != filters.status
            || filters.from.is_some_and(|from| cursor.from != from)
            || filters.to.is_some_and(|to| cursor.to != to)
            || cursor.expiry <= now
            || cursor.before.is_none()
        {
            return Err(cursor_invalid());
        }
        cursor
    } else {
        let to = filters
            .to
            .unwrap_or_else(|| filters.from.map_or(now, |from| from + EXECUTION_RETENTION));
        let from = filters.from.unwrap_or_else(|| to - EXECUTION_RETENTION);
        if from >= to {
            return Err(HttpError::validation(422, "/to", "RANGE"));
        }
        if to - from > EXECUTION_RETENTION {
            return Err(HttpError::code(422, "QUERY_TOO_LARGE"));
        }
        Cursor {
            key_version: 1,
            workspace: scope.workspace_id,
            actor: scope.user_id,
            grant_generation: scope.grant_generation,
            workspace_authz: scope.workspace_authorization_version,
            membership_authz: scope.membership_authorization_version,
            rule,
            from,
            to,
            status: filters.status,
            expiry: now + CURSOR_LIFETIME,
            before: None,
        }
    };
    Ok((
        HistoryQuery {
            from: cursor.from,
            to: cursor.to,
            status,
            before: cursor.before,
            fetch_limit: limit + 1,
        },
        (
            cursor,
            usize::try_from(limit).map_err(|_| HttpError::unavailable())?,
        ),
    ))
}

/// Giải enum trạng thái allowlist từ query, không trộn terminal reason vào trạng thái.
fn parse_status(value: &str) -> Result<ExecutionStatus, HttpError> {
    use ExecutionStatus::*;
    match value {
        "EVALUATING" => Ok(Evaluating),
        "RUNNING" => Ok(Running),
        "WAITING" => Ok(Waiting),
        "NO_MATCH" => Ok(NoMatch),
        "SKIPPED" => Ok(Skipped),
        "SUCCEEDED" => Ok(Succeeded),
        "PARTIAL" => Ok(Partial),
        "FAILED" => Ok(Failed),
        "NEEDS_ATTENTION" => Ok(NeedsAttention),
        "CANCELLED" => Ok(Cancelled),
        _ => Err(HttpError::validation(422, "/status", "ENUM")),
    }
}

/// Giữ cùng lỗi khi cursor sai định dạng, chữ ký, scope hoặc quá hạn.
fn cursor_invalid() -> HttpError {
    HttpError::code(400, "CURSOR_INVALID")
}

/// Ký cursor server với namespace cố định; tham số key và cursor chỉ lấy trong composition.
fn encode_cursor(key: &[u8; 32], cursor: &Cursor) -> Result<String, HttpError> {
    let payload =
        security::encode_hex(&serde_json::to_vec(cursor).map_err(|_| HttpError::unavailable())?);
    let tag = security::sign(key, CURSOR_PURPOSE, payload.as_bytes());
    Ok(format!("{payload}.{tag}"))
}

/// Xác minh chữ ký trước khi parse payload của cursor, không dùng nội dung lỗi của JSON.
fn decode_cursor(key: &[u8; 32], token: &str) -> Result<Cursor, HttpError> {
    let (payload, tag) = token.split_once('.').ok_or_else(cursor_invalid)?;
    if !security::verify(key, CURSOR_PURPOSE, payload.as_bytes(), tag) {
        return Err(cursor_invalid());
    }
    let bytes = security::decode_hex(payload).ok_or_else(cursor_invalid)?;
    serde_json::from_slice(&bytes).map_err(|_| cursor_invalid())
}
