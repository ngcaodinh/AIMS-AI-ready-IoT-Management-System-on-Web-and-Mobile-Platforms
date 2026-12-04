//! FEAT-TN-014/015: cửa sổ half-open và bucket UTC, không dùng múi giờ hiển thị.

use chrono::{DateTime, TimeDelta, Utc};

pub const HISTORY_CAP: usize = 1_000;
pub const EXPORT_CAP: usize = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HistoryRange {
    from: DateTime<Utc>,
    to: DateTime<Utc>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HistoryError {
    InvalidRange,
    TooLarge,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Resolution {
    Raw,
    Minute,
    Hour,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Aggregate {
    Min,
    Max,
    Avg,
    Count,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BucketWindow {
    pub starts_at: DateTime<Utc>,
    pub ends_at: DateTime<Utc>,
    pub partial: bool,
}

impl HistoryRange {
    /** Kiểm khoảng [from,to) tối đa bảy ngày; đầu vào là UTC của query đã parse. */
    pub fn new(from: DateTime<Utc>, to: DateTime<Utc>) -> Result<Self, HistoryError> {
        if from >= to {
            return Err(HistoryError::InvalidRange);
        }
        if to.signed_duration_since(from) > TimeDelta::days(7) {
            return Err(HistoryError::TooLarge);
        }
        Ok(Self { from, to })
    }

    /// Cận dưới của range, có hiệu lực tại chính thời điểm from.
    #[must_use]
    pub fn from(self) -> DateTime<Utc> {
        self.from
    }

    /// Cận trên của range, không lấy điểm có effectiveAt bằng to.
    #[must_use]
    pub fn to(self) -> DateTime<Utc> {
        self.to
    }

    /** Giao range và chính sách retention tại snapshot DB; None nghĩa là không có overlap được phép đọc. */
    #[must_use]
    pub fn readable(self, snapshot_at: DateTime<Utc>) -> Option<Self> {
        let cutoff = snapshot_at.checked_sub_signed(TimeDelta::days(7))?;
        let from = self.from.max(cutoff);
        (from < self.to).then_some(Self { from, to: self.to })
    }

    /** Lập danh sách bucket UTC gồm bucket gap; phát hiện vượt cap trước khi cấp phát vượt giới hạn. */
    pub fn buckets(
        self,
        resolution: Resolution,
        cap: usize,
    ) -> Result<Vec<BucketWindow>, HistoryError> {
        let width = match resolution {
            Resolution::Raw => return Err(HistoryError::InvalidRange),
            Resolution::Minute => 60,
            Resolution::Hour => 3_600,
        };
        let first = self.from.timestamp().div_euclid(width) * width;
        let mut start = DateTime::from_timestamp(first, 0).ok_or(HistoryError::InvalidRange)?;
        let mut windows = Vec::new();
        while start < self.to {
            if windows.len() == cap {
                return Err(HistoryError::TooLarge);
            }
            let end = start
                .checked_add_signed(TimeDelta::seconds(width))
                .ok_or(HistoryError::InvalidRange)?;
            windows.push(BucketWindow {
                starts_at: start,
                ends_at: end,
                partial: start < self.from || end > self.to,
            });
            start = end;
        }
        Ok(windows)
    }
}

/// Bucket chỉ null không là gap; số 0 tham gia thống kê như các numeric sample khác.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct NumericBucket {
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub avg: Option<f64>,
    pub good_count: u64,
    pub null_count: u64,
    pub server_time_count: u64,
}

impl NumericBucket {
    /// Bucket count bao gồm số thực đã lưu cả GOOD và SERVER_TIME; null không vào phép đếm.
    #[must_use]
    pub fn count(self) -> u64 {
        self.good_count.saturating_add(self.server_time_count)
    }

    /// Chỉ không có sample nào mới gọi gap; bucket có null vẫn là một quan sát thiếu.
    #[must_use]
    pub fn is_gap(self) -> bool {
        self.count() == 0 && self.null_count == 0
    }

    /// Giá trị theo phép chọn, count rỗng là số 0 nhưng gap vẫn giữ riêng.
    #[must_use]
    pub fn value(self, aggregate: Aggregate) -> Option<f64> {
        match aggregate {
            Aggregate::Min => self.min,
            Aggregate::Max => self.max,
            Aggregate::Avg => self.avg,
            Aggregate::Count => Some(self.count() as f64),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Retention bỏ phần trước cutoff, bucket UTC chạm cận to không được tạo thêm.
    #[test]
    fn utc_buckets_preserve_partial_coverage_and_enforce_total_cap() {
        let now = DateTime::<Utc>::from_timestamp(1_800_000_087, 0).unwrap();
        let cutoff = now - TimeDelta::days(7);
        let range = HistoryRange::new(
            cutoff - TimeDelta::seconds(15),
            cutoff + TimeDelta::seconds(75),
        )
        .unwrap();
        let coverage = range.readable(now).unwrap();
        assert_eq!(coverage.from(), cutoff);
        let windows = coverage.buckets(Resolution::Minute, 2).unwrap();
        assert_eq!(windows.len(), 2);
        assert!(windows[0].partial);
        assert!(windows[1].partial);
        assert_eq!(windows[0].starts_at.timestamp().rem_euclid(60), 0);
        assert_eq!(
            coverage.buckets(Resolution::Minute, 1),
            Err(HistoryError::TooLarge)
        );
        assert_eq!(
            HistoryRange::new(cutoff - TimeDelta::seconds(60), cutoff)
                .unwrap()
                .readable(now),
            None
        );
    }

    /// Count zero, null và gap vẫn riêng ngay khi chọn phép đếm làm value.
    #[test]
    fn numeric_bucket_does_not_fill_a_null_or_gap_with_zero() {
        let mut bucket = NumericBucket {
            min: None,
            max: None,
            avg: None,
            good_count: 0,
            null_count: 0,
            server_time_count: 0,
        };
        assert!(bucket.is_gap());
        assert_eq!(bucket.value(Aggregate::Count), Some(0.0));
        assert_eq!(bucket.value(Aggregate::Avg), None);
        bucket.null_count = 1;
        assert!(!bucket.is_gap());
        assert_eq!(bucket.value(Aggregate::Avg), None);
        bucket.good_count = 1;
        bucket.min = Some(0.0);
        assert_eq!(bucket.value(Aggregate::Min), Some(0.0));
    }
}
