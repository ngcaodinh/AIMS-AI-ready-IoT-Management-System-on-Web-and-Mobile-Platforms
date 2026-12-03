//! Route đọc metadata cho operation credential. Producers lifecycle/cleanup có gate riêng.

use super::{
    HttpError, HttpState, require_empty_body, security,
    templates::{api_error, exact_uuid, json_response, scope},
};
use axum::{
    Router,
    extract::{Path, Request, State},
    http::{HeaderMap, StatusCode},
    response::Response,
    routing::get,
};
use chrono::{DateTime, Utc};
use iot_domain::provisioning::{
    CredentialOperation, DeliveryMode, DeliveryStatus, ProvisioningStatus,
};
use serde::Serialize;
use uuid::Uuid;

// Giới hạn và miền ký tự lấy nguyên từ Idempotency-Key trong templates-devices.v1.json.
const MIN_IDEMPOTENCY_KEY_BYTES: usize = 16;
const MAX_IDEMPOTENCY_KEY_BYTES: usize = 128;

/** Workspace lấy từ header chỉ là selector đầu vào, chưa phải bằng chứng membership hay quyền Admin. */
#[derive(Clone, Copy, PartialEq, Eq)]
struct ProvisioningWorkspaceSelector {
    workspace_id: Uuid,
}

impl ProvisioningWorkspaceSelector {
    /**
     * Parse selector workspace theo header v1; authorization vẫn phải được kiểm tra riêng trước use case.
     *
     * # Input
     * Param: headers — header selector chưa tin cậy của request.
     *
     * # Output
     * UUID workspace đã parse, không đại diện cho membership hoặc quyền thao tác.
     *
     * # Errors
     * Thiếu workspace, header mơ hồ hoặc UUID không đúng định dạng canonical.
     */
    fn from_headers(headers: &HeaderMap) -> Result<Self, HttpError> {
        let workspace = security::single_header(headers, "x-workspace-id")?
            .ok_or_else(|| HttpError::code(400, "WORKSPACE_REQUIRED"))?;
        Ok(Self {
            workspace_id: exact_uuid(workspace, "/headers/X-Workspace-Id", 400)?,
        })
    }
}

/** Idempotency key đã qua ranh giới header; không được ghi log hoặc dùng làm quyền truy cập. */
struct IdempotencyKey(String);

impl IdempotencyKey {
    /**
     * Parse header bắt buộc theo độ dài và printable ASCII của OpenAPI v1.
     *
     * # Input
     * Param: headers — header chưa tin cậy; duplicate bị từ chối bởi bộ đọc chung.
     *
     * # Output
     * Key opaque đã kiểm định để truyền tiếp tới use case khi dependency được kích hoạt.
     *
     * # Errors
     * Header thiếu, mơ hồ, ngoài 16–128 byte hoặc chứa ký tự ngoài `0x20..=0x7e`.
     */
    fn from_headers(headers: &HeaderMap) -> Result<Self, HttpError> {
        let key = security::single_header(headers, "idempotency-key")?
            .ok_or_else(|| HttpError::validation(400, "/headers/Idempotency-Key", "REQUIRED"))?;
        // Giữ nguyên key opaque; miền byte này khớp `^[ -~]+$` và không chuẩn hóa intent của client.
        if !(MIN_IDEMPOTENCY_KEY_BYTES..=MAX_IDEMPOTENCY_KEY_BYTES).contains(&key.len())
            || !key.bytes().all(|byte| (b' '..=b'~').contains(&byte))
        {
            return Err(HttpError::validation(
                400,
                "/headers/Idempotency-Key",
                "FORMAT",
            ));
        }
        Ok(Self(key.to_owned()))
    }
}

/** Input typed cho issue; không chứa secret và chưa gắn actor hay quyền đã xác minh. */
struct IssueCredentialInput {
    device_id: Uuid,
    workspace: ProvisioningWorkspaceSelector,
    idempotency_key: IdempotencyKey,
}

/** Input typed cho claim; operation và workspace là selector, không phải bằng chứng quyền. */
struct ClaimCredentialInput {
    operation_id: Uuid,
    workspace: ProvisioningWorkspaceSelector,
    idempotency_key: IdempotencyKey,
}

/**
 * Parse boundary của POST issue mà không đăng ký route, authorize, gọi service hoặc tạo credential.
 *
 * # Input
 * Param: path_device_id — selector UUID lấy từ path chưa tin cậy.
 * Param: headers — workspace và idempotency selector chưa tin cậy.
 * Param: request — request body phải rỗng theo contract USB v1.
 *
 * # Output
 * Selector typed để handler tương lai có thể authorize trước khi gọi use case.
 *
 * # Errors
 * Body không rỗng, header thiếu/sai hoặc path UUID không hợp lệ.
 */
async fn parse_issue_request(
    path_device_id: &str,
    headers: &HeaderMap,
    request: Request,
) -> Result<IssueCredentialInput, HttpError> {
    require_empty_body(request).await?;
    Ok(IssueCredentialInput {
        device_id: exact_uuid(path_device_id, "/id", 400)?,
        workspace: ProvisioningWorkspaceSelector::from_headers(headers)?,
        idempotency_key: IdempotencyKey::from_headers(headers)?,
    })
}

/**
 * Parse boundary của POST claim mà không đăng ký route, authorize, đọc escrow hoặc trả secret.
 *
 * # Input
 * Param: path_operation_id — selector UUID lấy từ path chưa tin cậy.
 * Param: headers — workspace và idempotency selector chưa tin cậy.
 * Param: request — request body phải rỗng theo contract USB v1.
 *
 * # Output
 * Selector typed để handler tương lai có thể authorize trước khi gọi use case.
 *
 * # Errors
 * Body không rỗng, header thiếu/sai hoặc path UUID không hợp lệ.
 */
async fn parse_claim_request(
    path_operation_id: &str,
    headers: &HeaderMap,
    request: Request,
) -> Result<ClaimCredentialInput, HttpError> {
    require_empty_body(request).await?;
    Ok(ClaimCredentialInput {
        operation_id: exact_uuid(path_operation_id, "/id", 400)?,
        workspace: ProvisioningWorkspaceSelector::from_headers(headers)?,
        idempotency_key: IdempotencyKey::from_headers(headers)?,
    })
}

/**
 * Đăng ký GET poll metadata; không có route tạo operation, phát secret hoặc gọi broker.
 *
 * # Output
 * Router có duy nhất endpoint poll được bảo vệ bởi session, workspace, Admin và initiator scope.
 */
pub(super) fn routes() -> Router<HttpState> {
    Router::new().route("/api/v1/provisioning-operations/{id}", get(poll))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct OperationDto<'a> {
    kind: &'static str,
    operation_id: Uuid,
    device_id: Uuid,
    delivery_mode: &'static str,
    status: &'static str,
    delivery_status: &'static str,
    secret_available: bool,
    escrow_expires_at: DateTime<Utc>,
    claimed_at: Option<DateTime<Utc>>,
    error_code: Option<&'a str>,
    retry_count: u32,
}

impl<'a> OperationDto<'a> {
    /**
     * Chiếu STATUS/CREDENTIAL allowlist, tính availability theo DB clock và trạng thái giao nhận.
     *
     * # Input
     * Param: operation — metadata đã lọc từ application, không mang secret.
     * Param: now — clock DB sau query dùng kiểm TTL.
     *
     * # Output
     * DTO metadata; không serial hóa ciphertext, verifier hoặc credential material.
     *
     * # Errors
     * Trả lỗi 503 đã lọc nếu trạng thái escrow và dấu claim mâu thuẫn.
     */
    fn new(operation: &'a CredentialOperation, now: DateTime<Utc>) -> Result<Self, HttpError> {
        // Chặn metadata mâu thuẫn để poll không suy đoán trạng thái claim.
        if matches!(
            (operation.delivery_status, operation.claimed_at.is_some()),
            (
                DeliveryStatus::Pending | DeliveryStatus::Available | DeliveryStatus::Expired,
                true
            ) | (DeliveryStatus::Claimed, false)
        ) {
            return Err(HttpError::unavailable());
        }
        let delivery = operation.delivery_at(now);
        Ok(Self {
            kind: "CREDENTIAL",
            operation_id: operation.operation_id,
            device_id: operation.device_id,
            delivery_mode: match operation.delivery_mode {
                DeliveryMode::UsbOneTime => "USB_ONE_TIME",
                DeliveryMode::EnrollmentBle => "ENROLLMENT_BLE",
            },
            status: match operation.status {
                ProvisioningStatus::Pending => "PENDING",
                ProvisioningStatus::Ready => "READY",
                ProvisioningStatus::Failed => "FAILED",
            },
            delivery_status: match delivery {
                DeliveryStatus::Pending => "PENDING",
                DeliveryStatus::Available => "AVAILABLE",
                DeliveryStatus::Claimed => "CLAIMED",
                DeliveryStatus::Expired => "EXPIRED",
                DeliveryStatus::Unavailable => "UNAVAILABLE",
            },
            secret_available: operation.status == ProvisioningStatus::Ready
                && delivery == DeliveryStatus::Available
                && operation.claimed_at.is_none(),
            escrow_expires_at: operation.escrow_expires_at,
            claimed_at: operation.claimed_at,
            error_code: operation.error_code.as_deref(),
            retry_count: operation.retry_count,
        })
    }
}

#[derive(Serialize)]
struct MetadataResponse<'a> {
    kind: &'static str,
    operation: OperationDto<'a>,
}

/**
 * Đọc operation cho current Admin initiator và trả đúng discriminator của poll contract.
 *
 * # Input
 * Param: state — read-only poll service và các secret transport trong RAM.
 * Param: headers — credential/workspace selector chưa được tin cậy.
 * Param: id — operation UUID trong path, không tự cấp quyền.
 *
 * # Output
 * HTTP 200 STATUS/CREDENTIAL metadata, không query hoặc trả escrow.
 *
 * # Errors
 * Session/workspace/Admin/initiator, UUID sai dạng hoặc storage đã lọc.
 */
async fn poll(
    State(state): State<HttpState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, HttpError> {
    let scope = scope(&state, &headers, false).await?;
    let id = exact_uuid(&id, "/id", 400)?;
    let (operation, now) = state
        .provisioning
        .poll(&scope.proof, scope.workspace_id, id)
        .await
        .map_err(api_error)?;
    Ok(json_response(
        StatusCode::OK,
        MetadataResponse {
            kind: "STATUS",
            operation: OperationDto::new(&operation, now)?,
        },
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use chrono::TimeDelta;

    /** Tạo header fixture tổng hợp đúng hình dạng input của USB v1. */
    fn valid_headers() -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-workspace-id",
            "00000000-0000-4000-8000-000000000101".parse().unwrap(),
        );
        headers.insert("idempotency-key", "0123456789abcdef".parse().unwrap());
        headers
    }

    /** Tạo request body rỗng để kiểm định parser mà không gọi router hoặc provider. */
    fn empty_request() -> Request {
        Request::new(Body::empty())
    }

    /** Parse issue thành selector typed, chưa cấp quyền hay tạo operation. */
    #[tokio::test]
    async fn issue_input_parses_v1_selectors_without_authorizing() {
        let headers = valid_headers();
        let device_id = "00000000-0000-4000-8000-000000000201";
        let parsed = parse_issue_request(device_id, &headers, empty_request())
            .await
            .unwrap_or_else(|_| panic!("valid issue selectors should parse"));

        assert_eq!(parsed.device_id.to_string(), device_id);
        assert_eq!(
            parsed.workspace.workspace_id.to_string(),
            "00000000-0000-4000-8000-000000000101"
        );
        assert_eq!(parsed.idempotency_key.0, "0123456789abcdef");
    }

    /** Parse claim theo cùng scope header nhưng giữ operation identity riêng. */
    #[tokio::test]
    async fn claim_input_parses_v1_selectors_without_reading_escrow() {
        let headers = valid_headers();
        let operation_id = "00000000-0000-4000-8000-000000000301";
        let parsed = parse_claim_request(operation_id, &headers, empty_request())
            .await
            .unwrap_or_else(|_| panic!("valid claim selectors should parse"));

        assert_eq!(parsed.operation_id.to_string(), operation_id);
        assert_eq!(
            parsed.workspace.workspace_id.to_string(),
            "00000000-0000-4000-8000-000000000101"
        );
        assert_eq!(parsed.idempotency_key.0, "0123456789abcdef");
    }

    /** Reject body JSON, malformed workspace and short keys before bất kỳ use case nào. */
    #[tokio::test]
    async fn inactive_post_parsers_reject_body_and_invalid_selectors() {
        let device_id = "00000000-0000-4000-8000-000000000201";
        let headers = valid_headers();
        assert!(
            parse_issue_request(device_id, &headers, Request::new(Body::from("{}")),)
                .await
                .is_err()
        );

        let mut invalid_workspace = valid_headers();
        invalid_workspace.insert("x-workspace-id", "not-a-uuid".parse().unwrap());
        assert!(ProvisioningWorkspaceSelector::from_headers(&invalid_workspace).is_err());

        let mut short_key = valid_headers();
        short_key.insert("idempotency-key", "short".parse().unwrap());
        assert!(IdempotencyKey::from_headers(&short_key).is_err());
    }

    /** Poll DTO chỉ chiếu metadata từ operation pending, không tạo trạng thái sẵn sàng hay bundle. */
    #[test]
    fn operation_dto_stays_metadata_only_for_pending_operation() {
        let now = DateTime::<Utc>::from_timestamp(1_800_000_000, 0).unwrap();
        let operation = CredentialOperation {
            operation_id: Uuid::from_u128(0x301),
            device_id: Uuid::from_u128(0x201),
            delivery_mode: DeliveryMode::UsbOneTime,
            status: ProvisioningStatus::Pending,
            delivery_status: DeliveryStatus::Pending,
            escrow_expires_at: now + TimeDelta::minutes(10),
            claimed_at: None,
            error_code: None,
            retry_count: 0,
        };
        let payload = serde_json::to_value(MetadataResponse {
            kind: "STATUS",
            operation: OperationDto::new(&operation, now)
                .unwrap_or_else(|_| panic!("pending operation metadata must be readable")),
        })
        .unwrap();

        assert_eq!(payload["operation"]["status"], "PENDING");
        assert_eq!(payload["operation"]["deliveryStatus"], "PENDING");
        assert_eq!(payload["operation"]["secretAvailable"], false);
        assert!(payload["operation"].get("credential").is_none());
        assert!(payload["operation"].get("password").is_none());
    }

    /** Kiểm trạng thái mâu thuẫn, TTL và không mở lại escrow đã consume. */
    #[test]
    fn operation_dto_rejects_inconsistent_claim_evidence() {
        let now = DateTime::<Utc>::from_timestamp(1_800_000_000, 0).unwrap();
        let mut operation = CredentialOperation {
            operation_id: Uuid::from_u128(0x301),
            device_id: Uuid::from_u128(0x201),
            delivery_mode: DeliveryMode::UsbOneTime,
            status: ProvisioningStatus::Ready,
            delivery_status: DeliveryStatus::Available,
            escrow_expires_at: now + TimeDelta::minutes(10),
            claimed_at: None,
            error_code: None,
            retry_count: 0,
        };

        for (state, claimed_at) in [
            (DeliveryStatus::Available, Some(now)),
            (DeliveryStatus::Pending, Some(now)),
            (DeliveryStatus::Expired, Some(now)),
            (DeliveryStatus::Claimed, None),
        ] {
            operation.delivery_status = state;
            operation.claimed_at = claimed_at;
            let Err(error) = OperationDto::new(&operation, now) else {
                panic!("inconsistent claim metadata must be rejected");
            };
            assert_eq!(error.status, 503);
            assert_eq!(error.code, "SERVICE_UNAVAILABLE");
        }

        operation.delivery_status = DeliveryStatus::Claimed;
        operation.claimed_at = Some(now);
        let claimed = OperationDto::new(&operation, now + TimeDelta::minutes(11))
            .unwrap_or_else(|_| panic!("confirmed metadata must remain readable"));
        assert_eq!(claimed.delivery_status, "CLAIMED");
        assert!(!claimed.secret_available);

        operation.delivery_status = DeliveryStatus::Available;
        operation.claimed_at = None;
        let expired = OperationDto::new(&operation, operation.escrow_expires_at)
            .unwrap_or_else(|_| panic!("expired metadata must remain readable"));
        assert_eq!(expired.delivery_status, "EXPIRED");
        assert!(!expired.secret_available);
    }
}
