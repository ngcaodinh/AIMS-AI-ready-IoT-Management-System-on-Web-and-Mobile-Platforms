//! Chính sách dispatch 046 thuần; repository cấp fence và lưu intent trước mọi I/O.

use chrono::{DateTime, TimeDelta, Utc};

/// Phân loại từ structured provider response; nội dung thô không ra khỏi adapter.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PushObservation {
    Accepted,
    TokenUnregistered,
    InvalidPayload,
    ProviderConfiguration,
    ProviderProtocol,
    Transient,
    Quota,
    Unknown,
    ExpiredBeforeSend,
}

/// Bước tiếp theo của ledger, dùng cho cùng delivery và không thay trạng thái Notification/Event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PushSettlement {
    Accepted,
    Failed(&'static str),
    RetryAt(DateTime<Utc>),
    Expired,
}

/// Giới hạn bốn intent của FEAT-TN-046; attempt đã commit nhưng chưa rõ kết quả vẫn tiêu một slot.
pub const PUSH_ATTEMPT_LIMIT: u8 = 4;

/// Thời gian sống bắt đầu từ Notification.createdAt, không cấp lại sau retry hoặc restart.
pub const PUSH_TTL: TimeDelta = TimeDelta::hours(1);

/**
 * Đổi provider observation đã lọc thành quyết định bền vững cho parent còn nonterminal.
 * Input: observation có kiểu; attempt là số intent đã commit; first_attempt neo các mốc nominal;
 * finished_at là clock server; expires_at là deadline bất biến; retry_after là mốc chuẩn hóa;
 * jitter_ms do worker chọn đúng một lần trong cận policy và ghi cùng quyết định.
 * Output: terminal hoặc mốc thử sớm nhất, có thể sau expiry khi provider bắt chờ.
 */
#[must_use]
pub fn settle_push_attempt(
    observation: PushObservation,
    attempt: u8,
    first_attempt: DateTime<Utc>,
    finished_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    retry_after: Option<DateTime<Utc>>,
    jitter_ms: u16,
) -> PushSettlement {
    match observation {
        PushObservation::ExpiredBeforeSend => return PushSettlement::Expired,
        PushObservation::Accepted => return PushSettlement::Accepted,
        PushObservation::TokenUnregistered => return PushSettlement::Failed("TOKEN_INVALID"),
        PushObservation::InvalidPayload => return PushSettlement::Failed("PAYLOAD_INVALID"),
        PushObservation::ProviderConfiguration => {
            return PushSettlement::Failed("PROVIDER_CONFIGURATION");
        }
        PushObservation::ProviderProtocol => {
            return PushSettlement::Failed("PROVIDER_PROTOCOL_ERROR");
        }
        PushObservation::Transient | PushObservation::Quota | PushObservation::Unknown => {}
    }
    if finished_at >= expires_at {
        return PushSettlement::Expired;
    }
    let (nominal_seconds, factor) = match attempt {
        1 => (30, 1),
        2 => (120, 2),
        3 => (600, 4),
        _ => return PushSettlement::Failed("ATTEMPTS_EXHAUSTED"),
    };
    // Quota bắt đầu backoff 60 giây. Retry-After chỉ có thể dời lịch muộn, không rút ngắn.
    let backoff_seconds = factor
        * if observation == PushObservation::Quota {
            60
        } else {
            30
        };
    let backoff = finished_at + TimeDelta::seconds(backoff_seconds);
    let nominal = first_attempt + TimeDelta::seconds(nominal_seconds);
    let jitter = i64::from(jitter_ms).min(backoff_seconds * 100);
    let next = backoff.max(nominal).max(retry_after.unwrap_or(backoff));
    // Nếu jitter vượt miền timestamp thì giữ mốc muộn nhất, không panic hoặc thử sớm hơn Retry-After.
    PushSettlement::RetryAt(
        next.checked_add_signed(TimeDelta::milliseconds(jitter))
            .unwrap_or(DateTime::<Utc>::MAX_UTC),
    )
}

/**
 * Tính TTL nguyên còn lại cho một lần gửi; không dùng default provider hoặc gửi vượt expiry.
 * Input: now lấy tại final guard và deadline từ notification gốc.
 * Output: số giây hợp lệ hoặc None nếu không còn đủ một giây.
 */
#[must_use]
pub fn remaining_push_ttl(now: DateTime<Utc>, expires_at: DateTime<Utc>) -> Option<u32> {
    let seconds = expires_at.signed_duration_since(now).num_seconds();
    (1..=PUSH_TTL.num_seconds())
        .contains(&seconds)
        .then(|| seconds as u32)
}
