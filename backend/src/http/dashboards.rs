//! FEAT-TN-020-B HTTP: owner tạo/đọc dashboard rỗng với cursor scoped.

use super::{HttpError, HttpState, owner_config, read_json, templates};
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
use chrono::{DateTime, Utc};
use iot_application::{
    dashboard::{DashboardMutation, DashboardMutationError, DashboardPageError},
    error::ApplicationError,
};
use iot_domain::dashboard::{
    DashboardDetail, DashboardKey, DashboardName, DashboardSummary, MAX_DASHBOARD_REVISION,
};
use iot_postgres::DashboardWidgetDocument;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use uuid::Uuid;

const CURSOR_PURPOSE: &[u8] = b"dashboard-owner-list-v1:";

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
    let (proof, workspace_id) =
        owner_config::session_scope(&state, request.headers(), true).await?;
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
    let (proof, workspace_id) = owner_config::session_scope(&state, &headers, false).await?;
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

/** Dùng profile strong ETag chung, giữ cận revision của DashboardDTO. */
fn dashboard_if_match(headers: &HeaderMap) -> Result<i64, HttpError> {
    owner_config::if_match(headers, MAX_DASHBOARD_REVISION)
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
    let (proof, workspace_id) = owner_config::session_scope(&state, &headers, true).await?;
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
    let (proof, workspace_id) = owner_config::session_scope(&state, &headers, true).await?;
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
    let (proof, workspace_id) = owner_config::session_scope(&state, &headers, false).await?;
    let Query(query) = query.map_err(|_| HttpError::validation(400, "", "FORMAT"))?;
    let limit = query.limit.unwrap_or(20);
    let page = state
        .dashboards
        .list(&proof, workspace_id, limit, |scope, now| {
            owner_config::decode_cursor(
                &state.signing_key,
                CURSOR_PURPOSE,
                query.cursor.as_deref(),
                scope,
                now,
            )
            .map(|key| key.map(|(created_at, id)| DashboardKey { created_at, id }))
            .map_err(|_| DashboardPageError::InvalidCursor)
        })
        .await
        .map_err(|error| match error {
            DashboardPageError::InvalidCursor => HttpError::code(400, "CURSOR_INVALID"),
            DashboardPageError::Application(error) => templates::api_error(error),
        })?;
    let next_cursor = page
        .next_key
        .map(|last| {
            owner_config::encode_cursor(
                &state.signing_key,
                CURSOR_PURPOSE,
                (last.created_at, last.id),
                &page.scope,
                page.now,
            )
        })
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
    use super::owner_config::{InvalidCursor, decode_cursor, encode_cursor};
    use super::*;
    use chrono::TimeDelta;
    use iot_domain::workspace::{WorkspaceAdmission, WorkspaceRole};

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
        let token = encode_cursor(
            &key,
            CURSOR_PURPOSE,
            (last.created_at, last.id),
            &scope,
            now,
        )
        .unwrap_or_else(|_| panic!("fixture signing failed"));
        let decoded = decode_cursor(&key, CURSOR_PURPOSE, Some(&token), &scope, now)
            .unwrap()
            .unwrap();
        assert_eq!(decoded, (last.created_at, last.id));
        let until = now + TimeDelta::seconds(600);
        assert!(
            decode_cursor(
                &key,
                CURSOR_PURPOSE,
                Some(&token),
                &scope,
                until - TimeDelta::microseconds(1)
            )
            .is_ok()
        );
        assert!(matches!(
            decode_cursor(&key, CURSOR_PURPOSE, Some(&token), &scope, until),
            Err(InvalidCursor)
        ));
        assert!(matches!(
            decode_cursor(&[8; 32], CURSOR_PURPOSE, Some(&token), &scope, now),
            Err(InvalidCursor)
        ));
        scope.workspace_id = Uuid::from_u128(4);
        assert!(matches!(
            decode_cursor(&key, CURSOR_PURPOSE, Some(&token), &scope, now),
            Err(InvalidCursor)
        ));
        scope.workspace_id = Uuid::from_u128(1);
        scope.membership_authorization_version += 1;
        assert!(matches!(
            decode_cursor(&key, CURSOR_PURPOSE, Some(&token), &scope, now),
            Err(InvalidCursor)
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
    // Nhãn chưa có trong contract vẫn phải bị từ chối khi các thuộc tính khác hợp lệ.
    invalid_kind["type"] = json!("HTML");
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

/// Kiểm sáu widget contract đi qua đúng codec HTTP và JSONB, giữ binding và mobileOrder.
#[test]
fn dashboard_widget_document_round_trips_six_kinds() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../contracts/fixtures/api/dashboard.v1.json"
    ))
    .unwrap();
    let widgets = &fixture["examples"][0]["payload"]["widgets"];
    let parsed: Vec<DashboardWidgetDocument> = serde_json::from_value(widgets.clone()).unwrap();
    assert_eq!(parsed.len(), 6);
    assert_eq!(serde_json::to_value(parsed).unwrap(), *widgets);
}
