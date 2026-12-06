//! FEAT-TN-020-B: tên và metadata dashboard do owner quản lý.

use chrono::{DateTime, Utc};
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

/// Revision lớn nhất biểu diễn chính xác trong mọi client.
pub const MAX_DASHBOARD_REVISION: i64 = 9_007_199_254_740_991;

/// Document cấu hình canonical của dashboard v1.
#[derive(Debug)]
pub struct DashboardDetail {
    pub summary: DashboardSummary,
    pub widgets: Vec<DashboardWidget>,
}

/// Cấu hình widget sau khi adapter đã xác nhận kiểu và cấu trúc wire.
#[derive(Clone, Debug, PartialEq)]
pub struct DashboardWidget {
    pub id: String,
    pub device_id: Uuid,
    pub stream: Option<String>,
    pub layout: crate::dashboard_candidate::WidgetLayout,
    pub mobile_order: u32,
    pub kind: DashboardWidgetKind,
}

#[derive(Clone, Debug, PartialEq)]
pub enum DashboardWidgetKind {
    Value,
    Gauge(Option<(f64, f64)>),
    StatusStream,
    StatusPresence,
    Switch,
    Button(crate::template::StreamValue),
    Chart {
        window_seconds: Option<u32>,
        resolution: Option<String>,
        aggregate: Option<String>,
    },
}

impl DashboardWidgetKind {
    /// Chuyển cấu hình persisted thành loại candidate để dùng chung bài kiểm tra capability.
    pub fn candidate(&self) -> crate::dashboard_candidate::WidgetKind<'_> {
        use crate::dashboard_candidate::WidgetKind;
        match self {
            Self::Value => WidgetKind::Value,
            Self::Gauge(bounds) => WidgetKind::Gauge(*bounds),
            Self::StatusStream => WidgetKind::Status,
            Self::StatusPresence => WidgetKind::Presence,
            Self::Switch => WidgetKind::Switch,
            Self::Button(value) => WidgetKind::Button(value),
            Self::Chart { .. } => WidgetKind::Chart,
        }
    }
}

/// Tên canonical được ghi vào cột title hiện có.
pub struct DashboardName(String);

impl DashboardName {
    /** Chuẩn hóa NFC và trim tên; trả None nếu tên rỗng hoặc vượt 100 Unicode scalar. */
    #[must_use]
    pub fn new(input: &str) -> Option<Self> {
        let name = input.trim().nfc().collect::<String>();
        (!name.contains('\0') && (1..=100).contains(&name.chars().count())).then_some(Self(name))
    }

    /** Trả tên đã chuẩn hóa để adapter bind làm giá trị tham số SQL. */
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Projection gốc bao gồm metadata của list và detail; không hydrate Device metadata.
#[derive(Debug)]
pub struct DashboardSummary {
    pub id: Uuid,
    pub workspace_id: Uuid,
    pub owner_id: Uuid,
    pub name: String,
    pub schema_version: i32,
    pub revision: i64,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Tuple cuối trang từ một cursor đã xác minh dưới authority hiện hành.
#[derive(Clone, Copy, Debug)]
pub struct DashboardKey {
    pub created_at: DateTime<Utc>,
    pub id: Uuid,
}

#[cfg(test)]
mod tests {
    use super::DashboardName;

    /// Cận tên tính sau trim và NFC, bằng Unicode scalar chứ không phải byte.
    #[test]
    fn normalizes_name_before_counting() {
        assert_eq!(
            DashboardName::new("  Cafe\u{301} ").unwrap().as_str(),
            "Café"
        );
        assert!(DashboardName::new(&"e\u{301}".repeat(100)).is_some());
        assert!(DashboardName::new(&"é".repeat(101)).is_none());
        assert!(DashboardName::new(" \t ").is_none());
        assert!(DashboardName::new("bad\0title").is_none());
    }
}
