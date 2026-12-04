use chrono::{DateTime, TimeDelta};
use iot_domain::audit::{AuditQueryTooLarge, AuditReadWindow};

/// Tính mặc định từ đồng hồ cố định hoặc đầu khoảng caller đã cung cấp.
#[test]
fn normalizes_default_and_one_sided_windows() {
    let now = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let from = now - TimeDelta::days(30);
    let expected = AuditReadWindow { from, to: now };
    assert_eq!(AuditReadWindow::resolve(None, None, now), Ok(expected));
    assert_eq!(AuditReadWindow::resolve(None, Some(now), now), Ok(expected));
    assert_eq!(
        AuditReadWindow::resolve(Some(from), None, now + TimeDelta::hours(1)),
        Ok(expected)
    );
}

/// Chấp nhận khoảng cũ để repository áp retention riêng và chặn khoảng rỗng hoặc quá lớn.
#[test]
fn validates_window_width_independently_of_retention() {
    let now = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let to = now - TimeDelta::days(40);
    let from = to - TimeDelta::days(30);
    assert_eq!(
        AuditReadWindow::resolve(Some(from), Some(to), now),
        Ok(AuditReadWindow { from, to })
    );
    assert_eq!(
        AuditReadWindow::resolve(Some(to), Some(to), now),
        Err(AuditQueryTooLarge)
    );
    assert_eq!(
        AuditReadWindow::resolve(Some(to), Some(from), now),
        Err(AuditQueryTooLarge)
    );
    assert_eq!(
        AuditReadWindow::resolve(Some(from), Some(to + TimeDelta::milliseconds(1)), now),
        Err(AuditQueryTooLarge)
    );
}
