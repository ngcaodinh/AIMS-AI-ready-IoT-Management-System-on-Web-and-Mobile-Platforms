//! Quyết định lịch FEAT-TN-026 trên dữ liệu múi giờ đã pin.

use std::num::NonZeroU16;

use chrono::{DateTime, Datelike, MappedLocalTime, NaiveDate, TimeDelta, Utc, Weekday};

/// Định danh bất biến của bộ luật lịch và byte artifact đã dùng khi publish.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CalendarProfile {
    pub policy_version: i32,
    pub tzdb_version: &'static str,
    pub artifact_sha256: &'static str,
}

impl CalendarProfile {
    /// Trả ba trường theo thứ tự canonical của FEAT030 để tính content digest.
    pub fn digest_fields(self) -> (i32, &'static str, &'static str) {
        (self.policy_version, self.tzdb_version, self.artifact_sha256)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScheduleMode {
    Once(NaiveDate),
    Daily,
    Weekly(Vec<Weekday>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CalendarDecision {
    NotScheduled,
    DueAt(DateTime<Utc>),
    DstGap,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScheduleError {
    InvalidWeekdays,
    InvalidOnce,
}

/**
 * Chọn đúng một UTC instant cho ngày lịch theo resolver dùng tzdata đã pin.
 * Input
 * Param: mode — chế độ ONCE, DAILY hoặc WEEKLY đã parse từ v1.
 * Param: date — ngày local của occurrence đang xét.
 * Param: mapping — kết quả ánh xạ local date/time sang UTC từ cùng profile lịch.
 * Param: `published_at` — đồng hồ server dùng kiểm ONCE phải ở tương lai lúc publish.
 * Output: `dueAt` duy nhất, ngày không chạy hoặc DST gap của lịch lặp.
 * # Errors
 * weekdays trống/trùng hoặc ONCE không ánh xạ được tới thời điểm tương lai.
 */
pub fn resolve_occurrence(
    mode: &ScheduleMode,
    date: NaiveDate,
    mapping: MappedLocalTime<DateTime<Utc>>,
    published_at: DateTime<Utc>,
) -> Result<CalendarDecision, ScheduleError> {
    let once = match mode {
        ScheduleMode::Once(expected) if date != *expected => {
            return Ok(CalendarDecision::NotScheduled);
        }
        ScheduleMode::Once(_) => true,
        ScheduleMode::Daily => false,
        ScheduleMode::Weekly(weekdays) => {
            let mut mask = 0u8;
            for day in weekdays {
                let bit = 1 << day.num_days_from_sunday();
                if mask & bit != 0 {
                    return Err(ScheduleError::InvalidWeekdays);
                }
                mask |= bit;
            }
            if mask == 0 {
                return Err(ScheduleError::InvalidWeekdays);
            }
            if !weekdays.contains(&date.weekday()) {
                return Ok(CalendarDecision::NotScheduled);
            }
            false
        }
    };
    // Một local time lặp chỉ tạo occurrence tại instant UTC đầu tiên.
    let due_at = match mapping {
        MappedLocalTime::None if once => return Err(ScheduleError::InvalidOnce),
        MappedLocalTime::None => return Ok(CalendarDecision::DstGap),
        MappedLocalTime::Single(instant) => instant,
        MappedLocalTime::Ambiguous(first, second) => first.min(second),
    };
    if once && due_at <= published_at {
        return Err(ScheduleError::InvalidOnce);
    }
    Ok(CalendarDecision::DueAt(due_at))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DueDecision {
    NotDue,
    WithinGrace,
    SkippedMisfire,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UpcomingOccurrence {
    pub local_date: NaiveDate,
    pub due_at: DateTime<Utc>,
}

/**
 * Tìm occurrence tương lai của version đã pin, trong đoạn ngày do caller giới hạn.
 * Input
 * Param: mode — lịch đã validate của version, dùng lại luật weekday/ONCE.
 * Param: first_local_date — ngày tại `as_of` trong timezone đã pin; không dùng timezone profile.
 * Param: day_limit — số ngày tối đa caller được phép tìm, không dùng polling/retry time.
 * Param: published_at — clock immutable để kiểm ONCE đã hợp lệ lúc publish.
 * Param: as_of — chỉ trả UTC instant sau thời điểm này.
 * Param: map_date — resolver cùng timezone, local time và tzdata policy của version.
 * Output: ngày local và dueAt gốc, hoặc không có trong đoạn. DST gap ở đây không ghi ledger.
 * # Errors
 * Cấu hình lịch không hợp lệ hoặc lỗi calendar policy của ONCE.
 */
pub fn next_occurrence(
    mode: &ScheduleMode,
    first_local_date: NaiveDate,
    day_limit: NonZeroU16,
    published_at: DateTime<Utc>,
    as_of: DateTime<Utc>,
    mut map_date: impl FnMut(NaiveDate) -> MappedLocalTime<DateTime<Utc>>,
) -> Result<Option<UpcomingOccurrence>, ScheduleError> {
    let mut date = first_local_date;
    for _ in 0..day_limit.get() {
        if let CalendarDecision::DueAt(at) =
            resolve_occurrence(mode, date, map_date(date), published_at)?
            && at > as_of
        {
            return Ok(Some(UpcomingOccurrence {
                local_date: date,
                due_at: at,
            }));
        }
        let Some(next) = date.succ_opt() else { break };
        date = next;
    }
    Ok(None)
}

/**
 * Kiểm deadline intake mỗi lần claim hoặc recover, giữ nguyên `dueAt` gốc.
 * Input
 * Param: `due_at` — instant UTC đã ghi trong occurrence.
 * Param: `checked_at` — đồng hồ server sau khi giữ fence.
 * Output: chưa đến, còn trong grace bao gồm đúng 5 giây, hoặc skip.
 */
#[must_use]
pub fn check_schedule_due(due_at: DateTime<Utc>, checked_at: DateTime<Utc>) -> DueDecision {
    if checked_at < due_at {
        DueDecision::NotDue
    } else if checked_at - due_at <= TimeDelta::seconds(5) {
        // Baseline lịch dùng grace 5 giây; giá trị này không làm chứng cứ SLA.
        DueDecision::WithinGrace
    } else {
        DueDecision::SkippedMisfire
    }
}
