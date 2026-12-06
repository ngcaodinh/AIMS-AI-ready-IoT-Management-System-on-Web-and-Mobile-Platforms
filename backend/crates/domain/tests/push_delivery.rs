//! Regression 046 cho backoff/TTL và giới hạn intent sau lỗi chưa rõ.

use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::push_delivery::{
    PushObservation, PushSettlement, remaining_push_ttl, settle_push_attempt,
};

/// Kiểm schedule theo t0, không giảm Retry-After và không cấp thêm ngân sách khi timeout.
#[test]
fn respects_attempt_budget_retry_after_and_original_ttl() {
    let start = DateTime::<Utc>::from_timestamp(1_790_000_000, 0).unwrap();
    let expires = start + TimeDelta::hours(1);
    let after_expiry = expires + TimeDelta::seconds(120);
    assert_eq!(remaining_push_ttl(start, expires), Some(3600));
    assert_eq!(
        settle_push_attempt(
            PushObservation::Quota,
            1,
            start,
            start,
            expires,
            Some(DateTime::<Utc>::MAX_UTC),
            1,
        ),
        PushSettlement::RetryAt(DateTime::<Utc>::MAX_UTC)
    );
    assert_eq!(
        remaining_push_ttl(expires - TimeDelta::milliseconds(999), expires),
        None
    );
    assert_eq!(
        settle_push_attempt(
            PushObservation::ExpiredBeforeSend,
            2,
            start,
            expires - TimeDelta::milliseconds(999),
            expires,
            None,
            0,
        ),
        PushSettlement::Expired
    );
    assert_eq!(
        settle_push_attempt(
            PushObservation::Quota,
            1,
            start,
            start,
            expires,
            Some(after_expiry),
            0
        ),
        PushSettlement::RetryAt(after_expiry)
    );
    assert_eq!(
        settle_push_attempt(PushObservation::Unknown, 2, start, start, expires, None, 0),
        PushSettlement::RetryAt(start + TimeDelta::seconds(120))
    );
    assert_eq!(
        settle_push_attempt(PushObservation::Unknown, 4, start, start, expires, None, 0),
        PushSettlement::Failed("ATTEMPTS_EXHAUSTED")
    );
    assert_eq!(
        settle_push_attempt(
            PushObservation::Transient,
            4,
            start,
            expires,
            expires,
            None,
            0
        ),
        PushSettlement::Expired
    );
}
