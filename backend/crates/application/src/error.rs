//! Lỗi use case độc lập với SQLSTATE/HTTP và không mang dữ liệu nhạy cảm.

use iot_domain::identity::AccessFailure;
use std::fmt;

/// Kết quả business/infrastructure đã lọc; `CommitUnknown` không được tự replay mutation.
#[derive(Debug, PartialEq, Eq)]
pub enum ApplicationError {
    InvalidCredentials,
    RateLimited { retry_after_seconds: i64 },
    SessionInvalid,
    SessionExpired,
    SessionRevoked,
    PasswordChangeRequired,
    Forbidden,
    Conflict,
    AuthContextMismatch,
    IdempotencyConflict,
    WorkspaceQuotaExceeded,
    InvalidTransition,
    MemberExists,
    InvitationExists,
    InvalidInput,
    TimezoneInvalid,
    PreferenceRevisionConflict { current_revision: i64 },
    AuditUnavailable,
    PushInstallationStale,
    PushInstallationSequenceConflict,
    PushTokenConflict,
    PushUnavailable,
    PushPermissionRequired,
    PushInstallationDisabled,
    PushPreferenceDisabled,
    ReadAuthorityChanged,
    TemplateInvalid(iot_domain::template::TemplateValidation),
    DeviceOwnerInvalid,
    DeviceModelMismatch,
    DeviceModelUnsupported,
    DeviceTemplateNotPublished,
    DeviceExists,
    TemplateDraftExists,
    ResourceNotFound,
    ImmutableSchema,
    Unavailable,
    CommitUnknown,
    InvitationUnavailable,
    InvitationRecipientMismatch,
    GlobalAccountProtected,
    StaleRevision,
    DeviceArchived,
    LastAdminRequired,
}

impl fmt::Display for ApplicationError {
    /// In mã lỗi cố định, không đưa SQL/credential hoặc nội dung request vào chẩn đoán.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{self:?}")
    }
}
impl std::error::Error for ApplicationError {}

impl From<AccessFailure> for ApplicationError {
    /// Ánh xạ lý do domain từ chối quyền sang lỗi use case, không phụ thuộc framework transport.
    fn from(failure: AccessFailure) -> Self {
        match failure {
            AccessFailure::SessionInvalid => Self::SessionInvalid,
            AccessFailure::SessionExpired => Self::SessionExpired,
            AccessFailure::SessionRevoked => Self::SessionRevoked,
            AccessFailure::ContextMismatch => Self::Conflict,
            AccessFailure::PasswordChangeRequired => Self::PasswordChangeRequired,
            AccessFailure::Forbidden => Self::Forbidden,
        }
    }
}
