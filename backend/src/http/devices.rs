//! Registry wire. Tạo identity cloud và khả năng đã pin, tách riêng provisioning và presence.

use super::{
    HttpError, HttpState,
    template_wire::{self, CommandOutput, field_error},
    templates::{api_error, exact_uuid, json_response, metadata_patch_scope, scope},
};
use axum::{
    Router,
    body::to_bytes,
    extract::{Query, Request, State, rejection::QueryRejection},
    http::{HeaderMap, HeaderValue, StatusCode, header::CACHE_CONTROL},
    response::{IntoResponse, Response},
    routing::get,
};
use chrono::{DateTime, Utc};
use iot_application::error::ApplicationError;
use iot_domain::{
    device::{
        DeviceDraft, DeviceMetadataPatch, DeviceMetadataValidation, DeviceRecord,
        valid_device_serial,
    },
    template::TemplateDraft,
    template_snapshot::TemplateVersionSnapshot,
};
use serde::{
    Deserialize, Serialize,
    de::{MapAccess, Visitor},
};
use serde_json::value::RawValue;
use std::{collections::BTreeMap, fmt};
use uuid::Uuid;

/**
 * Đăng ký POST registry và GET recovery exact để caller dùng sau mất response.
 *
 * # Output
 * Router có hai endpoint; handlers tự yêu cầu session/workspace và mutation CSRF thích hợp.
 */
pub(super) fn routes() -> Router<HttpState> {
    Router::new()
        .route("/api/v1/devices", get(recover).post(register))
        .route("/api/v1/devices/{id}", get(detail).patch(patch_metadata))
        .route("/api/v1/devices/{id}/presence", get(presence))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DeviceDto<'a> {
    id: Uuid,
    workspace_id: Uuid,
    owner_id: Uuid,
    template_version_id: Uuid,
    serial: &'a str,
    name: &'a str,
    model: &'a str,
    room: Option<&'a str>,
    tags: Vec<&'a str>,
    lifecycle: &'a str,
    connectivity: &'a str,
    last_seen: Option<DateTime<Utc>>,
    firmware_version: Option<&'a str>,
    firmware_digest: Option<&'a str>,
    hardware_revision: Option<&'a str>,
    credential_status: &'a str,
    maintenance: &'a str,
    capabilities: Vec<CommandOutput<'a>>,
    revision: i64,
    created_at: DateTime<Utc>,
    updated_at: DateTime<Utc>,
}

impl<'a> DeviceDto<'a> {
    /**
     * Dựng DTO từ registry đã lưu và schema immutable đúng pin.
     *
     * # Input
     * Param: device — metadata persisted, không phải dữ liệu body ban đầu.
     * Param: template — content đã xác minh từ version UUID của device.
     *
     * # Output
     * DTO response không chứa escrow, credential principal hoặc secret.
     *
     * # Errors
     * Cấu hình đã lưu không serialize được sẽ trả lỗi dependency đã lọc.
     */
    fn from_record(
        device: &'a DeviceRecord,
        template: &'a TemplateDraft,
    ) -> Result<Self, HttpError> {
        Ok(Self {
            id: device.pin.device_id,
            workspace_id: device.pin.workspace_id,
            owner_id: device.pin.owner_user_id,
            template_version_id: device.pin.template_version_id,
            serial: &device.serial_number,
            name: &device.name,
            model: &device.model,
            room: device.room.as_deref(),
            tags: device.tags.iter().map(String::as_str).collect(),
            lifecycle: &device.lifecycle,
            connectivity: &device.connectivity,
            last_seen: device.last_seen,
            firmware_version: device.firmware_version.as_deref(),
            firmware_digest: device.firmware_digest.as_deref(),
            hardware_revision: device.hardware_revision.as_deref(),
            credential_status: &device.credential_status,
            maintenance: &device.maintenance,
            capabilities: template_wire::capabilities(template)?,
            revision: device.revision,
            created_at: device.created_at,
            updated_at: device.updated_at,
        })
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PinnedTemplateSnapshotDto<'a> {
    id: Uuid,
    schema_version: u8,
    #[serde(flatten)]
    configuration: template_wire::PinnedConfiguration<'a>,
}

impl<'a> PinnedTemplateSnapshotDto<'a> {
    /// Serialize content từ version UUID đã pin, không đọc draft/root hiện hành.
    fn from_snapshot(snapshot: &'a TemplateVersionSnapshot) -> Result<Self, HttpError> {
        Ok(Self {
            id: snapshot.template_version_id,
            schema_version: 1,
            configuration: template_wire::pinned_configuration(snapshot.content.draft())?,
        })
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DeviceDetailDto<'a> {
    #[serde(flatten)]
    device: DeviceDto<'a>,
    template_snapshot: PinnedTemplateSnapshotDto<'a>,
    snapshot_at: DateTime<Utc>,
}

impl<'a> DeviceDetailDto<'a> {
    /// Mở rộng đúng Device DTO FEAT-007 bằng pin immutable và server read time.
    fn from_record(
        device: &'a DeviceRecord,
        template: &'a TemplateVersionSnapshot,
        snapshot_at: DateTime<Utc>,
    ) -> Result<Self, HttpError> {
        Ok(Self {
            device: DeviceDto::from_record(device, template.content.draft())?,
            template_snapshot: PinnedTemplateSnapshotDto::from_snapshot(template)?,
            snapshot_at,
        })
    }
}

#[derive(Serialize)]
struct NextStep {
    #[serde(rename = "type")]
    step_type: &'static str,
    methods: [&'static str; 2],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RegisteredDto<'a> {
    #[serde(flatten)]
    device: DeviceDto<'a>,
    next_step: NextStep,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RecoveryPage<'a> {
    items: Vec<DeviceDto<'a>>,
    next_cursor: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RecoveryQuery {
    serial: String,
}

/// Map lỗi registry thành code public, giữ cùng lỗi duplicate ở mọi workspace.
/**
 * Ánh xạ lỗi registry thành mã API ổn định mà không lộ natural key hoặc tenant khác.
 *
 * # Input
 * Param: error — lỗi use case đã loại dữ liệu SQL/request.
 *
 * # Output
 * HTTP error tương ứng với duplicate, owner, model, draft pin hoặc authority/storage.
 */
fn registration_error(error: ApplicationError) -> HttpError {
    match error {
        ApplicationError::DeviceExists => HttpError::code(409, "DEVICE_EXISTS"),
        ApplicationError::DeviceOwnerInvalid => HttpError::code(422, "OWNER_INVALID"),
        ApplicationError::DeviceModelMismatch | ApplicationError::DeviceModelUnsupported => {
            HttpError::code(422, "MODEL_MISMATCH")
        }
        ApplicationError::DeviceTemplateNotPublished => {
            HttpError::code(422, "TEMPLATE_NOT_PUBLISHED")
        }
        other => api_error(other),
    }
}

/**
 * Đăng ký device dưới current Admin, exact published pin và active owner.
 *
 * # Input
 * Param: state — application services và session authority của composition.
 * Param: headers — credential, workspace và CSRF boundary chưa được tin cậy.
 * Param: request — JSON strict chỉ nhận serial/name/model/templateVersionId/ownerId.
 *
 * # Output
 * HTTP 201 receipt sau commit cùng capability từ đúng version đã pin.
 *
 * # Errors
 * Validation, quyền/CSRF, model/owner, duplicate hoặc lỗi dependency đã lọc.
 */
async fn register(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Result<Response, HttpError> {
    let scope = scope(&state, &headers, true).await?;
    let fields = template_wire::read_fields(request).await?;
    fields.allow(
        &["serial", "name", "model", "templateVersionId", "ownerId"],
        "",
    )?;
    let serial = fields.required::<String>("serial", "")?;
    if !valid_device_serial(&serial) {
        return Err(field_error(422, "VALIDATION_ERROR", "/serial", "FORMAT"));
    }
    let draft = DeviceDraft {
        serial_number: serial,
        name: fields.required("name", "")?,
        model: fields.required("model", "")?,
        template_version_id: exact_uuid(
            &fields.required::<String>("templateVersionId", "")?,
            "/templateVersionId",
            422,
        )?,
        owner_user_id: exact_uuid(&fields.required::<String>("ownerId", "")?, "/ownerId", 422)?,
    };
    let correlation = Uuid::new_v4();
    let (receipt, schema) = state
        .devices
        .register_with_schema(&scope.proof, scope.workspace_id, draft, correlation)
        .await
        .map_err(|error| registration_error(error).correlated(correlation))?;
    let device = DeviceRecord::from(receipt);
    Ok(json_response(
        StatusCode::CREATED,
        RegisteredDto {
            device: DeviceDto::from_record(&device, schema.draft())?,
            next_step: NextStep {
                step_type: "SELECT_SETUP_METHOD",
                methods: ["USB", "QR_BLE"],
            },
        },
    ))
}

/**
 * Khôi phục receipt theo serial exact để caller đối soát response bị mất.
 *
 * # Input
 * Param: state — application services và authority của composition.
 * Param: headers — session/workspace selector chưa được tin cậy.
 * Param: query — serial exact; lookup luôn giới hạn current workspace/Admin.
 *
 * # Output
 * Trang zero-or-one device metadata từ version UUID đã pin; không xác nhận tenant khác.
 *
 * # Errors
 * Query/serial sai dạng, authority hoặc lỗi storage đã lọc.
 */
async fn recover(
    State(state): State<HttpState>,
    headers: HeaderMap,
    query: Result<Query<RecoveryQuery>, QueryRejection>,
) -> Result<Response, HttpError> {
    let scope = scope(&state, &headers, false).await?;
    let Query(query) = query.map_err(|_| HttpError::validation(422, "/serial", "FORMAT"))?;
    if !valid_device_serial(&query.serial) {
        return Err(HttpError::validation(422, "/serial", "FORMAT"));
    }
    let device = state
        .devices
        .recover(&scope.proof, scope.workspace_id, &query.serial)
        .await
        .map_err(registration_error)?;
    let items = device
        .as_ref()
        .map(|(device, schema)| DeviceDto::from_record(device, schema.draft()))
        .transpose()?
        .into_iter()
        .collect();
    Ok(json_response(
        StatusCode::OK,
        RecoveryPage {
            items,
            next_cursor: None,
        },
    ))
}

/**
 * Đọc UUID detail bằng current workspace và serializer của immutable template pin.
 *
 * # Input
 * Param: state — service đã composition dưới auth/runtime repository hiện hành.
 * Param: headers — session và workspace selector cần resolve lại.
 * Param: id — UUID device; không cấp quyền và không chọn template version.
 *
 * # Output
 * Device DTO FEAT-007 cùng template snapshot đúng pin và `snapshotAt`; không có telemetry riêng.
 * Mọi response của route dùng `Cache-Control: private, no-store`, kể cả lỗi JSON.
 *
 * # Errors
 * Missing, foreign hoặc không được assign đều dùng `RESOURCE_NOT_FOUND`.
 */
async fn detail(State(state): State<HttpState>, headers: HeaderMap, request: Request) -> Response {
    // Chuyển extractor vào future theo giá trị để Request<Body> không bị mượn qua await trong Handler.
    let result: Result<Response, HttpError> = async move {
        let scope = scope(&state, &headers, false).await?;
        let raw_id = request.uri().path().rsplit('/').next().unwrap_or_default();
        let id = decode_path_segment(raw_id)?;
        let device_id = exact_uuid(&id, "/id", 400)?;
        let detail = state
            .devices
            .detail(&scope.proof, scope.workspace_id, device_id)
            .await
            .map_err(api_error)?;
        Ok(json_response(
            StatusCode::OK,
            DeviceDetailDto::from_record(&detail.device, &detail.template, detail.snapshot_at)?,
        ))
    }
    .await;
    let mut response = match result {
        Ok(response) => response,
        Err(error) => error.into_response(),
    };
    // Gắn policy tại route boundary sau serialization để lỗi auth, scope và validation không bị lưu cache.
    private_no_store(response)
}

/// Đọc snapshot presence v2 với cùng scope như detail; cả lỗi cũng không được cache.
async fn presence(State(state): State<HttpState>, headers: HeaderMap, request: Request) -> Response {
    let result: Result<Response, HttpError> = async move {
        let scope = scope(&state, &headers, false).await?;
        let raw_id = request.uri().path().rsplit('/').nth(1).unwrap_or_default();
        let id = exact_uuid(&decode_path_segment(raw_id)?, "/id", 400)?;
        let snapshot = state
            .command_admission
            .presence(&scope.proof, scope.workspace_id, id)
            .await
            .map_err(api_error)?;
        Ok(json_response(
            StatusCode::OK,
            serde_json::json!({
                "workspaceId": scope.workspace_id,
                "deviceId": id,
                "lifecycle": snapshot.lifecycle,
                "connectivity": snapshot.connectivity,
                "lastSeen": snapshot.last_seen,
                "presenceVersion": snapshot.presence_version,
                "snapshotTime": snapshot.snapshot_time,
                "clockStatus": snapshot.clock_status,
            }),
        ))
    }
    .await;
    private_no_store(result.unwrap_or_else(IntoResponse::into_response))
}

/**
 * Patch metadata sau khi xác thực scope/read/Admin rồi mới kiểm If-Match và body.
 * Input: headers chưa tin cậy, request body và UUID segment; CSRF được yêu cầu như mutation.
 * Output: DeviceDTO trực tiếp sau CAS commit, với no-store trên mọi nhánh.
 * Errors: precedence theo contract; foreign/unassigned 404 và readable non-Admin 403 che validation.
 */
async fn patch_metadata(
    State(state): State<HttpState>,
    headers: HeaderMap,
    request: Request,
) -> Response {
    let result: Result<Response, HttpError> = async move {
        let scope = metadata_patch_scope(&state, &headers, async |proof, transport| {
            state
                .auth
                .inspect_session_with_context_error(proof, transport, false)
                .await
        })
        .await?;
        let raw_id = request.uri().path().rsplit('/').next().unwrap_or_default();
        let id = decode_path_segment(raw_id)?;
        let device_id = exact_uuid(&id, "/id", 400)?;
        state
            .devices
            .authorize_metadata_patch(&scope.proof, scope.workspace_id, device_id)
            .await
            .map_err(metadata_error)?;
        let expected_revision = if_match_revision(&headers)?;
        let patch = read_metadata_patch(request)
            .await?
            .normalize()
            .map_err(metadata_validation_error)?;
        let updated = state
            .devices
            .patch_metadata(
                &scope.proof,
                scope.workspace_id,
                device_id,
                expected_revision,
                patch,
                Uuid::new_v4(),
            )
            .await
            .map_err(metadata_error)?;
        Ok(json_response(
            StatusCode::OK,
            DeviceDto::from_record(&updated.device, updated.template.content.draft())?,
        ))
    }
    .await;
    let response = match result {
        Ok(response) => response,
        Err(error) => error.into_response(),
    };
    private_no_store(response)
}

/// Áp dụng policy cache ở biên device detail/PATCH, kể cả response lỗi đã serialize.
fn private_no_store(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("private, no-store"));
    response
}

/// Parse đúng một revision positive signed bigint có quote kép; không nhận ETag/list/wildcard.
fn if_match_revision(headers: &HeaderMap) -> Result<i64, HttpError> {
    let mut values = headers.get_all("if-match").iter();
    let Some(value) = values.next() else {
        return Err(HttpError::code(428, "PRECONDITION_REQUIRED"));
    };
    if values.next().is_some() {
        return Err(HttpError::code(400, "INVALID_IF_MATCH"));
    }
    let value = value
        .to_str()
        .map_err(|_| HttpError::code(400, "INVALID_IF_MATCH"))?;
    let bytes = value.as_bytes();
    if bytes.len() < 3 || bytes[0] != b'"' || bytes[bytes.len() - 1] != b'"' {
        return Err(HttpError::code(400, "INVALID_IF_MATCH"));
    }
    let digits = &value[1..value.len() - 1];
    if digits.is_empty()
        || digits.starts_with('0')
        || !digits.bytes().all(|digit| digit.is_ascii_digit())
    {
        return Err(HttpError::code(400, "INVALID_IF_MATCH"));
    }
    digits
        .parse::<i64>()
        .ok()
        .filter(|revision| *revision > 0)
        .ok_or_else(|| HttpError::code(400, "INVALID_IF_MATCH"))
}

// Đồng bộ với DevicePatch.x-immutable-fields; chỉ dùng tên cố định để dựng lỗi.
const IMMUTABLE_METADATA_FIELDS: &[&str] = &[
    "id",
    "workspaceId",
    "ownerId",
    "serial",
    "model",
    "templateVersionId",
    "revision",
    "lifecycle",
    "connectivity",
    "lastSeen",
    "firmwareVersion",
    "firmwareDigest",
    "hardwareRevision",
    "credentialStatus",
    "maintenance",
    "capabilities",
    "createdAt",
    "updatedAt",
];

/// JSON object giữ raw fields để phân biệt omitted/null và path an toàn của key lặp đầu tiên.
struct MetadataFields {
    fields: BTreeMap<String, Box<RawValue>>,
    duplicate_path: Option<&'static str>,
}

impl<'de> Deserialize<'de> for MetadataFields {
    /// Yêu cầu object JSON; visitor ghi nhận key lặp để từ chối trước khi dùng fields.
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_map(MetadataFieldsVisitor)
    }
}

struct MetadataFieldsVisitor;

impl<'de> Visitor<'de> for MetadataFieldsVisitor {
    type Value = MetadataFields;

    /// Lỗi parser cố định, không chứa tên/value do caller gửi.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a JSON object with unique keys")
    }

    /// Ghi nhận key lặp đầu tiên; chỉ phản hồi path thuộc ba trường metadata được phép sửa.
    fn visit_map<M: MapAccess<'de>>(self, mut access: M) -> Result<MetadataFields, M::Error> {
        let mut fields = BTreeMap::new();
        let mut duplicate_path = None;
        while let Some((key, value)) = access.next_entry::<String, Box<RawValue>>()? {
            let path = match key.as_str() {
                "name" => "/name",
                "room" => "/room",
                "tags" => "/tags",
                _ => "",
            };
            if fields.insert(key, value).is_some() && duplicate_path.is_none() {
                duplicate_path = Some(path);
            }
        }
        Ok(MetadataFields {
            fields,
            duplicate_path,
        })
    }
}

/**
 * Đọc patch metadata tối đa64 KiB, từ chối key lặp/unknown và giữ null chỉ hợp lệ cho room.
 * Input: body HTTP đã qua authorization preflight; content-type phải là application/json.
 * Output: partial patch chưa normalize; domain kiểm NFC, length, duplicate tags sau đó.
 * Errors: 400 JSON/key syntax, 415 content type, 413 body limit, 422 shape/type/immutable.
 */
async fn read_metadata_patch(request: Request) -> Result<DeviceMetadataPatch, HttpError> {
    let content_types = request.headers().get_all("content-type");
    let mut content_types = content_types.iter();
    let Some(content_type) = content_types.next() else {
        return Err(HttpError::validation(415, "", "CONTENT_TYPE"));
    };
    if content_types.next().is_some()
        || !content_type
            .to_str()
            .ok()
            .and_then(|value| value.split(';').next())
            .is_some_and(|media| media.trim().eq_ignore_ascii_case("application/json"))
    {
        return Err(HttpError::validation(415, "", "CONTENT_TYPE"));
    }
    let bytes = to_bytes(request.into_body(), 65_536)
        .await
        .map_err(|_| HttpError::validation(413, "", "BODY_TOO_LARGE"))?;
    let raw = serde_json::from_slice::<Box<RawValue>>(&bytes)
        .map_err(|_| HttpError::validation(400, "", "MALFORMED_JSON"))?;
    let MetadataFields {
        fields,
        duplicate_path,
    } = serde_json::from_str(raw.get()).map_err(|_| HttpError::validation(422, "", "TYPE"))?;
    if let Some(path) = duplicate_path {
        return Err(HttpError::validation(400, path, "DUPLICATE_FIELD"));
    }
    for key in fields.keys() {
        if !["name", "room", "tags"].contains(&key.as_str())
            && !IMMUTABLE_METADATA_FIELDS.contains(&key.as_str())
        {
            return Err(field_error(422, "VALIDATION_ERROR", "", "UNKNOWN_FIELD"));
        }
    }
    for &key in IMMUTABLE_METADATA_FIELDS {
        if fields.contains_key(key) {
            return Err(field_error(
                422,
                "FIELD_IMMUTABLE",
                &format!("/{key}"),
                "FIELD_IMMUTABLE",
            ));
        }
    }
    let name = fields
        .get("name")
        .map(|value| {
            serde_json::from_str::<String>(value.get())
                .map_err(|_| field_error(422, "VALIDATION_ERROR", "/name", "TYPE"))
        })
        .transpose()?;
    let room = fields
        .get("room")
        .map(|value| {
            serde_json::from_str::<Option<String>>(value.get())
                .map_err(|_| field_error(422, "VALIDATION_ERROR", "/room", "TYPE"))
        })
        .transpose()?;
    let tags = fields
        .get("tags")
        .map(|value| parse_metadata_tags(value.get()))
        .transpose()?;
    Ok(DeviceMetadataPatch { name, room, tags })
}

/// Parse array tag từng phần tử để field error có index, không phản chiếu giá trị sai.
fn parse_metadata_tags(raw: &str) -> Result<Vec<String>, HttpError> {
    let values = serde_json::from_str::<Vec<Box<RawValue>>>(raw)
        .map_err(|_| field_error(422, "VALIDATION_ERROR", "/tags", "TYPE"))?;
    values
        .iter()
        .enumerate()
        .map(|(index, value)| {
            serde_json::from_str::<String>(value.get()).map_err(|_| {
                field_error(422, "VALIDATION_ERROR", &format!("/tags/{index}"), "TYPE")
            })
        })
        .collect()
}

/// Ánh xạ lỗi normalize domain sang path/code metadata đã pin.
fn metadata_validation_error(error: DeviceMetadataValidation) -> HttpError {
    match error {
        DeviceMetadataValidation::EmptyPatch => {
            field_error(422, "VALIDATION_ERROR", "", "EMPTY_PATCH")
        }
        DeviceMetadataValidation::NameInvalid => {
            field_error(422, "VALIDATION_ERROR", "/name", "FORMAT")
        }
        DeviceMetadataValidation::RoomInvalid => {
            field_error(422, "VALIDATION_ERROR", "/room", "FORMAT")
        }
        DeviceMetadataValidation::TagsTooMany => {
            field_error(422, "VALIDATION_ERROR", "/tags", "MAX_ITEMS")
        }
        DeviceMetadataValidation::TagInvalid(index) => {
            field_error(422, "VALIDATION_ERROR", &format!("/tags/{index}"), "FORMAT")
        }
        DeviceMetadataValidation::TagDuplicate(index) => field_error(
            422,
            "VALIDATION_ERROR",
            &format!("/tags/{index}"),
            "DUPLICATE",
        ),
    }
}

/// Ánh xạ kết quả CAS metadata, phân biệt lifecycle, context phiên và lỗi giao dịch.
fn metadata_error(error: ApplicationError) -> HttpError {
    match error {
        ApplicationError::DeviceArchived => HttpError::code(409, "DEVICE_STATE_CONFLICT"),
        ApplicationError::AuthContextMismatch => HttpError::context_mismatch(),
        ApplicationError::Conflict => HttpError::unavailable(),
        ApplicationError::StaleRevision => HttpError::code(412, "VERSION_CONFLICT"),
        ApplicationError::InvalidInput => HttpError::code(422, "VALIDATION_ERROR"),
        other => api_error(other),
    }
}

fn decode_path_segment(value: &str) -> Result<String, HttpError> {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            let high = bytes
                .get(index + 1)
                .and_then(|byte| hex_digit(*byte))
                .ok_or_else(invalid_device_id)?;
            let low = bytes
                .get(index + 2)
                .and_then(|byte| hex_digit(*byte))
                .ok_or_else(invalid_device_id)?;
            decoded.push((high << 4) | low);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(decoded).map_err(|_| invalid_device_id())
}

fn hex_digit(value: u8) -> Option<u8> {
    match value {
        b'0'..=b'9' => Some(value - b'0'),
        b'a'..=b'f' => Some(value - b'a' + 10),
        b'A'..=b'F' => Some(value - b'A' + 10),
        _ => None,
    }
}

fn invalid_device_id() -> HttpError {
    field_error(400, "VALIDATION_ERROR", "/id", "FORMAT")
}

#[cfg(test)]
mod tests {
    use super::{
        ApplicationError, HeaderMap, HeaderValue, HttpState, IntoResponse, Uuid, metadata_error,
        metadata_patch_scope, private_no_store,
    };
    use crate::http::security;
    use iot_domain::identity::ClientType;

    /// Kiểm lỗi lookup typed qua admission PATCH thật, dùng pool lazy để không mở kết nối.
    #[tokio::test]
    async fn metadata_admission_distinguishes_storage_abort_from_web_context() {
        let pool = sqlx::postgres::PgPoolOptions::new()
            .connect_lazy("postgresql://test@127.0.0.1:1/unused")
            .unwrap();
        let origin = "http://localhost:5173";
        let state = HttpState::new(pool, [19; 32], origin).await.unwrap();
        let context = Uuid::from_u128(1);
        let token = "a".repeat(64);
        let mut bearer = HeaderMap::new();
        bearer.insert("authorization", format!("Bearer {token}").parse().unwrap());
        bearer.insert(
            "x-workspace-id",
            Uuid::from_u128(2).to_string().parse().unwrap(),
        );
        let mut web = bearer.clone();
        web.remove("authorization");
        web.insert("cookie", format!("iot_session={token}").parse().unwrap());
        web.insert("origin", HeaderValue::from_static(origin));
        web.insert("x-auth-context-id", context.to_string().parse().unwrap());
        web.insert(
            "x-csrf-token",
            security::sign(&state.signing_key, b"csrf-v1:", context.as_bytes())
                .parse()
                .unwrap(),
        );

        for (headers, transport, expected_context, failure, status, code) in [
            (
                &bearer,
                ClientType::Android,
                None,
                ApplicationError::Conflict,
                503,
                "SERVICE_UNAVAILABLE",
            ),
            (
                &web,
                ClientType::Web,
                Some(context),
                ApplicationError::Conflict,
                503,
                "SERVICE_UNAVAILABLE",
            ),
            (
                &web,
                ClientType::Web,
                Some(context),
                ApplicationError::AuthContextMismatch,
                409,
                "AUTH_CONTEXT_MISMATCH",
            ),
        ] {
            let error = metadata_patch_scope(&state, headers, async |proof, actual_transport| {
                assert_eq!(actual_transport, transport);
                assert_eq!(proof.expected_context, expected_context);
                Err(failure)
            })
            .await
            .err()
            .expect("session lookup failure must stop metadata admission");
            assert_eq!((error.status, error.code), (status, code));
            assert_eq!(error.details, serde_json::json!({}));
            let response = private_no_store(error.into_response());
            assert_eq!(response.headers()["cache-control"], "private, no-store");
        }
    }

    /// Khóa mã PATCH cho lifecycle, Web context, revision và lỗi PostgreSQL đã được adapter lọc.
    #[test]
    fn metadata_errors_distinguish_archived_from_transaction_conflict() {
        for (error, status, code) in [
            (
                ApplicationError::DeviceArchived,
                409,
                "DEVICE_STATE_CONFLICT",
            ),
            (
                ApplicationError::AuthContextMismatch,
                409,
                "AUTH_CONTEXT_MISMATCH",
            ),
            (ApplicationError::Conflict, 503, "SERVICE_UNAVAILABLE"),
            (ApplicationError::Unavailable, 503, "SERVICE_UNAVAILABLE"),
            (ApplicationError::CommitUnknown, 503, "SERVICE_UNAVAILABLE"),
            (ApplicationError::StaleRevision, 412, "VERSION_CONFLICT"),
        ] {
            let response = metadata_error(error);
            assert_eq!((response.status, response.code), (status, code));
        }
    }
}
