//! Projection audit cho Admin tenant; không chứa credential, raw payload hoặc diff tùy ý.

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

/// Cursor nội bộ keyset; transport phải ký/bind cursor trước khi nhận lại từ client.
pub struct AuditCursor {
    pub created_at: DateTime<Utc>,
    pub audit_event_id: Uuid,
}

/// Giới hạn [from,to) đã chuẩn hóa để bind query và ký cursor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AuditReadWindow {
    pub from: DateTime<Utc>,
    pub to: DateTime<Utc>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AuditQueryTooLarge;

impl AuditReadWindow {
    /**
     * Chuẩn hóa khoảng thời gian v1 một lần ở trang đầu để trang sau giữ cùng bộ lọc.
     * Input
     * Param: from — đầu khoảng inclusive đã parse UTC, nếu caller có cung cấp.
     * Param: to — cuối khoảng exclusive đã parse UTC, nếu caller có cung cấp.
     * Param: now — giờ DB sau kiểm quyền hiện hành, dùng làm mặc định.
     * Output: khoảng dương tối đa 30 ngày, áp dụng riêng với cutoff retention của truy vấn.
     * # Errors
     * khoảng rỗng, đảo chiều, vượt giới hạn hoặc tràn miền timestamp.
     */
    pub fn resolve(
        from: Option<DateTime<Utc>>,
        to: Option<DateTime<Utc>>,
        now: DateTime<Utc>,
    ) -> Result<Self, AuditQueryTooLarge> {
        let max_range = TimeDelta::days(30);
        let to = match (from, to) {
            (_, Some(to)) => to,
            (Some(from), None) => from
                .checked_add_signed(max_range)
                .ok_or(AuditQueryTooLarge)?,
            (None, None) => now,
        };
        let from = match from {
            Some(from) => from,
            None => to.checked_sub_signed(max_range).ok_or(AuditQueryTooLarge)?,
        };
        if from >= to || to - from > max_range {
            return Err(AuditQueryTooLarge);
        }
        Ok(Self { from, to })
    }
}

/// Projection allowlist; `workspace_id` bắt buộc vì đây không phải endpoint global authentication audit.
pub struct AuditEntry {
    pub audit_event_id: Uuid,
    pub workspace_id: Uuid,
    pub actor_user_id: Option<Uuid>,
    pub event_type: String,
    pub outcome: String,
    pub occurred_at: DateTime<Utc>,
    pub created_at: DateTime<Utc>,
    pub resource_type: Option<String>,
    pub resource_id: Option<String>,
}
