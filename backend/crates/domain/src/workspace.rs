//! Scope tenant và validation workspace không phụ thuộc storage/framework.

use crate::identity::{AccessFailure, Principal};
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

/// Vai trò workspace hữu hạn; không có global role suy ra từ account.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WorkspaceRole {
    Admin,
    User,
}

/// Đầu vào đã validate về hình dạng; tồn tại timezone cần catalog port kiểm riêng.
pub struct WorkspaceDraft {
    pub name: String,
    pub description: Option<String>,
    pub timezone: String,
}

impl WorkspaceDraft {
    /**
     * Chuẩn hóa tên và chặn input ngoài hợp đồng trước khi mở transaction mutation.
     * Input
     * Param: name — tên cần NFC, trim, kiểm1–100 Unicode scalar và loại control character.
     * Param: description — mô tả plain text tùy chọn tối đa500 scalar, không chứa NUL; empty thành None.
     * Param: timezone — tên timezone không chứa NUL, cần adapter kiểm tồn tại.
     * Output: draft có shape hợp lệ hoặc None; không nhận creator/role từ request.
     */
    pub fn new(name: &str, description: Option<&str>, timezone: &str) -> Option<Self> {
        let normalized_name: String = name.nfc().collect();
        if normalized_name.chars().any(char::is_control) {
            return None;
        }
        let name = normalized_name.trim();
        // Chặn NUL trước khi gửi giá trị text sang PostgreSQL.
        if !(1..=100).contains(&name.chars().count())
            || description.is_some_and(|text| text.contains('\0') || text.chars().count() > 500)
            || timezone.is_empty()
            || timezone.len() > 100
            || timezone.contains('\0')
        {
            return None;
        }
        Some(Self {
            name: name.to_owned(),
            description: description
                .filter(|text| !text.is_empty())
                .map(str::to_owned),
            timezone: timezone.to_owned(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::WorkspaceDraft;

    /// Xác minh create chuẩn hóa NFC/trim và gom description rỗng thành null.
    #[test]
    fn workspace_draft_normalizes_name_and_empty_description() {
        let draft = WorkspaceDraft::new(" Cafe\u{301} ", Some(""), "Asia/Bangkok")
            .expect("normalized workspace input is valid");

        assert_eq!(draft.name, "Café");
        assert_eq!(draft.description, None);
    }

    /// Áp giới hạn tên theo số code point sau NFC và trim.
    #[test]
    fn workspace_draft_checks_name_length_after_normalizing() {
        let boundary = format!(" {} ", "e\u{301}".repeat(100));
        let draft = WorkspaceDraft::new(&boundary, None, "Asia/Bangkok")
            .expect("100 normalized code points are allowed");
        assert_eq!(draft.name, "é".repeat(100));

        let over_limit = format!(" {} ", "e\u{301}".repeat(101));
        assert!(WorkspaceDraft::new(&over_limit, None, "Asia/Bangkok").is_none());
    }

    /// Từ chối NUL trong từng field text trước khi tra timezone hoặc ghi workspace.
    #[test]
    fn workspace_draft_rejects_nul_in_description_and_timezone() {
        assert!(WorkspaceDraft::new("Lab", Some("room\0notes"), "Asia/Bangkok").is_none());
        assert!(WorkspaceDraft::new("Lab", None, "Asia/Bangkok\0").is_none());
    }

    /// Từ chối whitespace-only và control character dù các chuỗi nằm trong giới hạn độ dài.
    #[test]
    fn workspace_draft_rejects_blank_and_control_names() {
        assert!(WorkspaceDraft::new(" \t ", None, "Asia/Bangkok").is_none());
        assert!(WorkspaceDraft::new("Lab\nOne", None, "Asia/Bangkok").is_none());
        assert!(WorkspaceDraft::new("\nLab", None, "Asia/Bangkok").is_none());
    }
}

/// Projection picker; không được tái sử dụng như authority cho mutation khác.
#[derive(Debug)]
pub struct WorkspaceSummary {
    pub workspace_id: Uuid,
    pub name: String,
    pub role: WorkspaceRole,
    pub revision: i64,
}

/// Snapshot được adapter đọc dưới parent/membership locks, phải qua domain policy trước khi dùng.
pub struct WorkspaceSnapshot {
    pub workspace_id: Uuid,
    pub user_id: Uuid,
    pub workspace_active: bool,
    pub membership_active: bool,
    pub grant_active: bool,
    pub role: WorkspaceRole,
    pub grant_generation: i64,
    pub workspace_authorization_version: i64,
    pub membership_authorization_version: i64,
}

/// Kết quả admission của một request, không là credential/cache quyền cho request tương lai.
#[derive(Debug)]
pub struct WorkspaceAdmission {
    pub workspace_id: Uuid,
    pub user_id: Uuid,
    pub role: WorkspaceRole,
    pub grant_generation: i64,
    pub workspace_authorization_version: i64,
    pub membership_authorization_version: i64,
}

impl WorkspaceSnapshot {
    /// Áp quyền đọc Command: workspace inactive chỉ cho Admin giữ account, membership và grant hiện hành.
    pub fn authorize_command_history(
        &self,
        principal: &Principal,
    ) -> Result<WorkspaceAdmission, AccessFailure> {
        self.authorize_membership(principal, !self.workspace_active)
    }

    /**
     * Giao quyền chỉ khi scope thuộc đúng principal và mọi trạng thái/grant còn hiệu lực.
     * Input
     * Param: principal — principal được session policy xác thực trong cùng transaction.
     * Param: `require_admin` — bật cho hành động đặc quyền; không nhận role tự khai từ request.
     * Output: admission hoặc forbidden chung, không tiết lộ tenant khác.
     * # Errors
     * Trả lỗi từ chối hoặc lỗi đã mô tả ở trên; không chứa dữ liệu nhạy cảm.
     */
    pub fn authorize(
        &self,
        principal: &Principal,
        require_admin: bool,
    ) -> Result<WorkspaceAdmission, AccessFailure> {
        if !self.workspace_active {
            return Err(AccessFailure::Forbidden);
        }
        self.authorize_membership(principal, require_admin)
    }

    /**
     * Cho current Admin đọc audit kể cả tenant SUSPENDED/ARCHIVED theo FEAT-TN-040; không mở mutation/live data.
     * Input
     * Param: principal — full session/account đã xác thực; membership/grant vẫn phải hiện hành.
     * Output: admission chỉ cho use case audit.
     * # Errors
     * Forbidden khi thiếu quyền hoặc sai principal.
     */
    pub fn authorize_audit(
        &self,
        principal: &Principal,
    ) -> Result<WorkspaceAdmission, AccessFailure> {
        self.authorize_membership(principal, true)
    }

    /**
     * Kiểm identity, membership và grant chung cho live admission hoặc read audit allowlisted.
     * Input
     * Param: principal — identity từ session policy cùng transaction.
     * Param: `require_admin` — đặc quyền do use case domain chọn, không lấy từ client.
     * Output: admission hiện hành; Errors: Forbidden không tiết lộ tenant khác.
     */
    fn authorize_membership(
        &self,
        principal: &Principal,
        require_admin: bool,
    ) -> Result<WorkspaceAdmission, AccessFailure> {
        if self.user_id != principal.user_id()
            || !self.membership_active
            || !self.grant_active
            || (require_admin && self.role != WorkspaceRole::Admin)
        {
            return Err(AccessFailure::Forbidden);
        }
        Ok(WorkspaceAdmission {
            workspace_id: self.workspace_id,
            user_id: self.user_id,
            role: self.role,
            grant_generation: self.grant_generation,
            workspace_authorization_version: self.workspace_authorization_version,
            membership_authorization_version: self.membership_authorization_version,
        })
    }
}
