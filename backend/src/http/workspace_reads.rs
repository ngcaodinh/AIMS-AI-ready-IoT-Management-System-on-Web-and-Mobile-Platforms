//! Pagination chung cho các read model Batch 3, kiểm quyền trước giải cursor hoặc trả hàng.

use super::{HttpError, HttpState, no_store, preferences::selected_workspace, security, sessions};
use axum::{
    Json, Router,
    extract::{Path, RawQuery, State},
    http::{HeaderMap, HeaderValue},
    response::{IntoResponse, Response},
    routing::get,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use iot_application::{
    error::ApplicationError,
    workspace_reads::{ProjectionQuery, WorkspaceProjection, projection_authority},
};
use iot_domain::workspace::WorkspaceRole;
use iot_postgres::PgProjectionPayload;
use serde::{Deserialize, Serialize};
use serde_json::json;
use uuid::Uuid;

#[derive(Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ProjectionFilters {
    limit: Option<i64>,
    #[serde(default, deserialize_with = "deserialize_utc")]
    from: Option<DateTime<Utc>>,
    #[serde(default, deserialize_with = "deserialize_utc")]
    to: Option<DateTime<Utc>>,
    status: Option<String>,
    actor_id: Option<Uuid>,
    action: Option<String>,
    resource_type: Option<String>,
    resource_id: Option<Uuid>,
    correlation_id: Option<Uuid>,
    cursor: Option<String>,
}

/// Chỉ nhận timestamp wire UTC có Z cho query và cursor, không chuẩn hóa offset khác thành UTC ngầm.
fn deserialize_utc<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<DateTime<Utc>>, D::Error> {
    let value = Option::<String>::deserialize(deserializer)?;
    value
        .map(|value| {
            if !value.ends_with('Z') {
                return Err(serde::de::Error::custom("UTC timestamp required"));
            }
            value
                .parse::<DateTime<Utc>>()
                .map_err(serde::de::Error::custom)
        })
        .transpose()
}

#[derive(Deserialize, Serialize, PartialEq, Eq)]
struct Authority {
    user_id: Uuid,
    workspace_id: Uuid,
    admin: bool,
    grant: i64,
    workspace_epoch: i64,
    member_epoch: i64,
}

#[derive(Deserialize, Serialize)]
struct ProjectionCursor {
    authority: Authority,
    route: String,
    filters: ProjectionFilters,
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    before_at: DateTime<Utc>,
    before_id: Uuid,
    expires_at: DateTime<Utc>,
}

const PURPOSE: &[u8] = b"batch3-projection-cursor-v1:";

/// Lắp read-only routes, Event detail dùng lại cùng quyền và projection như list.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/notifications", get(notifications))
        .route("/api/v1/events", get(events))
        .route("/api/v1/events/{id}", get(event_detail))
        .route("/api/v1/push-deliveries", get(push_deliveries))
        .route("/api/v1/audit-logs", get(audit))
}

/// Trang inbox chỉ gồm recipient hiện hành trong workspace và target còn quyền.
async fn notifications(
    State(state): State<HttpState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Result<Response, HttpError> {
    page(
        &state,
        &headers,
        raw.as_deref(),
        WorkspaceProjection::Inbox,
        None,
    )
    .await
}

/// Trang Event ghi nhận trước đó, filter quyền nguồn dưới current workspace admission.
async fn events(
    State(state): State<HttpState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Result<Response, HttpError> {
    page(
        &state,
        &headers,
        raw.as_deref(),
        WorkspaceProjection::Events,
        None,
    )
    .await
}

/// Detail Event scoped theo cùng source policy, không quét trang để tìm một ID.
async fn event_detail(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let id = id
        .parse()
        .map_err(|_| HttpError::code(404, "RESOURCE_NOT_FOUND"))?;
    page(
        &state,
        &headers,
        None,
        WorkspaceProjection::Events,
        Some(id),
    )
    .await
}

/// Diagnostic delivery cho current Admin, không dùng inbox/private provider projection.
async fn push_deliveries(
    State(state): State<HttpState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Result<Response, HttpError> {
    page(
        &state,
        &headers,
        raw.as_deref(),
        WorkspaceProjection::PushDeliveries,
        None,
    )
    .await
}

/// Audit current Admin dùng projection đã xác minh và đánh dấu cửa sổ coverage trên response.
async fn audit(
    State(state): State<HttpState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Result<Response, HttpError> {
    page(
        &state,
        &headers,
        raw.as_deref(),
        WorkspaceProjection::Audit,
        None,
    )
    .await
}

/**
 * Xác minh phiên/tenant, lọc query và dùng keyset ký gắn authority trước khi trả page.
 * Input: state, headers, raw query, projection từ route và exact_id chỉ dành cho Event detail.
 * Output: DTO, nextCursor khi còn dữ liệu; lỗi chung với foreign resource/scope.
 */
async fn page(
    state: &HttpState,
    headers: &HeaderMap,
    raw: Option<&str>,
    kind: WorkspaceProjection,
    exact_id: Option<Uuid>,
) -> Result<Response, HttpError> {
    let (proof, _, session) = sessions::inspect(state, headers, false, false).await?;
    if session.limited {
        return Err(HttpError::code(403, "PASSWORD_CHANGE_REQUIRED"));
    }
    let workspace_id = selected_workspace(headers)?;
    let scope = if kind == WorkspaceProjection::Audit {
        match state
            .auth
            .admit_audit_projection(&proof, workspace_id)
            .await
        {
            Err(ApplicationError::Forbidden)
                if state
                    .auth
                    .admit_workspace(&proof, workspace_id, false)
                    .await
                    .is_ok() =>
            {
                return Err(HttpError::code(403, "FORBIDDEN"));
            }
            result => result.map_err(sessions::session_admission_error)?,
        }
    } else {
        state
            .auth
            .admit_workspace(&proof, workspace_id, false)
            .await
            .map_err(sessions::session_admission_error)?
    };
    if kind == WorkspaceProjection::PushDeliveries && scope.role != WorkspaceRole::Admin {
        return Err(HttpError::code(403, "FORBIDDEN"));
    }
    if kind == WorkspaceProjection::Audit && !state.verified_audit_projection {
        return Err(HttpError::code(503, "AUDIT_UNAVAILABLE"));
    }
    let (user_id, workspace_id, role, grant, workspace_epoch, member_epoch) =
        projection_authority(&scope);
    let authority = Authority {
        user_id,
        workspace_id,
        admin: role == WorkspaceRole::Admin,
        grant,
        workspace_epoch,
        member_epoch,
    };
    let route = match kind {
        WorkspaceProjection::Audit if state.verified_rule_audit => "audit-logs-with-rules",
        WorkspaceProjection::Audit => "audit-logs",
        WorkspaceProjection::Events => "events",
        WorkspaceProjection::Inbox => "notifications",
        WorkspaceProjection::PushDeliveries => "push-deliveries",
    };
    let mut filters = parse_filters(raw, kind)?;
    let cursor = filters.cursor.take();
    let limit = filters.limit.unwrap_or(20);
    filters.limit = Some(limit);
    let now = Utc::now();
    let cursor = cursor
        .as_deref()
        .map(|token| decode_cursor(state, token))
        .transpose()?;
    // Page tiếp giữ nguyên window từ first page; cursor đổi filter/scope hoặc hết hạn phải restart.
    let (from, to, before, expires_at) = if let Some(cursor) = &cursor {
        if cursor.authority != authority
            || cursor.route != route
            || cursor.filters != filters
            || cursor.expires_at <= now
        {
            return Err(cursor_error());
        }
        (
            cursor.from,
            cursor.to,
            Some((cursor.before_at, cursor.before_id)),
            cursor.expires_at,
        )
    } else {
        let to = filters.to.unwrap_or(now);
        let span = if kind == WorkspaceProjection::PushDeliveries {
            TimeDelta::days(1)
        } else {
            TimeDelta::days(30)
        };
        let from = filters
            .from
            .or_else(|| to.checked_sub_signed(span))
            .ok_or_else(|| HttpError::validation(422, "/from", "FORMAT"))?;
        if from >= to || to.signed_duration_since(from) > TimeDelta::days(30) {
            return Err(HttpError::code(422, "QUERY_TOO_LARGE"));
        }
        (from, to, None, now + TimeDelta::minutes(15))
    };
    let query = ProjectionQuery {
        kind,
        from,
        to,
        before,
        limit: if exact_id.is_some() { 1 } else { limit + 1 },
        exact_id,
        status: filters.status.clone(),
        actor_id: filters.actor_id,
        action: filters.action.clone(),
        resource_type: filters.resource_type.clone(),
        resource_id: filters.resource_id,
        correlation_id: filters.correlation_id,
        include_rule_audit: kind == WorkspaceProjection::Audit && state.verified_rule_audit,
    };
    let mut items = state
        .auth
        .read_workspace_projection(&proof, &scope, &query)
        .await
        .map_err(|error| match error {
            ApplicationError::ReadAuthorityChanged => cursor_error(),
            other => sessions::session_admission_error(other),
        })?;
    if exact_id.is_some() {
        let body = items
            .pop()
            .ok_or_else(|| HttpError::code(404, "RESOURCE_NOT_FOUND"))?
            .body;
        let PgProjectionPayload::Metadata(body) = body else {
            return Err(HttpError::unavailable());
        };
        let mut response = Json(body).into_response();
        no_store(&mut response);
        return Ok(response);
    }
    let limit = usize::try_from(limit).map_err(|_| HttpError::unavailable())?;
    let next_cursor = if items.len() > limit {
        items.truncate(limit);
        let last = items.last().ok_or_else(HttpError::unavailable)?;
        let cursor = ProjectionCursor {
            authority,
            route: route.to_owned(),
            filters,
            from,
            to,
            before_at: last.created_at,
            before_id: last.id,
            expires_at,
        };
        Some(encode_cursor(state, &cursor)?)
    } else {
        None
    };
    let bodies: Vec<_> = items
        .into_iter()
        .map(|item| match item.body {
            PgProjectionPayload::Metadata(body) => body,
            PgProjectionPayload::Inbox(notification) => {
                super::notifications::notification_wire(workspace_id, user_id, &notification)
            }
        })
        .collect();
    let mut response = Json(json!({"items":bodies,"nextCursor":next_cursor})).into_response();
    if kind == WorkspaceProjection::Audit {
        response.headers_mut().insert(
            "x-audit-coverage",
            HeaderValue::from_static(if state.verified_rule_audit {
                "verified-batch3-rule-http-v1"
            } else {
                "verified-batch3-http-v1"
            }),
        );
    }
    no_store(&mut response);
    Ok(response)
}

/// Parse các filter theo allowlist của route; giới hạn kích thước cursor và token filter trước HMAC/SQL.
fn parse_filters(
    raw: Option<&str>,
    kind: WorkspaceProjection,
) -> Result<ProjectionFilters, HttpError> {
    let raw = raw.unwrap_or("");
    if raw.len() > 4096 {
        return Err(cursor_error());
    }
    let axum::extract::Query(filters) = axum::extract::Query::<ProjectionFilters>::try_from_uri(
        &format!("/?{raw}")
            .parse()
            .map_err(|_| HttpError::validation(400, "/query", "FORMAT"))?,
    )
    .map_err(|_| HttpError::validation(400, "/query", "FORMAT"))?;
    let audit_fields = filters.actor_id.is_some()
        || filters.action.is_some()
        || filters.resource_type.is_some()
        || filters.resource_id.is_some()
        || filters.correlation_id.is_some();
    if (audit_fields && kind != WorkspaceProjection::Audit)
        || filters
            .limit
            .is_some_and(|limit| !(1..=100).contains(&limit))
        || filters.status.as_deref().is_some_and(|status| {
            kind != WorkspaceProjection::PushDeliveries
                || !matches!(
                    status,
                    "PENDING"
                        | "SENDING"
                        | "RETRY_WAIT"
                        | "ACCEPTED"
                        | "FAILED"
                        | "EXPIRED"
                        | "SUPPRESSED"
                )
        })
        || [&filters.action, &filters.resource_type]
            .into_iter()
            .flatten()
            .any(|term| {
                term.is_empty()
                    || term.len() > 96
                    || !term.bytes().all(|byte| {
                        byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-')
                    })
            })
    {
        return Err(HttpError::validation(422, "/query", "FORMAT"));
    }
    Ok(filters)
}

/// Serialize và ký cursor server, không thêm ID bí mật hoặc filter value không giới hạn.
fn encode_cursor(state: &HttpState, cursor: &ProjectionCursor) -> Result<String, HttpError> {
    let bytes = serde_json::to_vec(cursor).map_err(|_| HttpError::unavailable())?;
    Ok(format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(&bytes),
        security::sign(&state.signing_key, PURPOSE, &bytes)
    ))
}

/// Kiểm HMAC trước decode JSON, trả mã chung cho signature, cấu trúc hoặc format sai.
fn decode_cursor(state: &HttpState, token: &str) -> Result<ProjectionCursor, HttpError> {
    let (body, signature) = token.split_once('.').ok_or_else(cursor_error)?;
    let bytes = URL_SAFE_NO_PAD.decode(body).map_err(|_| cursor_error())?;
    if !security::verify(&state.signing_key, PURPOSE, &bytes, signature) {
        return Err(cursor_error());
    }
    serde_json::from_slice(&bytes).map_err(|_| cursor_error())
}

/// Lỗi không tiết lộ cursor từng hợp lệ với actor hoặc workspace khác.
fn cursor_error() -> HttpError {
    HttpError::code(400, "CURSOR_INVALID")
}
