//! FEAT-TN-020-B HTTP: owner tạo/đọc dashboard rỗng với cursor scoped.

use super::{HttpError, HttpState, read_json, security, sessions, templates};
use axum::{
    Router,
    extract::{Path, Query, Request, State, rejection::QueryRejection},
    http::{
        HeaderMap, HeaderValue, StatusCode,
        header::{CACHE_CONTROL, ETAG},
    },
    response::Response,
    routing::get,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use iot_application::{
    dashboard::{DashboardMutation, DashboardMutationError, DashboardPageError},
    error::ApplicationError,
};
use iot_domain::{
    dashboard::{
        DashboardDetail, DashboardKey, DashboardName, DashboardSummary, MAX_DASHBOARD_REVISION,
    },
    identity::SessionProof,
    workspace::WorkspaceAdmission,
};
use iot_postgres::DashboardWidgetDocument;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use uuid::Uuid;

/// Hạn cursor theo FEAT-TN-067 §8.4, tính bằng giây từ DB clock sau khóa.
const CURSOR_TTL_SECONDS: i64 = 600;
const CURSOR_PURPOSE: &[u8] = b"dashboard-owner-list-v1:";
const CURSOR_SORT: &str = "createdAt:desc,id:desc";

/** Gắn PATCH/DELETE CAS trên cùng resource owner-scoped đã dùng cho GET. */
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/dashboards", get(list).post(create))
        .route(
            "/api/v1/dashboards/{id}",
            get(detail).patch(patch).delete(delete),
        )
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Metadata {
    id: Uuid,
    workspace_id: Uuid,
    owner_id: Uuid,
    name: String,
    schema_version: i32,
    revision: i64,
    created_at: DateTime<Utc>,
    updated_at: DateTime<Utc>,
}

impl From<DashboardSummary> for Metadata {
    /** Chuyển metadata allowlist từ DB; tên không được dùng làm identity. */
    fn from(summary: DashboardSummary) -> Self {
        Self {
            id: summary.id,
            workspace_id: summary.workspace_id,
            owner_id: summary.owner_id,
            name: summary.name,
            schema_version: summary.schema_version,
            revision: summary.revision,
            created_at: summary.created_at,
            updated_at: summary.updated_at,
        }
    }
}

#[derive(Serialize)]
struct Detail {
    #[serde(flatten)]
    metadata: Metadata,
    widgets: Vec<DashboardWidgetDocument>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Page {
    items: Vec<Metadata>,
    next_cursor: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PageQuery {
    limit: Option<u8>,
    cursor: Option<String>,
}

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
fn epochs(scope: &WorkspaceAdmission) -> [i64; 3] {
    [
        scope.grant_generation,
        scope.workspace_authorization_version,
        scope.membership_authorization_version,
    ]
}

/** Verify chữ ký và route/scope/sort/expiry trước dùng tuple; client không cung cấp authority. */
fn decode_cursor(
    key: &[u8; 32],
    token: Option<&str>,
    scope: &WorkspaceAdmission,
    now: DateTime<Utc>,
) -> Result<Option<DashboardKey>, DashboardPageError> {
    let Some(token) = token else { return Ok(None) };
    let invalid = DashboardPageError::InvalidCursor;
    if token.len() > 1024 {
        return Err(invalid);
    }
    let (data, tag) = token
        .split_once('.')
        .ok_or(DashboardPageError::InvalidCursor)?;
    if !security::verify(key, CURSOR_PURPOSE, data.as_bytes(), tag) {
        return Err(invalid);
    }
    let bytes = URL_SAFE_NO_PAD
        .decode(data)
        .map_err(|_| DashboardPageError::InvalidCursor)?;
    let cursor: Cursor =
        serde_json::from_slice(&bytes).map_err(|_| DashboardPageError::InvalidCursor)?;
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
    Ok(Some(DashboardKey {
        created_at: cursor.last_time,
        id: cursor.last_id,
    }))
}

/** Ký tuple cuối mà không đóng gói DTO, credential hoặc title vào cursor. */
fn encode_cursor(
    key: &[u8; 32],
    last: DashboardKey,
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
        last_time: last.created_at,
        last_id: last.id,
    };
    let data =
        URL_SAFE_NO_PAD.encode(serde_json::to_vec(&cursor).map_err(|_| HttpError::unavailable())?);
    let tag = security::sign(key, CURSOR_PURPOSE, data.as_bytes());
    Ok(format!("{data}.{tag}"))
}

/** Dùng IAM transport hiện có; workspace selector được resolve lại trong transaction. */
async fn session_scope(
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

/** Trả output dashboard với cache policy riêng của hợp đồng 020-A. */
fn response<T: Serialize>(status: StatusCode, body: T) -> Response {
    let mut response = templates::json_response(status, body);
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("private, no-store"));
    response
}

/** Trả document canonical; ETag chỉ phát từ revision do DB trả. */
fn detail_response(status: StatusCode, dashboard: DashboardDetail) -> Result<Response, HttpError> {
    let revision = dashboard.summary.revision;
    let mut result = response(
        status,
        Detail {
            metadata: dashboard.summary.into(),
            widgets: dashboard
                .widgets
                .into_iter()
                .map(DashboardWidgetDocument::from)
                .collect(),
        },
    );
    if status == StatusCode::OK {
        result.headers_mut().insert(
            ETAG,
            HeaderValue::from_str(&format!("\"{revision}\""))
                .map_err(|_| HttpError::unavailable())?,
        );
    }
    Ok(result)
}

/** POST B chấp nhận đúng config rỗng, từ chối field server-owned và không bỏ widget một cách âm thầm. */
async fn create(State(state): State<HttpState>, request: Request) -> Result<Response, HttpError> {
    let (proof, workspace_id) = session_scope(&state, request.headers(), true).await?;
    let fields = read_json(request).await?;
    super::allowed_fields(&fields, &["name", "schemaVersion", "widgets"])?;
    let name = fields
        .get("name")
        .and_then(serde_json::Value::as_str)
        .and_then(DashboardName::new)
        .ok_or_else(|| HttpError::validation(422, "/name", "FORMAT"))?;
    if fields
        .get("schemaVersion")
        .and_then(serde_json::Value::as_u64)
        != Some(1)
    {
        return Err(HttpError::validation(422, "/schemaVersion", "ENUM"));
    }
    match fields.get("widgets").and_then(serde_json::Value::as_array) {
        Some(widgets) if widgets.is_empty() => {}
        Some(_) => return Err(HttpError::code(422, "WIDGET_INVALID")),
        None => return Err(HttpError::validation(422, "/widgets", "TYPE")),
    }
    let correlation_id = Uuid::new_v4();
    let summary = state
        .dashboards
        .create_empty(&proof, workspace_id, &name, correlation_id)
        .await
        .map_err(|error| templates::api_error(error).correlated(correlation_id))?;
    detail_response(
        StatusCode::CREATED,
        DashboardDetail {
            summary,
            widgets: Vec::new(),
        },
    )
}

/** Scoped GET detail với 404 thống nhất cho dashboard không tồn tại hoặc không thuộc owner. */
async fn detail(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let (proof, workspace_id) = session_scope(&state, &headers, false).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let dashboard = state
        .dashboards
        .detail(&proof, workspace_id, id)
        .await
        .map_err(|error| {
            if error == ApplicationError::ResourceNotFound {
                HttpError::code(404, "DASHBOARD_NOT_FOUND")
            } else {
                templates::api_error(error)
            }
        })?;
    detail_response(StatusCode::OK, dashboard)
}

impl From<DashboardMutationError> for HttpError {
    /** Chỉ công bố currentRevision khi application đã kiểm quyền và scope. */
    fn from(error: DashboardMutationError) -> Self {
        match error {
            DashboardMutationError::Application(ApplicationError::ResourceNotFound) => {
                Self::code(404, "DASHBOARD_NOT_FOUND")
            }
            DashboardMutationError::Application(error) => templates::api_error(error),
            DashboardMutationError::VersionConflict(revision) => Self {
                details: json!({"currentRevision": revision}),
                ..Self::code(412, "VERSION_CONFLICT")
            },
            DashboardMutationError::RevisionLimit => Self::code(409, "REVISION_LIMIT_REACHED"),
            DashboardMutationError::InvalidPlacement => Self::code(422, "WIDGET_INVALID"),
            DashboardMutationError::BindingUnavailable(index) => Self {
                details: json!({"fieldErrors":[{"path":format!("/widgets/{index}/binding"),"code":"BINDING_UNAVAILABLE"}]}),
                ..Self::code(422, "WIDGET_INVALID")
            },
        }
    }
}

/** Đọc duy nhất một strong ETag dương trong miền số nguyên an toàn của client. */
fn dashboard_if_match(headers: &HeaderMap) -> Result<i64, HttpError> {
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
        .filter(|revision| (1..=MAX_DASHBOARD_REVISION).contains(revision))
        .ok_or_else(invalid)
}

/** Parse PATCH từng phần; field vắng giữ dữ liệu cũ và null không thay thế được document. */
fn parse_patch(mut fields: Map<String, Value>) -> Result<DashboardMutation, HttpError> {
    super::allowed_fields(&fields, &["name", "schemaVersion", "widgets"])?;
    if fields.is_empty() {
        return Err(HttpError::validation(422, "/", "EMPTY_PATCH"));
    }
    if fields
        .get("schemaVersion")
        .is_some_and(|version| version.as_u64() != Some(1))
    {
        return Err(HttpError::validation(422, "/schemaVersion", "ENUM"));
    }
    let name = fields
        .get("name")
        .map(|value| {
            value
                .as_str()
                .and_then(DashboardName::new)
                .ok_or_else(|| HttpError::validation(422, "/name", "FORMAT"))
        })
        .transpose()?;
    let widgets = fields
        .remove("widgets")
        .map(|value| {
            serde_json::from_value::<Vec<DashboardWidgetDocument>>(value)
                .map(|widgets| widgets.into_iter().map(Into::into).collect())
                .map_err(|_| HttpError::code(422, "WIDGET_INVALID"))
        })
        .transpose()?;
    Ok(DashboardMutation::Patch { name, widgets })
}

/** Ghi toàn bộ candidate dưới session/CSRF/workspace fence và trả revision đã commit. */
async fn patch(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers().clone();
    let fields = read_json(request).await?;
    let (proof, workspace_id) = session_scope(&state, &headers, true).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let correlation_id = Uuid::new_v4();
    let dashboard = state
        .dashboards
        .mutate(&proof, workspace_id, id, correlation_id, || {
            Ok((dashboard_if_match(&headers)?, parse_patch(fields)?))
        })
        .await
        .map_err(|error: HttpError| error.correlated(correlation_id))?;
    detail_response(StatusCode::OK, dashboard)
}

/** Xóa mềm bằng CAS; retry sau tombstone trả 404 và không đụng binding cũ. */
async fn delete(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers().clone();
    super::require_empty_body(request).await?;
    let (proof, workspace_id) = session_scope(&state, &headers, true).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let correlation_id = Uuid::new_v4();
    state
        .dashboards
        .mutate(&proof, workspace_id, id, correlation_id, || {
            Ok((dashboard_if_match(&headers)?, DashboardMutation::Delete))
        })
        .await
        .map_err(|error: HttpError| error.correlated(correlation_id))?;
    Ok(response(StatusCode::NO_CONTENT, ()).map(|_| axum::body::Body::empty()))
}

/** Scoped GET list; parse query, recheck IAM và ký continuation từ tuple cuối đã trả. */
async fn list(
    State(state): State<HttpState>,
    headers: HeaderMap,
    query: Result<Query<PageQuery>, QueryRejection>,
) -> Result<Response, HttpError> {
    let (proof, workspace_id) = session_scope(&state, &headers, false).await?;
    let Query(query) = query.map_err(|_| HttpError::validation(400, "", "FORMAT"))?;
    let limit = query.limit.unwrap_or(20);
    let page = state
        .dashboards
        .list(&proof, workspace_id, limit, |scope, now| {
            decode_cursor(&state.signing_key, query.cursor.as_deref(), scope, now)
        })
        .await
        .map_err(|error| match error {
            DashboardPageError::InvalidCursor => HttpError::code(400, "CURSOR_INVALID"),
            DashboardPageError::Application(error) => templates::api_error(error),
        })?;
    let next_cursor = page
        .next_key
        .map(|last| encode_cursor(&state.signing_key, last, &page.scope, page.now))
        .transpose()?;
    Ok(response(
        StatusCode::OK,
        Page {
            items: page.items.into_iter().map(Metadata::from).collect(),
            next_cursor,
        },
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use iot_domain::workspace::WorkspaceRole;

    /** Kiểm tuple chính xác và từ chối token đổi tenant, epoch, chữ ký hoặc vừa hết hạn. */
    #[test]
    fn cursor_is_bound_to_owner_scope_epochs_and_expiry() {
        let key = [7; 32];
        let now = DateTime::from_timestamp(1_800_000_000, 123_456_000).expect("UTC fixture");
        let mut scope = WorkspaceAdmission {
            workspace_id: Uuid::from_u128(1),
            user_id: Uuid::from_u128(2),
            role: WorkspaceRole::User,
            grant_generation: 1,
            workspace_authorization_version: 2,
            membership_authorization_version: 3,
        };
        let last = DashboardKey {
            created_at: now,
            id: Uuid::from_u128(3),
        };
        let token = encode_cursor(&key, last, &scope, now)
            .unwrap_or_else(|_| panic!("fixture signing failed"));
        let decoded = decode_cursor(&key, Some(&token), &scope, now)
            .unwrap()
            .unwrap();
        assert_eq!((decoded.created_at, decoded.id), (last.created_at, last.id));
        let until = now + TimeDelta::seconds(CURSOR_TTL_SECONDS);
        assert!(
            decode_cursor(
                &key,
                Some(&token),
                &scope,
                until - TimeDelta::microseconds(1)
            )
            .is_ok()
        );
        assert!(matches!(
            decode_cursor(&key, Some(&token), &scope, until),
            Err(DashboardPageError::InvalidCursor)
        ));
        assert!(matches!(
            decode_cursor(&[8; 32], Some(&token), &scope, now),
            Err(DashboardPageError::InvalidCursor)
        ));
        scope.workspace_id = Uuid::from_u128(4);
        assert!(matches!(
            decode_cursor(&key, Some(&token), &scope, now),
            Err(DashboardPageError::InvalidCursor)
        ));
        scope.workspace_id = Uuid::from_u128(1);
        scope.membership_authorization_version += 1;
        assert!(matches!(
            decode_cursor(&key, Some(&token), &scope, now),
            Err(DashboardPageError::InvalidCursor)
        ));
    }
}
/** Giữ profile strong ETag hẹp, bao gồm OWS và cận số nguyên của client. */
#[test]
fn dashboard_if_match_profile() {
    let mut headers = HeaderMap::new();
    assert_eq!(
        dashboard_if_match(&headers).unwrap_err().code,
        "PRECONDITION_REQUIRED"
    );
    for value in [
        "*",
        "W/\"1\"",
        "1",
        "\"01\"",
        "\"0\"",
        "\"+1\"",
        "\"-1\"",
        "\"1.0\"",
        "\"9007199254740992\"",
        "\"1\",\"2\"",
        "\"\"",
    ] {
        headers.insert("if-match", HeaderValue::from_static(value));
        assert_eq!(
            dashboard_if_match(&headers).unwrap_err().code,
            "INVALID_IF_MATCH",
            "{value}"
        );
    }
    headers.insert(
        "if-match",
        HeaderValue::from_static(" \t\"9007199254740991\" "),
    );
    assert_eq!(
        dashboard_if_match(&headers).ok(),
        Some(MAX_DASHBOARD_REVISION)
    );
    headers.append("if-match", HeaderValue::from_static("\"1\""));
    assert_eq!(
        dashboard_if_match(&headers).unwrap_err().code,
        "INVALID_IF_MATCH"
    );
}

/** Từ chối field server-owned và phân biệt mảng rỗng với null hoặc field vắng. */
#[test]
fn dashboard_patch_shape() {
    for input in [
        json!({}),
        json!({"name":null}),
        json!({"revision":1}),
        json!({"schemaVersion":2}),
        json!({"widgets":null}),
    ] {
        assert!(parse_patch(input.as_object().unwrap().clone()).is_err());
    }
    assert!(matches!(
        parse_patch(Map::from_iter([("name".to_owned(), json!("Room"))])),
        Ok(DashboardMutation::Patch { widgets: None, .. })
    ));
    assert!(
        matches!(parse_patch(Map::from_iter([("widgets".to_owned(), json!([]))])),
            Ok(DashboardMutation::Patch { widgets: Some(widgets), .. }) if widgets.is_empty())
    );
}

/** Xác minh cùng codec HTTP/JSONB từ chối sai kiểu và trường lạ, rồi xuất VALUE canonical. */
#[test]
fn dashboard_widget_document_is_strict_and_canonical() {
    let canonical = json!({
        "id":"temperature_main", "type":"VALUE",
        "binding":{"deviceId":"10000000-0000-4000-8000-000000000001", "stream":"temperature"},
        "layout":{"x":0,"y":1,"w":4,"h":2}, "mobileOrder":2147483647
    });
    let mut with_config = canonical.clone();
    with_config["config"] = json!({});
    let parsed = parse_patch(Map::from_iter([(
        "widgets".to_owned(),
        json!([with_config]),
    )]));
    let Ok(DashboardMutation::Patch {
        widgets: Some(widgets),
        ..
    }) = parsed
    else {
        panic!("valid VALUE document rejected");
    };
    let document = DashboardWidgetDocument::from(widgets.into_iter().next().unwrap());
    assert_eq!(serde_json::to_value(document).unwrap(), canonical);

    let mut unknown_widget = canonical.clone();
    unknown_widget["unknown"] = json!(true);
    let mut unknown_binding = canonical.clone();
    unknown_binding["binding"]["unknown"] = json!(true);
    let mut unknown_layout = canonical.clone();
    unknown_layout["layout"]["width"] = json!(4);
    let mut invalid_config = canonical.clone();
    invalid_config["config"] = json!({"unknown": true});
    let mut null_config = canonical.clone();
    null_config["config"] = Value::Null;
    let mut invalid_kind = canonical.clone();
    invalid_kind["type"] = json!("GAUGE");
    let mut invalid_uuid = canonical.clone();
    invalid_uuid["binding"]["deviceId"] = json!("10000000000040008000000000000001");
    let mut array_binding = canonical.clone();
    array_binding["binding"] = json!([canonical["binding"]["deviceId"], "temperature"]);
    let mut array_layout = canonical.clone();
    array_layout["layout"] = json!([0, 1, 4, 2]);
    let mut array_config = canonical.clone();
    array_config["config"] = json!([]);

    for invalid in [
        unknown_widget,
        unknown_binding,
        unknown_layout,
        invalid_config,
        null_config,
        invalid_kind,
        invalid_uuid,
        array_binding,
        array_layout,
        array_config,
        json!([
            canonical["id"],
            "VALUE",
            canonical["binding"],
            canonical["layout"],
            canonical["mobileOrder"]
        ]),
    ] {
        let invalid_array = json!([invalid]);
        assert!(
            serde_json::from_str::<Vec<DashboardWidgetDocument>>(&invalid_array.to_string())
                .is_err()
        );
        let Err(error) = parse_patch(Map::from_iter([("widgets".to_owned(), invalid_array)]))
        else {
            panic!("invalid VALUE document accepted");
        };
        assert_eq!(error.code, "WIDGET_INVALID");
    }
}
