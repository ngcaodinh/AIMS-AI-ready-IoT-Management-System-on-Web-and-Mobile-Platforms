//! FEAT-TN-037/038: loại Event và mutation có provenance, tách khỏi trạng thái inbox.

use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventSeverity {
    Info,
    Warning,
    Critical,
}

impl EventSeverity {
    /// Trả severity wire v1 đã xác định tại nguồn, độc lập rule priority và push preference.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Info => "INFO",
            Self::Warning => "WARNING",
            Self::Critical => "CRITICAL",
        }
    }
}

/// Phân loại nguồn Rule; các producer khác vẫn dùng severity được xác minh của chính nguồn đó.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventSourcePolicy {
    RuleNotify,
    RuleRateLimited,
}

impl EventSourcePolicy {
    /// Rule NOTIFY chỉ có message nên producer v1 dùng WARNING, độc lập priority và preference.
    #[must_use]
    pub const fn projection(self) -> (&'static str, EventSeverity) {
        match self {
            Self::RuleNotify => ("RULE_NOTIFICATION", EventSeverity::Warning),
            Self::RuleRateLimited => ("RULE_RATE_LIMITED", EventSeverity::Warning),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventMessageError {
    Invalid,
}

/**
 * Render message rule thuần văn bản với đúng hai placeholder đã chốt ở FEAT037.
 * Input: source từ immutable action; rule_name và execution_id từ authority đã pin.
 * Output: text không cắt bớt để sink escape, hoặc lỗi nếu variable/length không hợp lệ.
 */
pub fn render_rule_event_message(
    source: &str,
    rule_name: &str,
    execution_id: Uuid,
) -> Result<String, EventMessageError> {
    if source.trim().is_empty() || source.chars().count() > 500 {
        return Err(EventMessageError::Invalid);
    }
    let mut rendered = String::new();
    let mut remaining = source;
    // Duyệt duy nhất template gốc; rule_name có dấu ngoặc không được render lần thứ hai.
    while let Some((literal, token)) = remaining.split_once("{{") {
        if literal.contains("}}") {
            return Err(EventMessageError::Invalid);
        }
        let (name, tail) = token.split_once("}}").ok_or(EventMessageError::Invalid)?;
        rendered.push_str(literal);
        match name {
            "rule.name" => rendered.push_str(rule_name),
            "execution.id" => rendered.push_str(&execution_id.to_string()),
            _ => return Err(EventMessageError::Invalid),
        }
        remaining = tail;
    }
    if remaining.contains("}}") {
        return Err(EventMessageError::Invalid);
    }
    rendered.push_str(remaining);
    if rendered.trim().is_empty() || rendered.chars().count() > 500 || rendered.contains('\0') {
        return Err(EventMessageError::Invalid);
    }
    Ok(rendered)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventState {
    Open,
    Acknowledged,
    Resolved,
}

impl EventState {
    /// Trả mã trạng thái Event v1 cho storage và wire, độc lập notification.readAt.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Open => "OPEN",
            Self::Acknowledged => "ACKNOWLEDGED",
            Self::Resolved => "RESOLVED",
        }
    }

    /// Giải trạng thái Event đã commit; literal ngoài state graph không được trả ra wire.
    #[must_use]
    pub fn from_storage(code: &str) -> Option<Self> {
        match code {
            "OPEN" => Some(Self::Open),
            "ACKNOWLEDGED" => Some(Self::Acknowledged),
            "RESOLVED" => Some(Self::Resolved),
            _ => None,
        }
    }

    /// Chỉ xét các cạnh tiến của state graph; replay không tạo occurrence hoặc đổi thông tin đầu.
    #[must_use]
    pub const fn next(self, operation: &EventOperation) -> Option<Self> {
        match (self, operation) {
            (Self::Open, EventOperation::Acknowledge) => Some(Self::Acknowledged),
            (Self::Open | Self::Acknowledged, EventOperation::Resolve(_)) => Some(Self::Resolved),
            _ => None,
        }
    }
}

pub enum EventOperation {
    Acknowledge,
    Resolve(ResolutionReason),
}

/// Lý do đã NFC-normalize và trim, được giữ ngoài audit và payload fanout.
pub struct ResolutionReason(String);

impl ResolutionReason {
    /**
     * Chuẩn hóa chuỗi người xử lý nhập và giới hạn đúng code point theo FEAT038.
     * Input: untrusted là lý do thô từ HTTP request.
     * Output: giá trị hợp lệ, hoặc None nếu rỗng hay dài quá 500 code point.
     */
    #[must_use]
    pub fn parse(untrusted: &str) -> Option<Self> {
        let normalized: String = untrusted.nfc().collect();
        let trimmed = normalized.trim();
        (1..=500)
            .contains(&trimmed.chars().count())
            .then(|| Self(trimmed.to_owned()))
    }

    /// Trả giá trị đã kiểm để bind vào storage hoặc chiếu cho người có quyền đọc Event.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
