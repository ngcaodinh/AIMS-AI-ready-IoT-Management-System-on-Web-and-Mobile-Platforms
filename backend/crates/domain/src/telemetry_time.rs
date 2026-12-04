//! FEAT-TN-012: chất lượng và thời điểm của mẫu mới sau khi đã định danh và kiểm kiểu.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TelemetryQuality {
    Good,
    Null,
    ServerTime,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TelemetryTimeBasis {
    Device,
    Server,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TelemetrySampleTime {
    pub effective_at_ms: i64,
    pub quality: TelemetryQuality,
    pub time_basis: TelemetryTimeBasis,
    pub initially_rule_eligible: bool,
}

/// Cửa sổ nhận mẫu mới: quan sát không quá 60 giây trong tương lai hoặc 300 giây trong quá khứ.
const MIN_AGE_MS: i64 = -60_000;
const MAX_AGE_MS: i64 = 300_000;
/// Rule chỉ nhận mẫu GOOD từ hiện tại lùi tối đa 15 giây ở lần nhận đầu.
const MAX_RULE_AGE_MS: i64 = 15_000;

/**
 * Phân loại thời gian của mẫu mới sau khi tra receipt đã commit để retry cũ không đổi kết quả.
 *
 * # Input
 * Param: observed_at_ms — thời điểm UTC của thiết bị, nếu envelope có khai báo hợp lệ.
 * Param: received_at_ms — thời điểm UTC do máy chủ ghi ở ingress.
 * Param: clock_synced — trạng thái đồng hồ của phiên boot đã được xác thực bên ngoài hàm.
 * Param: is_null — giá trị null có chủ đích của một stream hợp lệ.
 *
 * # Output
 * Trả chất lượng, nguồn thời gian và điều kiện rule ban đầu hoặc None nếu ngoài cửa sổ nhận mẫu.
 */
#[must_use]
pub fn classify_new_sample_time(
    observed_at_ms: Option<i64>,
    received_at_ms: i64,
    clock_synced: bool,
    is_null: bool,
) -> Option<TelemetrySampleTime> {
    let age_ms = match observed_at_ms {
        Some(observed) => {
            let age = received_at_ms.checked_sub(observed)?;
            if !(MIN_AGE_MS..=MAX_AGE_MS).contains(&age) {
                return None;
            }
            Some(age)
        }
        None => None,
    };

    let (effective_at_ms, time_basis) = match observed_at_ms {
        Some(observed) if clock_synced => (observed, TelemetryTimeBasis::Device),
        _ => (received_at_ms, TelemetryTimeBasis::Server),
    };
    let quality = match (is_null, time_basis) {
        (true, _) => TelemetryQuality::Null,
        (false, TelemetryTimeBasis::Device) => TelemetryQuality::Good,
        (false, TelemetryTimeBasis::Server) => TelemetryQuality::ServerTime,
    };
    let initially_rule_eligible = quality == TelemetryQuality::Good
        && age_ms.is_some_and(|age| (0..=MAX_RULE_AGE_MS).contains(&age));

    Some(TelemetrySampleTime {
        effective_at_ms,
        quality,
        time_basis,
        initially_rule_eligible,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Giữ biên tương lai, backfill và freshness theo thời điểm nhận đầu.
    #[test]
    fn window_and_initial_rule_boundaries() {
        let received = 1_000_000;
        for (age, expected) in [
            (-60_001, None),
            (-60_000, Some(false)),
            (-1, Some(false)),
            (0, Some(true)),
            (15_000, Some(true)),
            (15_001, Some(false)),
            (300_000, Some(false)),
            (300_001, None),
        ] {
            assert_eq!(
                classify_new_sample_time(Some(received - age), received, true, false)
                    .map(|sample| sample.initially_rule_eligible),
                expected
            );
        }
    }

    /// Kiểm null, đồng hồ không tin cậy và timestamp vượt biên vẫn bị từ chối.
    #[test]
    fn null_precedes_quality_and_keeps_time_provenance() {
        for (observed, synced, is_null, expected_at, basis, quality) in [
            (
                Some(990),
                true,
                true,
                990,
                TelemetryTimeBasis::Device,
                TelemetryQuality::Null,
            ),
            (
                Some(990),
                false,
                true,
                1000,
                TelemetryTimeBasis::Server,
                TelemetryQuality::Null,
            ),
            (
                Some(990),
                false,
                false,
                1000,
                TelemetryTimeBasis::Server,
                TelemetryQuality::ServerTime,
            ),
            (
                None,
                true,
                false,
                1000,
                TelemetryTimeBasis::Server,
                TelemetryQuality::ServerTime,
            ),
        ] {
            assert_eq!(
                classify_new_sample_time(observed, 1000, synced, is_null),
                Some(TelemetrySampleTime {
                    effective_at_ms: expected_at,
                    quality,
                    time_basis: basis,
                    initially_rule_eligible: false,
                })
            );
        }
        assert_eq!(
            classify_new_sample_time(Some(400_000), 0, false, true),
            None
        );
        assert_eq!(
            classify_new_sample_time(Some(i64::MIN), i64::MAX, true, false),
            None
        );
    }
}
