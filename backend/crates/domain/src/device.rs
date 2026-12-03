//! Registry cloud và quyền đọc schema theo pin; không coi đăng ký là bằng chứng firmware đã chạy.

use crate::workspace::{WorkspaceAdmission, WorkspaceRole};
use chrono::{DateTime, Utc};
use std::collections::BTreeSet;
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

/// Lỗi hữu hạn không mang serial, metadata hoặc identity của tenant khác.
#[derive(Debug, PartialEq, Eq)]
pub enum DeviceValidation {
    SerialInvalid,
    NameInvalid,
    ModelUnsupported,
    ModelMismatch,
}

/// Trường metadata được phép ghi, giữ đúng thứ tự canonical dùng trong audit và outbox.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceMetadataField {
    Name,
    Room,
    Tags,
}

impl DeviceMetadataField {
    /// Trả tên trường allowlist mà không lấy chuỗi tùy ý từ request.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Name => "name",
            Self::Room => "room",
            Self::Tags => "tags",
        }
    }
}

/// Lỗi metadata ổn định để HTTP dựng path/code mà không phản chiếu giá trị đầu vào.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceMetadataValidation {
    EmptyPatch,
    NameInvalid,
    RoomInvalid,
    TagsTooMany,
    TagInvalid(usize),
    TagDuplicate(usize),
}

/// Patch partial trước normalize; None của room bên trong Some biểu thị clear tường minh.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DeviceMetadataPatch {
    pub name: Option<String>,
    pub room: Option<Option<String>>,
    pub tags: Option<Vec<String>>,
}

impl DeviceMetadataPatch {
    /**
     * Chuẩn hóa NFC/trim và kiểm length theo Unicode code point, giữ nguyên thứ tự tag.
     * Input: giá trị partial đã parse; room Some(None) hoặc chuỗi rỗng có nghĩa clear.
     * Output: patch canonical để so sánh và lưu; tag trùng sau normalize bị từ chối.
     * Errors: EmptyPatch hoặc field lỗi hữu hạn, kể cả NUL mà PostgreSQL text không lưu được.
     */
    pub fn normalize(mut self) -> Result<Self, DeviceMetadataValidation> {
        if self.name.is_none() && self.room.is_none() && self.tags.is_none() {
            return Err(DeviceMetadataValidation::EmptyPatch);
        }
        if let Some(name) = self.name.take() {
            let normalized = normalize_metadata_text(&name);
            if normalized.contains('\0') || !(1..=100).contains(&normalized.chars().count()) {
                return Err(DeviceMetadataValidation::NameInvalid);
            }
            self.name = Some(normalized);
        }
        if let Some(room) = self.room.take() {
            let normalized = room.map(|value| normalize_metadata_text(&value));
            if normalized
                .as_ref()
                .is_some_and(|value| value.contains('\0') || value.chars().count() > 100)
            {
                return Err(DeviceMetadataValidation::RoomInvalid);
            }
            self.room = Some(normalized.filter(|value| !value.is_empty()));
        }
        if let Some(tags) = self.tags.take() {
            if tags.len() > 10 {
                return Err(DeviceMetadataValidation::TagsTooMany);
            }
            let mut seen = BTreeSet::new();
            let mut normalized_tags = Vec::with_capacity(tags.len());
            for (index, tag) in tags.into_iter().enumerate() {
                let normalized = normalize_metadata_text(&tag);
                if normalized.contains('\0') || !(1..=30).contains(&normalized.chars().count()) {
                    return Err(DeviceMetadataValidation::TagInvalid(index));
                }
                if !seen.insert(normalized.clone()) {
                    return Err(DeviceMetadataValidation::TagDuplicate(index));
                }
                normalized_tags.push(normalized);
            }
            self.tags = Some(normalized_tags);
        }
        Ok(self)
    }
}

/// Intent đầu ra đỏ nhạy cảm; chỉ mang identity, revision và tên field allowlist.
pub struct DeviceUpdatedIntent {
    pub event_id: Uuid,
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub revision: i64,
    pub changed_fields: Vec<DeviceMetadataField>,
    pub occurred_at: DateTime<Utc>,
}

/// Snapshot row tối thiểu được khóa cho CAS, không kéo runtime/credential vào quyền ghi metadata.
pub struct DeviceMetadataSnapshot {
    pub pin: DevicePin,
    pub name: String,
    pub room: Option<String>,
    pub tags: Vec<String>,
    pub lifecycle: String,
    pub revision: i64,
    pub updated_at: DateTime<Utc>,
}

/// Chuẩn hóa khoảng trắng ngoài biên rồi NFC; không đổi hoa/thường hoặc sắp xếp tags.
fn normalize_metadata_text(value: &str) -> String {
    value.trim().nfc().collect()
}

/// Model đã qua bootstrap `PoC`, truyền tường minh từ composition; không có default cho phép tất cả.
#[derive(Clone)]
pub struct ApprovedDeviceModels(Vec<String>);

impl ApprovedDeviceModels {
    /**
     * Nhận allowlist được operator phê duyệt để registry không nhận model tùy ý từ template.
     * Input
     * Param: models — mã model exact đã có bằng chứng bootstrap, không lấy từ request.
     * Output: policy đóng.
     * # Errors
     * `ModelUnsupported` nếu rỗng hoặc có mã rỗng.
     */
    pub fn new(models: Vec<String>) -> Result<Self, DeviceValidation> {
        if models.is_empty() || models.iter().any(|model| model.trim().is_empty()) {
            return Err(DeviceValidation::ModelUnsupported);
        }
        Ok(Self(models))
    }

    /**
     * Kiểm snapshot và allowlist độc lập, tránh template tự khai model làm bằng chứng phần cứng.
     * Input
     * Param: requested — mã trong intent registry.
     * Param: published — mã model của snapshot published đã resolve đúng tenant.
     * Output: hợp lệ khi exact match và thuộc allowlist.
     * # Errors
     * Mismatch hoặc unsupported khi model chưa được phép.
     */
    pub fn validate(&self, requested: &str, published: &str) -> Result<(), DeviceValidation> {
        if requested != published {
            return Err(DeviceValidation::ModelMismatch);
        }
        if !self.0.iter().any(|model| model == requested) {
            return Err(DeviceValidation::ModelUnsupported);
        }
        Ok(())
    }
}

/// Input registry không có workspace, hardware, firmware, credential hoặc trạng thái client tự khai.
#[derive(Clone)]
pub struct DeviceDraft {
    pub serial_number: String,
    pub name: String,
    pub model: String,
    pub template_version_id: Uuid,
    pub owner_user_id: Uuid,
}

impl DeviceDraft {
    /**
     * Kiểm shape registry sau khi adapter chuẩn hóa tên NFC; serial giữ exact byte theo OQ-DEVICE-001.
     * Input
     * Param: self — input có tên NFC, được trim tại đây; UUID chỉ là selector cần authorize riêng.
     * Output: draft hợp lệ.
     * # Errors
     * `SerialInvalid`/`NameInvalid`, không phản chiếu nội dung đầu vào.
     */
    pub fn validate(mut self) -> Result<Self, DeviceValidation> {
        if !valid_device_serial(&self.serial_number) {
            return Err(DeviceValidation::SerialInvalid);
        }
        self.name = self.name.trim().to_owned();
        if !(1..=100).contains(&self.name.chars().count()) {
            return Err(DeviceValidation::NameInvalid);
        }
        Ok(self)
    }
}

/// Kiểm serial opaque ASCII; cùng rule cho registry và recovery, không trim hoặc case-fold.
#[must_use]
pub fn valid_device_serial(value: &str) -> bool {
    let serial = value.as_bytes();
    (1..=64).contains(&serial.len())
        && serial[0].is_ascii_alphanumeric()
        && serial
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._:-".contains(byte))
}

/// Projection identity tối thiểu để resolve schema; không đưa verifier hoặc provisioning escrow ra ngoài.
#[derive(Debug)]
pub struct DevicePin {
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub owner_user_id: Uuid,
    pub template_version_id: Uuid,
}

impl DevicePin {
    /**
     * Giới hạn đọc schema theo assignment hiện hành và đúng workspace trước khi load published content.
     * Input
     * Param: admission — quyền member hiện hành đã resolve cùng transaction, không role client gửi.
     * Output: true khi Admin trong tenant hoặc owner; false dùng cùng not-found cho foreign/unassigned.
     */
    #[must_use]
    pub fn permits_schema(&self, admission: &WorkspaceAdmission) -> bool {
        self.workspace_id == admission.workspace_id
            && (admission.role == WorkspaceRole::Admin || self.owner_user_id == admission.user_id)
    }
}

/// Biên nhận registry sau commit; transport còn phải dựng `DeviceDTO` theo contract, không có secret.
pub struct RegisteredDevice {
    pub pin: DevicePin,
    pub serial_number: String,
    pub name: String,
    pub model: String,
    pub created_at: DateTime<Utc>,
    pub actuator_count: u64,
}

/// Projection registry phục vụ recovery, giữ identity/presence riêng và không mang dữ liệu credential.
pub struct DeviceRecord {
    pub pin: DevicePin,
    pub serial_number: String,
    pub name: String,
    pub room: Option<String>,
    pub tags: Vec<String>,
    pub model: String,
    pub lifecycle: String,
    pub connectivity: String,
    pub last_seen: Option<DateTime<Utc>>,
    pub firmware_version: Option<String>,
    pub firmware_digest: Option<String>,
    pub hardware_revision: Option<String>,
    pub credential_status: String,
    pub maintenance: String,
    pub revision: i64,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl From<RegisteredDevice> for DeviceRecord {
    /// Dựng projection ban đầu từ receipt đã commit; registry chưa có observations hoặc secret.
    fn from(device: RegisteredDevice) -> Self {
        Self {
            pin: device.pin,
            serial_number: device.serial_number,
            name: device.name,
            room: None,
            tags: Vec::new(),
            model: device.model,
            lifecycle: "REGISTERED".to_owned(),
            connectivity: "UNKNOWN".to_owned(),
            last_seen: None,
            firmware_version: None,
            firmware_digest: None,
            hardware_revision: None,
            credential_status: "PROVISIONING".to_owned(),
            maintenance: "NONE".to_owned(),
            revision: 1,
            created_at: device.created_at,
            updated_at: device.created_at,
        }
    }
}
