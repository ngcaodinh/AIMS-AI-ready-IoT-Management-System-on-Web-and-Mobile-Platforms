//! HTTP GET/list của draft owner-scoped FEAT-TN-023.

use axum::{
    Router,
    extract::{Path, Query, Request, State, rejection::QueryRejection},
    http::{
        HeaderMap, HeaderValue, StatusCode,
        header::{CACHE_CONTROL, ETAG},
    },
    response::Response,
    routing::{get, post},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    rule_draft::{
        DraftContent, MAX_RULE_REVISION, RuleDraft, RulePageError, RuleSummary, RuleWriteError,
    },
};
use iot_domain::audit_write::RuleLifecycleOperation;
use iot_domain::{
    audit_write::RuleDraftField, dashboard::DashboardName, identity::SessionProof,
    template_value::DecimalLiteral,
};
use iot_postgres::{RuleDraftDefinition, RunNowError, RunNowIntent};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::{HttpError, HttpState, allowed_fields, owner_config, read_json, security, templates};

const CURSOR_PURPOSE: &[u8] = b"rule-owner-list-v1:";

/// Rule yêu cầu user session; bearer API key đúng profile cũng không có quyền management.
pub(super) async fn rule_session(
    state: &HttpState,
    headers: &HeaderMap,
    mutation: bool,
) -> Result<(SessionProof, Uuid), HttpError> {
    let bearer = security::single_header(headers, "authorization")?;
    let integration = bearer
        .and_then(|value| value.strip_prefix("Bearer "))
        .and_then(|token| token.split_once('.'))
        .is_some_and(|(id, secret)| {
            id.len() == 36
                && Uuid::parse_str(id).is_ok()
                && secret.len() == 43
                && URL_SAFE_NO_PAD
                    .decode(secret)
                    .is_ok_and(|bytes| bytes.len() == 32)
        });
    if integration {
        // Giữ precedence mixed credential của IAM, không lookup key hoặc tiết lộ key tồn tại.
        if let Err(error) = security::credential(headers) {
            if error.status == 400 {
                return Err(error);
            }
        }
        return Err(HttpError::code(403, "SCOPE_REQUIRED"));
    }
    owner_config::session_scope(state, headers, mutation).await
}

/// Gắn GET collection và draft vào router tích hợp dùng session hiện hành.
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/rules", get(list).post(create))
        .route("/api/v1/rules/{id}/draft", get(detail).patch(patch))
}

/// Gắn POST publish inactive cho provider đã kiểm quyền ghi immutable version.
pub(super) fn publication_routes() -> Router<HttpState> {
    Router::new().route("/api/v1/rules/{id}/publish", post(publish_inactive))
}

/// Gắn route đổi trạng thái vào fixture được cấp quyền ghi fence và audit.
pub(super) fn lifecycle_routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/rules/{id}/disable", post(disable))
        .route("/api/v1/rules/{id}/archive", post(archive))
}

/// Gắn RunNow ở provider có writer 2B, dùng cùng session và owner policy với lifecycle.
pub(super) fn runtime_routes() -> Router<HttpState> {
    Router::new().route("/api/v1/rules/{id}/run", post(run_now))
}

/**
 * Nhận một ý định chạy thật, cấp receipt sau commit và giữ khóa retry theo owner/rule.
 * Param: state — adapter runtime đã provision và IAM dùng chung.
 * Param: id — UUID của Rule trong workspace đã chọn.
 * Param: request — session đầy đủ, workspace, Idempotency-Key và versionId tùy chọn.
 * Output: 202 ADMITTED hoặc SKIPPED. Receipt không khẳng định kết quả actuator.
 * Errors: session/scope, request sai, key khác body hoặc version/lifecycle conflict.
 */
async fn run_now(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers();
    let (proof, workspace) = rule_session(&state, headers, true).await?;
    let rule = templates::exact_uuid(&id, "/id", 400)?;
    let key = security::single_header(headers, "idempotency-key")?
        .ok_or_else(|| HttpError::code(400, "IDEMPOTENCY_KEY_REQUIRED"))?;
    if !crate::device_messages::valid_idempotency_key(key) {
        return Err(HttpError::code(400, "IDEMPOTENCY_KEY_INVALID"));
    }
    let key_digest = Sha256::digest(key.as_bytes()).into();
    let body = read_json(request).await?;
    allowed_fields(&body, &["versionId"])?;
    let version = body
        .get("versionId")
        .map(|value| {
            let text = value
                .as_str()
                .ok_or_else(|| HttpError::validation(422, "/versionId", "TYPE"))?;
            templates::exact_uuid(text, "/versionId", 422)
        })
        .transpose()?;
    // Hash UUID canonical và cờ version được chọn để retry so theo đúng ý định đã parse.
    let mut body_hash = Sha256::new();
    body_hash.update(b"rule-run-now:v1\0");
    if let Some(version) = version {
        body_hash.update(version.as_bytes());
    }
    let body_digest = body_hash.finalize().into();
    let correlation = Uuid::new_v4();
    let receipt = state
        .rule_runtime
        .admit_run_now(
            &proof,
            workspace,
            RunNowIntent {
                rule,
                version,
                key_digest: &key_digest,
                body_digest: &body_digest,
                correlation,
            },
            crate::adapters::command_action_key::rule_execution_action_keys,
        )
        .await
        .map_err(|error| {
            let failure = match error {
                RunNowError::Application(error) => templates::api_error(error),
                RunNowError::RuleNotPublished => HttpError::code(409, "RULE_NOT_PUBLISHED"),
                RunNowError::RuleDisabled => HttpError::code(409, "RULE_DISABLED"),
                RunNowError::VersionChanged => HttpError::code(409, "RULE_VERSION_CONFLICT"),
            };
            failure.correlated(correlation)
        })?;
    Ok(response(StatusCode::ACCEPTED, receipt))
}

/// Tắt Rule của owner và hủy bước chưa dispatch dưới aggregate If-Match.
async fn disable(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    lifecycle(state, id, request, RuleLifecycleOperation::Disable).await
}

/// Lưu trữ Rule đã tắt của owner, giữ version và lịch sử thực thi.
async fn archive(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    lifecycle(state, id, request, RuleLifecycleOperation::Archive).await
}

/// Kiểm session/owner, chấp nhận body rỗng hoặc object rỗng, trả revision đã commit.
async fn lifecycle(
    state: HttpState,
    id: String,
    request: Request,
    operation: RuleLifecycleOperation,
) -> Result<Response, HttpError> {
    let headers = request.headers().clone();
    let (proof, workspace) = rule_session(&state, &headers, true).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let json_body = headers.contains_key(axum::http::header::CONTENT_TYPE);
    let bytes = if json_body {
        super::read_json_bytes(request).await?
    } else {
        axum::body::to_bytes(request.into_body(), 65_536)
            .await
            .map_err(|_| HttpError::validation(413, "", "BODY_TOO_LARGE"))?
    };
    let body = if bytes.is_empty() {
        Map::new()
    } else if json_body {
        super::parse_json_object(&bytes)?
    } else {
        return Err(HttpError::validation(422, "", "TYPE"));
    };
    let correlation = Uuid::new_v4();
    let saved = state
        .rules
        .change_lifecycle(&proof, workspace, id, operation, correlation, || {
            let revision = owner_config::if_match(&headers, MAX_RULE_REVISION)?;
            allowed_fields(&body, &[])?;
            Ok(revision)
        })
        .await
        .map_err(|error: HttpError| error.correlated(correlation))?;
    revision_response(saved.revision, StatusCode::OK, Metadata::from(saved))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Metadata {
    id: Uuid,
    workspace_id: Uuid,
    owner_id: Uuid,
    name: String,
    status: String,
    published_version_id: Option<Uuid>,
    active_version_id: Option<Uuid>,
    next_run_at: Option<DateTime<Utc>>,
    revision: i64,
    draft_revision: i64,
    created_at: DateTime<Utc>,
    updated_at: DateTime<Utc>,
}

impl From<RuleSummary> for Metadata {
    /// Giữ metadata rule flat, không đưa trigger/action private vào collection.
    fn from(rule: RuleSummary) -> Self {
        Self {
            id: rule.id,
            workspace_id: rule.workspace_id,
            owner_id: rule.owner_id,
            name: rule.name,
            status: rule.status,
            published_version_id: rule.published_version_id,
            active_version_id: rule.active_version_id,
            next_run_at: rule.next_run_at,
            revision: rule.revision,
            draft_revision: rule.draft_revision,
            created_at: rule.created_at,
            updated_at: rule.updated_at,
        }
    }
}

#[derive(Serialize)]
struct Detail {
    #[serde(flatten)]
    metadata: Metadata,
    #[serde(flatten)]
    definition: RuleDraftDefinition,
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

/// Áp cache policy private cho document và metadata owner-only.
fn response<T: Serialize>(status: StatusCode, body: T) -> Response {
    let mut response = templates::json_response(status, body);
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("private, no-store"));
    response
}

/// Phát ETag strong từ aggregate đã lưu, cả khi draftRevision khác revision.
fn detail_response(
    status: StatusCode,
    draft: RuleDraft<RuleDraftDefinition>,
) -> Result<Response, HttpError> {
    let revision = draft.summary.revision;
    revision_response(
        revision,
        status,
        Detail {
            metadata: draft.summary.into(),
            definition: draft.definition,
        },
    )
}

/// Trả metadata hoặc draft đã commit, cùng strong ETag của aggregate revision.
fn revision_response(
    revision: i64,
    status: StatusCode,
    body: impl Serialize,
) -> Result<Response, HttpError> {
    let mut result = response(status, body);
    result.headers_mut().insert(
        ETAG,
        HeaderValue::from_str(&format!("\"{revision}\"")).map_err(|_| HttpError::unavailable())?,
    );
    Ok(result)
}

/**
 * Publish bản draft đã lưu với effective owner và CAS dưới capability inactive.
 * Param: state — service sử dụng pool có publication writer ACL đã xác minh.
 * Param: id — UUID của rule cần publish, kiểm dưới owner scope.
 * Param: request — user session, workspace, strong If-Match và đúng body activate=false.
 * Output: metadata đã commit và ETag của aggregate; giữ active version và lịch.
 */
async fn publish_inactive(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers().clone();
    let (proof, workspace) = rule_session(&state, &headers, true).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let body = read_json(request).await?;
    let correlation = Uuid::new_v4();
    let saved = state
        .rules
        .publish_inactive(
            &proof,
            workspace,
            id,
            correlation,
            || {
                let revision = owner_config::if_match(&headers, MAX_RULE_REVISION)?;
                allowed_fields(&body, &["activate"])?;
                match body.get("activate").and_then(Value::as_bool) {
                    Some(false) => Ok(revision),
                    Some(true) => Err(HttpError::unavailable()),
                    None => Err(HttpError::validation(422, "/activate", "TYPE")),
                }
            },
            crate::adapters::rule_version_digest::rule_version_digest,
        )
        .await
        .map_err(|error: HttpError| error.correlated(correlation))?;
    revision_response(saved.revision, StatusCode::OK, Metadata::from(saved))
}

/// Trả draft của owner và ETag aggregate, dùng cùng mã 404 cho ID thiếu hoặc ngoài scope.
async fn detail(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let (proof, workspace) = rule_session(&state, &headers, false).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let draft = state
        .rules
        .detail(&proof, workspace, id)
        .await
        .map_err(|error| {
            if error == ApplicationError::ResourceNotFound {
                HttpError::code(404, "RULE_NOT_FOUND")
            } else {
                templates::api_error(error)
            }
        })?;
    detail_response(StatusCode::OK, draft)
}

/// Kiểm scope trước decode cursor Rule và trả metadata owner với limit mặc định 20.
async fn list(
    State(state): State<HttpState>,
    headers: HeaderMap,
    query: Result<Query<PageQuery>, QueryRejection>,
) -> Result<Response, HttpError> {
    let (proof, workspace) = rule_session(&state, &headers, false).await?;
    let Query(query) = query.map_err(|_| HttpError::validation(400, "", "FORMAT"))?;
    let page = state
        .rules
        .list(
            &proof,
            workspace,
            query.limit.unwrap_or(20),
            |scope, now| {
                owner_config::decode_cursor(
                    &state.signing_key,
                    CURSOR_PURPOSE,
                    query.cursor.as_deref(),
                    scope,
                    now,
                )
                .map_err(|_| RulePageError::InvalidCursor)
            },
        )
        .await
        .map_err(|error| match error {
            RulePageError::InvalidCursor => HttpError::code(400, "CURSOR_INVALID"),
            RulePageError::Application(error) => templates::api_error(error),
        })?;
    let next_cursor = page
        .next_key
        .map(|key| {
            owner_config::encode_cursor(
                &state.signing_key,
                CURSOR_PURPOSE,
                key,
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

impl From<RuleWriteError> for HttpError {
    /// Giữ currentRevision riêng cho lỗi đã xác thực đúng owner, không echo input.
    fn from(error: RuleWriteError) -> Self {
        match error {
            RuleWriteError::Application(ApplicationError::ResourceNotFound) => {
                Self::code(404, "RULE_NOT_FOUND")
            }
            RuleWriteError::Application(error) => templates::api_error(error),
            RuleWriteError::VersionConflict(revision) => Self {
                details: json!({"currentRevision": revision}),
                ..Self::code(412, "VERSION_CONFLICT")
            },
            RuleWriteError::StateConflict => Self::code(409, "RULE_STATE_CONFLICT"),
            RuleWriteError::RevisionLimit => Self::code(409, "REVISION_LIMIT_REACHED"),
            RuleWriteError::AuditUnavailable => Self::code(503, "AUDIT_UNAVAILABLE"),
            RuleWriteError::Candidate { path, code, reason } => Self {
                details: json!({"fieldErrors":[{"path":path,"code":reason}]}),
                ..Self::code(422, code)
            },
        }
    }
}

/// Tạo draft từ body đầy đủ và authority của session, không nhận owner/revision của client.
async fn create(State(state): State<HttpState>, request: Request) -> Result<Response, HttpError> {
    let (proof, workspace) = rule_session(&state, request.headers(), true).await?;
    let body = read_json(request).await?;
    let correlation = Uuid::new_v4();
    let saved = state
        .rules
        .save(
            &proof,
            workspace,
            None,
            correlation,
            || Ok(1),
            |current| candidate(current, body),
        )
        .await
        .map_err(|error: HttpError| error.correlated(correlation))?;
    detail_response(StatusCode::CREATED, saved)
}

/// PATCH đúng aggregate revision; kiểm If-Match sau scope và trước validate candidate.
async fn patch(
    State(state): State<HttpState>,
    Path(id): Path<String>,
    request: Request,
) -> Result<Response, HttpError> {
    let headers = request.headers().clone();
    let (proof, workspace) = rule_session(&state, &headers, true).await?;
    let id = templates::exact_uuid(&id, "/id", 400)?;
    let body = read_json(request).await?;
    let correlation = Uuid::new_v4();
    let saved = state
        .rules
        .save(
            &proof,
            workspace,
            Some(id),
            correlation,
            || owner_config::if_match(&headers, MAX_RULE_REVISION),
            |current| candidate(current, body),
        )
        .await
        .map_err(|error: HttpError| error.correlated(correlation))?;
    detail_response(StatusCode::OK, saved)
}

/// Kiểm depth/null trước typed serde; thay nguyên top-level field rồi diff theo thứ tự contract.
pub(super) fn candidate(
    current: Option<&RuleDraft<RuleDraftDefinition>>,
    mut input: Map<String, Value>,
) -> Result<(DraftContent<RuleDraftDefinition>, Vec<RuleDraftField>), HttpError> {
    allowed_fields(
        &input,
        &[
            "name",
            "schemaVersion",
            "trigger",
            "conditions",
            "actions",
            "policy",
        ],
    )?;
    if input.is_empty() {
        return Err(HttpError::validation(422, "/", "EMPTY_PATCH"));
    }
    for (name, value) in &input {
        validate_json_node(value, 1, &format!("/{name}"))?;
    }
    let previous = current
        .map(|draft| serde_json::to_value(&draft.definition).map_err(|_| HttpError::unavailable()))
        .transpose()?;
    let name = match (input.remove("name"), current) {
        (Some(Value::String(name)), _) => DashboardName::new(&name)
            .map(|name| name.as_str().to_owned())
            .ok_or_else(|| HttpError::validation(422, "/name", "FORMAT"))?,
        (None, Some(draft)) => draft.summary.name.clone(),
        _ => return Err(HttpError::validation(422, "/name", "REQUIRED")),
    };
    let mut merged = previous
        .as_ref()
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    merged.extend(input);
    let definition: RuleDraftDefinition = serde_json::from_value(Value::Object(merged))
        .map_err(|_| HttpError::validation(422, "/", "DRAFT_SHAPE"))?;
    let canonical = serde_json::to_value(&definition).map_err(|_| HttpError::unavailable())?;
    let mut changed = Vec::new();
    if current.is_none_or(|draft| draft.summary.name != name) {
        changed.push(RuleDraftField::Name);
    }
    for field in [
        RuleDraftField::Trigger,
        RuleDraftField::Conditions,
        RuleDraftField::Actions,
        RuleDraftField::Policy,
    ] {
        let key = field.as_str();
        if previous
            .as_ref()
            .is_none_or(|before| !canonical_equal(&before[key], &canonical[key]))
        {
            changed.push(field);
        }
    }
    Ok((DraftContent { name, definition }, changed))
}

/// Chặn null và cây JSON quá sâu tại đường dẫn request, trước parser recursive.
fn validate_json_node(value: &Value, depth: u8, path: &str) -> Result<(), HttpError> {
    if depth > 32 {
        return Err(HttpError {
            details: json!({"fieldErrors":[{"path":path,"code":"JSON_DEPTH"}]}),
            ..HttpError::code(400, "VALIDATION_ERROR")
        });
    }
    match value {
        Value::Null => Err(HttpError {
            details: json!({"fieldErrors":[{"path":path,"code":"TYPE"}]}),
            ..HttpError::code(422, "VALIDATION_ERROR")
        }),
        Value::Array(items) => {
            for (index, item) in items.iter().enumerate() {
                validate_json_node(item, depth + 1, &format!("{path}/{index}"))?;
            }
            Ok(())
        }
        Value::Object(fields) => {
            for (key, item) in fields {
                let key = key.replace('~', "~0").replace('/', "~1");
                validate_json_node(item, depth + 1, &format!("{path}/{key}"))?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

/// So canonical JSON theo kiểu dữ liệu; chữ số khác cách biểu diễn không thành diff audit giả.
fn canonical_equal(left: &Value, right: &Value) -> bool {
    match (left, right) {
        (Value::Number(left), Value::Number(right)) => {
            let left = DecimalLiteral::new(&left.to_string());
            let right = DecimalLiteral::new(&right.to_string());
            left.is_some() && left == right
        }
        (Value::Array(left), Value::Array(right)) => {
            left.len() == right.len()
                && left
                    .iter()
                    .zip(right)
                    .all(|(left, right)| canonical_equal(left, right))
        }
        (Value::Object(left), Value::Object(right)) => {
            left.len() == right.len()
                && left.iter().all(|(key, value)| {
                    right
                        .get(key)
                        .is_some_and(|right| canonical_equal(value, right))
                })
        }
        _ => left == right,
    }
}
