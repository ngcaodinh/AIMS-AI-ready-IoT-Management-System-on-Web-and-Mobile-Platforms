//! Manifest audit cho use case đã build; kiểu hữu hạn không nhận secret hoặc free text.

use crate::{
    device::DeviceMetadataField,
    membership::{MembershipSnapshot, MembershipStatus},
    telemetry_history::{Aggregate, HistoryRange, Resolution},
    workspace::WorkspaceRole,
};
use uuid::Uuid;

/// Hai series vận hành hữu hạn; không dùng email, digest hoặc correlation làm metric label.
#[derive(Clone, Copy)]
pub enum FailureAuditKind {
    Login,
    PasswordChange,
}

/// Metadata member không chứa alias/email; diff chỉ nêu tên trường đã đổi.
#[derive(Debug)]
pub struct MembershipAudit {
    pub user_id: Uuid,
    pub revision_before: i64,
    pub revision_after: i64,
    pub authorization_version_before: i64,
    pub authorization_version_after: i64,
    pub role_before: WorkspaceRole,
    pub role_after: WorkspaceRole,
    pub status_before: MembershipStatus,
    pub status_after: MembershipStatus,
    pub alias_changed: bool,
    pub no_op: bool,
    pub diff: Vec<&'static str>,
}

impl MembershipAudit {
    /**
     * Chụp transition đã authorize, chỉ ghi tên trường đổi và không sao chép hồ sơ riêng.
     * Input
     * Param: before — member dưới khóa trước CAS.
     * Param: after — member cùng identity sau transition hợp lệ.
     * Output: ID/enum/counter, cờ no-op và diff allowlist; không giữ nội dung alias/email.
     */
    #[must_use]
    pub fn between(before: &MembershipSnapshot, after: &MembershipSnapshot) -> Self {
        let mut diff = Vec::with_capacity(3);
        if before.role != after.role {
            diff.push("role");
        }
        if before.status != after.status {
            diff.push("status");
        }
        if before.alias != after.alias {
            diff.push("alias");
        }
        Self {
            user_id: before.user_id,
            revision_before: before.revision,
            revision_after: after.revision,
            authorization_version_before: before.authorization_version,
            authorization_version_after: after.authorization_version,
            role_before: before.role,
            role_after: after.role,
            status_before: before.status,
            status_after: after.status,
            alias_changed: before.alias != after.alias,
            no_op: diff.is_empty(),
            diff,
        }
    }
}

/// Metadata export chỉ nhận filter kỹ thuật, cận UTC và số lượng; không có dữ liệu đọc.
#[derive(Debug)]
pub struct TelemetryExportAudit {
    pub device_id: Uuid,
    pub row_count: u64,
    pub byte_count: u64,
    pub streams: Vec<String>,
    pub resolution: Resolution,
    pub aggregate: Option<Aggregate>,
    pub requested: HistoryRange,
    pub coverage: Option<HistoryRange>,
}

/// Mỗi variant là một điểm audit đã triển khai; không có API nhận JSON, tên, email hoặc credential.
#[derive(Debug)]
pub enum AuditDetail {
    RuleDraftSaved(RuleDraftAudit),
    RulePublished(RulePublicationAudit),
    RuleLifecycleChanged(RuleLifecycleAudit),
    TelemetryExportPrepared(TelemetryExportAudit),
    CommandAdmitted {
        command_id: Uuid,
    },
    DashboardCreated {
        dashboard_id: Uuid,
    },
    DashboardChanged {
        dashboard_id: Uuid,
        revision: i64,
        deleted: bool,
        name_changed: bool,
        widgets_changed: bool,
    },
    EventAcknowledged {
        event_id: Uuid,
        revision: i64,
    },
    EventResolved {
        event_id: Uuid,
        revision: i64,
    },
    DeviceRegistered {
        device_id: Uuid,
        template_version_id: Uuid,
        actuator_count: u64,
    },
    DeviceMetadataPatched {
        device_id: Uuid,
        revision_before: i64,
        revision_after: i64,
        changed_fields: Vec<DeviceMetadataField>,
        no_op: bool,
    },
    DeviceSuspendAdmitted {
        device_id: Uuid,
        operation_id: Uuid,
        revision_before: i64,
        revision_after: i64,
        lifecycle_epoch: i64,
        occurred_at: chrono::DateTime<chrono::Utc>,
    },
    LoginFailed,
    LoginSucceeded {
        session_id: Uuid,
        limited: bool,
    },
    Logout {
        session_id: Uuid,
    },
    PasswordChangeFailed {
        user_id: Uuid,
    },
    PasswordChanged {
        user_id: Uuid,
    },
    WorkspaceCreated {
        workspace_id: Uuid,
    },
    InvitationCreated {
        invitation_id: Uuid,
        role: WorkspaceRole,
    },
    InvitationAccepted {
        invitation_id: Uuid,
        grant_generation: i64,
    },
    InvitationRevoked {
        invitation_id: Uuid,
        revision_before: i64,
        revision_after: i64,
    },
    TemporaryAccountCreated {
        user_id: Uuid,
    },
    MembershipCreated {
        user_id: Uuid,
        role: WorkspaceRole,
    },
    PreferencesChanged {
        user_id: Uuid,
        revision_before: i64,
        revision_after: i64,
        timezone_changed: bool,
    },
    WorkspacePushPreferenceChanged {
        user_id: Uuid,
        revision_before: i64,
        revision_after: i64,
        push_enabled_changed: bool,
        min_severity_changed: bool,
    },
    NotificationRead {
        notification_id: Uuid,
    },
    PushTestAdmitted {
        notification_id: Uuid,
    },
    TemplateCreated {
        template_id: Uuid,
    },
    TemplateDraftChanged {
        template_id: Uuid,
        revision_before: i64,
        revision_after: i64,
    },
    TemplatePublished {
        template_id: Uuid,
        template_version_id: Uuid,
        version_number: i32,
        revision_before: i64,
        revision_after: i64,
    },
    TemporaryPasswordReset {
        user_id: Uuid,
    },
    MembershipLastAdminDenied {
        user_id: Uuid,
    },
    MembershipResetAdmitted {
        user_id: Uuid,
        revision_before: i64,
        revision_after: i64,
    },
    MembershipChanged(MembershipAudit),
    RealtimeTicketIssued {
        ticket_id: Uuid,
    },
}

impl AuditDetail {
    /// Chọn action từ manifest nội bộ; client không thể gán event tùy ý qua chuỗi request.
    #[must_use]
    pub const fn event_type(&self) -> &'static str {
        match self {
            Self::RuleDraftSaved(audit) => audit.event_type(),
            Self::RulePublished(_) => "RULE_PUBLISHED",
            Self::RuleLifecycleChanged(audit) => audit.operation.event_type(),
            Self::TelemetryExportPrepared(_) => "DATA_EXPORTED",
            Self::CommandAdmitted { .. } => "COMMAND_ADMITTED",
            Self::DashboardCreated { .. } => "DASHBOARD_CREATED",
            Self::DashboardChanged { deleted: true, .. } => "DASHBOARD_DELETED",
            Self::DashboardChanged { .. } => "DASHBOARD_UPDATED",
            Self::EventAcknowledged { .. } => "EVENT_ACKNOWLEDGED",
            Self::EventResolved { .. } => "EVENT_RESOLVED",
            Self::DeviceRegistered { .. } => "DEVICE_REGISTERED",
            Self::DeviceMetadataPatched { .. } => "DEVICE_METADATA_PATCHED",
            Self::DeviceSuspendAdmitted { .. } => "DEVICE_SUSPEND_ADMITTED",
            Self::LoginFailed => "LOGIN_FAILED",
            Self::LoginSucceeded { .. } => "LOGIN_SUCCEEDED",
            Self::Logout { .. } => "LOGOUT",
            Self::PasswordChangeFailed { .. } => "PASSWORD_CHANGE_FAILED",
            Self::PasswordChanged { .. } => "PASSWORD_CHANGED",
            Self::WorkspaceCreated { .. } => "WORKSPACE_CREATED",
            Self::InvitationCreated { .. } => "INVITATION_CREATED",
            Self::InvitationAccepted { .. } => "INVITATION_ACCEPTED",
            Self::InvitationRevoked { .. } => "INVITATION_REVOKED",
            Self::TemporaryAccountCreated { .. } => "TEMPORARY_ACCOUNT_CREATED",
            Self::MembershipCreated { .. } => "MEMBERSHIP_CREATED",
            Self::PreferencesChanged { .. } => "PREFERENCES_CHANGED",
            Self::WorkspacePushPreferenceChanged { .. } => "WORKSPACE_PUSH_PREFERENCE_CHANGED",
            Self::NotificationRead { .. } => "NOTIFICATION_READ",
            Self::PushTestAdmitted { .. } => "PUSH_TEST_ADMITTED",
            Self::TemplateCreated { .. } => "TEMPLATE_CREATED",
            Self::TemplateDraftChanged { .. } => "TEMPLATE_DRAFT_CHANGED",
            Self::TemplatePublished { .. } => "TEMPLATE_PUBLISHED",
            Self::TemporaryPasswordReset { .. } => "TEMPORARY_PASSWORD_RESET",
            Self::MembershipLastAdminDenied { .. } => "MEMBERSHIP_LAST_ADMIN_DENIED",
            Self::MembershipResetAdmitted { .. } => "MEMBERSHIP_RESET_ADMITTED",
            Self::MembershipChanged(_) => "MEMBERSHIP_CHANGED",
            Self::RealtimeTicketIssued { .. } => "REALTIME_TICKET_ISSUED",
        }
    }

    /// Giữ enum storage hiện hành; SUCCESS của mutation chỉ nói commit DB, không chứng nhận thiết bị.
    #[must_use]
    pub const fn outcome(&self) -> &'static str {
        match self {
            Self::LoginFailed
            | Self::PasswordChangeFailed { .. }
            | Self::MembershipLastAdminDenied { .. } => "FAILURE",
            _ => "SUCCESS",
        }
    }

    /// Lý do hữu hạn không chứa lỗi provider, email hoặc nội dung người dùng nhập.
    #[must_use]
    pub const fn reason_code(&self) -> &'static str {
        match self {
            Self::RuleDraftSaved(audit) => audit.event_type(),
            Self::RulePublished(_) => "RULE_PUBLISHED",
            Self::RuleLifecycleChanged(audit) => audit.operation.event_type(),
            Self::TelemetryExportPrepared(_) => "EXPORT_PREPARED",
            Self::CommandAdmitted { .. } => "COMMAND_ADMITTED",
            Self::DashboardCreated { .. } => "DASHBOARD_CREATED",
            Self::DashboardChanged { deleted: true, .. } => "DASHBOARD_DELETED",
            Self::DashboardChanged { .. } => "DASHBOARD_UPDATED",
            Self::EventAcknowledged { .. } => "EVENT_ACKNOWLEDGED",
            Self::EventResolved { .. } => "EVENT_RESOLVED",
            Self::DeviceRegistered { .. } => "DEVICE_REGISTRY_CREATED",
            Self::DeviceMetadataPatched { .. } => "DEVICE_METADATA_PATCHED",
            Self::DeviceSuspendAdmitted { .. } => "DEVICE_SUSPEND_ADMITTED",
            Self::LoginFailed | Self::PasswordChangeFailed { .. } => "INVALID_CREDENTIALS",
            Self::LoginSucceeded { .. } => "CREDENTIALS_VERIFIED",
            Self::Logout { .. } => "SELF_LOGOUT",
            Self::PasswordChanged { .. } => "SELF_PASSWORD_CHANGED",
            Self::WorkspaceCreated { .. } => "WORKSPACE_CREATED",
            Self::InvitationCreated { .. } => "INVITATION_ISSUED",
            Self::InvitationAccepted { .. } => "INVITATION_ACCEPTED",
            Self::InvitationRevoked { .. } => "ADMIN_INVITATION_REVOKED",
            Self::TemporaryAccountCreated { .. } => "ADMIN_TEMPORARY_CREATE",
            Self::MembershipCreated { .. } => "MEMBERSHIP_ADMITTED",
            Self::PreferencesChanged { .. } => "SELF_PREFERENCES_CHANGED",
            Self::WorkspacePushPreferenceChanged { .. } => "SELF_PUSH_PREFERENCE_CHANGED",
            Self::NotificationRead { .. } => "SELF_NOTIFICATION_READ",
            Self::PushTestAdmitted { .. } => "SELF_PUSH_TEST_ADMITTED",
            Self::TemplateCreated { .. } => "TEMPLATE_CREATED",
            Self::TemplateDraftChanged { .. } => "TEMPLATE_DRAFT_REPLACED",
            Self::TemplatePublished { .. } => "TEMPLATE_PUBLISHED",
            Self::TemporaryPasswordReset { .. } => "ADMIN_TEMPORARY_RESET",
            Self::MembershipLastAdminDenied { .. } => "LAST_ADMIN_REQUIRED",
            Self::MembershipResetAdmitted { .. } => "TEMPORARY_RESET_ADMITTED",
            Self::MembershipChanged(_) => "MEMBERSHIP_PATCHED",
            Self::RealtimeTicketIssued { .. } => "REALTIME_TICKET_ISSUED",
        }
    }

    /// Resource chỉ là snapshot lịch sử; anonymous failure không được dựng account identity giả.
    #[must_use]
    pub const fn resource(&self) -> Option<(&'static str, Uuid)> {
        match self {
            Self::RuleDraftSaved(audit) => Some(("RULE", audit.rule_id)),
            Self::RulePublished(audit) => Some(("RULE", audit.rule_id)),
            Self::RuleLifecycleChanged(audit) => Some(("RULE", audit.rule_id)),
            Self::TelemetryExportPrepared(export) => Some(("DEVICE", export.device_id)),
            Self::CommandAdmitted { command_id } => Some(("COMMAND", *command_id)),
            Self::DashboardCreated { dashboard_id }
            | Self::DashboardChanged { dashboard_id, .. } => Some(("DASHBOARD", *dashboard_id)),
            Self::EventAcknowledged { event_id, .. } | Self::EventResolved { event_id, .. } => {
                Some(("EVENT", *event_id))
            }
            Self::DeviceRegistered { device_id, .. }
            | Self::DeviceMetadataPatched { device_id, .. }
            | Self::DeviceSuspendAdmitted { device_id, .. } => Some(("DEVICE", *device_id)),
            Self::LoginFailed => None,
            Self::LoginSucceeded { session_id, .. } | Self::Logout { session_id } => {
                Some(("SESSION", *session_id))
            }
            Self::PasswordChangeFailed { user_id }
            | Self::PasswordChanged { user_id }
            | Self::TemporaryPasswordReset { user_id, .. }
            | Self::TemporaryAccountCreated { user_id }
            | Self::PreferencesChanged { user_id, .. } => Some(("USER", *user_id)),
            Self::WorkspaceCreated { workspace_id } => Some(("WORKSPACE", *workspace_id)),
            Self::NotificationRead { notification_id }
            | Self::PushTestAdmitted { notification_id } => {
                Some(("NOTIFICATION", *notification_id))
            }
            Self::InvitationCreated { invitation_id, .. }
            | Self::InvitationAccepted { invitation_id, .. }
            | Self::InvitationRevoked { invitation_id, .. } => Some(("INVITATION", *invitation_id)),
            Self::MembershipChanged(member) => Some(("MEMBERSHIP", member.user_id)),
            Self::MembershipResetAdmitted { user_id, .. }
            | Self::WorkspacePushPreferenceChanged { user_id, .. }
            | Self::MembershipCreated { user_id, .. }
            | Self::MembershipLastAdminDenied { user_id } => Some(("MEMBERSHIP", *user_id)),
            Self::RealtimeTicketIssued { ticket_id } => Some(("WEBSOCKET_TICKET", *ticket_id)),
            Self::TemplateCreated { template_id }
            | Self::TemplateDraftChanged { template_id, .. } => Some(("TEMPLATE", *template_id)),
            Self::TemplatePublished {
                template_version_id,
                ..
            } => Some(("TEMPLATE_VERSION", *template_version_id)),
        }
    }

    /// Khóa scope theo action; global credential evidence không được gán workspace để đọc qua tenant audit.
    #[must_use]
    pub const fn is_workspace_scoped(&self) -> bool {
        matches!(
            self,
            Self::WorkspaceCreated { .. }
                | Self::RuleDraftSaved(_)
                | Self::RulePublished(_)
                | Self::RuleLifecycleChanged(_)
                | Self::DashboardCreated { .. }
                | Self::DashboardChanged { .. }
                | Self::TelemetryExportPrepared(_)
                | Self::CommandAdmitted { .. }
                | Self::WorkspacePushPreferenceChanged { .. }
                | Self::NotificationRead { .. }
                | Self::PushTestAdmitted { .. }
                | Self::EventAcknowledged { .. }
                | Self::EventResolved { .. }
                | Self::DeviceRegistered { .. }
                | Self::DeviceMetadataPatched { .. }
                | Self::DeviceSuspendAdmitted { .. }
                | Self::InvitationCreated { .. }
                | Self::InvitationAccepted { .. }
                | Self::InvitationRevoked { .. }
                | Self::MembershipCreated { .. }
                | Self::MembershipChanged(_)
                | Self::MembershipLastAdminDenied { .. }
                | Self::MembershipResetAdmitted { .. }
                | Self::RealtimeTicketIssued { .. }
                | Self::TemplateCreated { .. }
                | Self::TemplateDraftChanged { .. }
                | Self::TemplatePublished { .. }
        )
    }
}

/// Field audit khóa theo thứ tự canonical, không chứa dữ liệu draft do người dùng gửi.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleDraftField {
    Name,
    Trigger,
    Conditions,
    Actions,
    Policy,
}

impl RuleDraftField {
    /// Chuyển field nội bộ thành tên v1 để serialize diff đã redacted.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Name => "name",
            Self::Trigger => "trigger",
            Self::Conditions => "conditions",
            Self::Actions => "actions",
            Self::Policy => "policy",
        }
    }
}

/// Chỉ giữ provenance và metadata finite của một draft save.
#[derive(Debug)]
pub struct RuleDraftAudit {
    pub rule_id: Uuid,
    pub previous_revisions: Option<(i64, i64)>,
    pub revision: i64,
    pub draft_revision: i64,
    pub changed: Vec<RuleDraftField>,
    pub occurred_at: chrono::DateTime<chrono::Utc>,
}

/// Metadata hữu hạn của publication, tách khỏi definition và digest.
#[derive(Debug)]
pub struct RulePublicationAudit {
    pub rule_id: Uuid,
    pub revision_before: i64,
    pub revision_after: i64,
    pub source_draft_revision: i64,
    pub published_before: Option<Uuid>,
    pub published_after: Uuid,
    pub status_before: crate::rule_lifecycle::RuleStatus,
    pub status_after: crate::rule_lifecycle::RuleStatus,
    pub occurred_at: chrono::DateTime<chrono::Utc>,
}

/// Nguồn ghi FEAT030-C riêng; không suy provenance từ event_type khi đọc audit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleLifecycleOperation {
    Disable,
    Archive,
}

impl RuleLifecycleOperation {
    /// Trả loại audit hữu hạn do service sở hữu cho từng transition.
    pub const fn event_type(self) -> &'static str {
        match self {
            Self::Disable => "RULE_DISABLED",
            Self::Archive => "RULE_ARCHIVED",
        }
    }

    /// Trả entry point đã chốt để phân biệt producer HTTP với worker bất đồng bộ.
    pub const fn entry_point(self) -> &'static str {
        match self {
            Self::Disable => "POST /api/v1/rules/{id}/disable",
            Self::Archive => "POST /api/v1/rules/{id}/archive",
        }
    }
}

#[derive(Debug)]
pub struct RuleLifecycleAudit {
    pub rule_id: Uuid,
    pub operation: RuleLifecycleOperation,
    pub revision_before: i64,
    pub revision_after: i64,
    pub status_before: crate::rule_lifecycle::RuleStatus,
    pub status_after: crate::rule_lifecycle::RuleStatus,
    pub previous_active: Option<Uuid>,
    pub obsolete_generation: Option<i64>,
    pub occurred_at: chrono::DateTime<chrono::Utc>,
}

impl RuleDraftAudit {
    /// Phân biệt create với PATCH hợp lệ, kể cả no-op đã tăng revision.
    const fn event_type(&self) -> &'static str {
        if self.previous_revisions.is_some() {
            "RULE_DRAFT_CHANGED"
        } else {
            "RULE_DRAFT_CREATED"
        }
    }
}
