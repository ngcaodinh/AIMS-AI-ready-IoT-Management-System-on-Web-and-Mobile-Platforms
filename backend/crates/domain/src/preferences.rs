//! Preference hiển thị thuộc chính chủ account, độc lập timestamp/schedule hoặc quyền workspace.

use chrono::{DateTime, Utc};
use uuid::Uuid;

/// Shape timezone exact name; catalog IANA phải được application xác minh qua port trước ghi.
pub struct DisplayTimezone(String);

// Danh sách tên IANA zone1970.tab phiên bản 2025b và UTC theo ADR-002; v1 không mở alias.
const DISPLAY_TIMEZONES: &str = include_str!("display-timezones-2025b.txt");

impl DisplayTimezone {
    /**
     * Loại bỏ input rỗng/NUL trước I/O, không trim hoặc tự chấp nhận timezone bằng parser lỏng.
     * Input
     * Param: value — tên timezone từ request, cần tra catalog chính xác tại adapter.
     * Output: shape hợp lệ hoặc None; không tự đặt maxLength chưa có contract.
     */
    #[must_use]
    pub fn new(value: &str) -> Option<Self> {
        // Chỉ chuẩn hóa alias đã chốt có cùng timezone; Etc/GMT+7 không phải UTC.
        let canonical = match value {
            "Asia/Saigon" => "Asia/Ho_Chi_Minh",
            "Etc/UTC" | "Etc/GMT" | "Etc/GMT0" | "Etc/GMT+0" | "Etc/GMT-0" | "GMT" | "GMT0"
            | "GMT+0" | "GMT-0" => "UTC",
            other => other,
        };
        (!canonical.trim().is_empty() && !canonical.contains('\0'))
            .then(|| Self(canonical.to_owned()))
    }

    /// Trả exact timezone name để bind lookup catalog, không phải SQL expression.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Kiểm tên canonical trong bản tzdata đã pin để alias riêng của host không lọt vào wire.
    #[must_use]
    pub fn is_supported(&self) -> bool {
        DISPLAY_TIMEZONES.lines().any(|zone| zone == self.0)
    }
}

/// Snapshot không chứa credential; adapter trả default khi legacy chưa có preference row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreferenceSnapshot {
    pub user_id: Uuid,
    pub display_timezone: String,
    pub revision: i64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum PreferenceFailure {
    StaleRevision,
    RevisionExhausted,
}

impl PreferenceSnapshot {
    /**
     * Dựng default nguồn UTC/revision1 cho account chưa có row mà không cần ghi khi GET.
     * Input
     * Param: `user_id` — account đã xác thực, không target selector từ client.
     * Output: default hiển thị thuần; không thay schedule hoặc timestamps.
     */
    #[must_use]
    pub fn legacy(user_id: Uuid) -> Self {
        Self {
            user_id,
            display_timezone: "UTC".to_owned(),
            revision: 1,
        }
    }

    /**
     * Tính preference tiếp theo bằng CAS, giữ identity và từ chối counter overflow.
     * Input
     * Param: timezone — shape hợp lệ, application phải xác minh catalog trước persist.
     * Param: `expected_revision` — If-Match hiện hành dương của preference chính chủ.
     * Output: snapshot mới tăng revision kể cả cùng giá trị; không tự persist hoặc đổi timestamp nghiệp vụ.
     * # Errors
     * Stale revision hoặc hết miền bigint; không wrap về revision cũ.
     */
    pub fn change(
        &self,
        timezone: &DisplayTimezone,
        expected_revision: i64,
    ) -> Result<Self, PreferenceFailure> {
        if expected_revision <= 0 || expected_revision != self.revision {
            return Err(PreferenceFailure::StaleRevision);
        }
        Ok(Self {
            user_id: self.user_id,
            display_timezone: timezone.as_str().to_owned(),
            revision: self
                .revision
                .checked_add(1)
                .ok_or(PreferenceFailure::RevisionExhausted)?,
        })
    }
}

/// Severity cho bộ lọc push; enum này không biểu diễn quyền thông báo của Android.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PushSeverity {
    Info,
    Warning,
    Critical,
}

impl PushSeverity {
    /// Chấp nhận literal wire/storage của Event severity, phân biệt hoa thường.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "INFO" => Some(Self::Info),
            "WARNING" => Some(Self::Warning),
            "CRITICAL" => Some(Self::Critical),
            _ => None,
        }
    }

    /// Trả literal severity dùng chung trong projection và SQL bind.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Info => "INFO",
            Self::Warning => "WARNING",
            Self::Critical => "CRITICAL",
        }
    }
}

/// Snapshot riêng của thành viên workspace, gồm cả trạng thái ảo khi chưa có hàng.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorkspacePushPreference {
    pub push_enabled: bool,
    pub min_severity: PushSeverity,
    pub revision: i64,
    pub effective_at: Option<DateTime<Utc>>,
}

impl Default for WorkspacePushPreference {
    /// Biểu diễn chưa opt-in bằng revision 0, không hàm ý đã ghi hoặc đã cấp quyền OS.
    fn default() -> Self {
        Self {
            push_enabled: false,
            min_severity: PushSeverity::Info,
            revision: 0,
            effective_at: None,
        }
    }
}

/// Các field có thể chỉnh; adapter chỉ bỏ qua field vắng và từ chối null hoặc object rỗng.
pub struct WorkspacePushPreferencePatch {
    pub push_enabled: Option<bool>,
    pub min_severity: Option<PushSeverity>,
}
