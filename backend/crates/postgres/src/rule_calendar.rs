//! Resolver FEAT026 từ bảng offset tạo bởi zic, không phụ thuộc tzdata của máy hoặc PostgreSQL.

use std::{
    collections::{BTreeMap, BTreeSet},
    sync::LazyLock,
};

use chrono::{DateTime, MappedLocalTime, NaiveDateTime, TimeDelta, Utc};
use iot_domain::rule_schedule::CalendarProfile;
use sha2::{Digest, Sha256};

const RAW: &[u8] = include_bytes!("../data/rule-calendar-2025b.bin");
const PROFILE: CalendarProfile = CalendarProfile {
    policy_version: 1,
    tzdb_version: "2025b",
    artifact_sha256: "115a3d98ec49864352531fc5fea6786c0015c407f5e6b922d4d2d49649f0d0a7",
};
// Giữ cùng biên và chu kỳ Gregorian đã được zic kiểm chứng trong generator.
const LOWER: i64 = -62_167_392_000;
const UPPER: i64 = 253_402_473_600;
const CYCLE_START: i64 = 4_102_444_800;
const CYCLE_SECONDS: i64 = 146_097 * 86_400;
const CYCLE_END: i64 = CYCLE_START + CYCLE_SECONDS;

static CALENDAR_2025B: LazyLock<Option<Calendar>> = LazyLock::new(|| Calendar::decode(RAW));

pub struct Calendar {
    zones: BTreeMap<&'static str, CalendarZone>,
}

pub struct CalendarZone {
    initial: i32,
    transitions: Vec<(i64, i32)>,
    offsets: BTreeSet<i32>,
}

/// Trả profile tạo mới nếu digest artifact nhúng đúng pin; pin cũ tra bằng `pinned`.
pub fn current() -> Option<(&'static Calendar, CalendarProfile)> {
    CALENDAR_2025B.as_ref().map(|calendar| (calendar, PROFILE))
}

/// Chọn đúng bộ luật theo ba trường persisted; thiếu hay khác bất kỳ trường nào đều đóng.
pub fn pinned(policy: i32, version: &str, sha256: &str) -> Option<&'static Calendar> {
    let requested = (policy, version, sha256);
    (requested == PROFILE.digest_fields())
        .then(|| CALENDAR_2025B.as_ref())
        .flatten()
}

impl Calendar {
    /// Kiểm digest trước parse; reject dữ liệu thiếu, trùng zone hoặc transition lùi.
    fn decode(data: &'static [u8]) -> Option<Self> {
        if format!("{:x}", Sha256::digest(data)) != PROFILE.artifact_sha256 {
            return None;
        }
        let mut cursor = data.strip_prefix(b"AIMSTZ1\0")?;
        let count = u16::from_be_bytes(take(&mut cursor)?);
        let mut zones = BTreeMap::new();
        for _ in 0..count {
            let [length] = take(&mut cursor)?;
            let (name, rest) = cursor.split_at_checked(usize::from(length))?;
            cursor = rest;
            let name = std::str::from_utf8(name).ok()?;
            let entries = usize::from(u16::from_be_bytes(take(&mut cursor)?));
            let initial = i32::from_be_bytes(take(&mut cursor)?);
            let mut transitions = Vec::with_capacity(entries);
            let mut offsets = BTreeSet::from([initial]);
            let mut previous = LOWER;
            for _ in 0..entries {
                let at = i64::from_be_bytes(take(&mut cursor)?);
                let offset = i32::from_be_bytes(take(&mut cursor)?);
                if at <= previous || at >= CYCLE_END {
                    return None;
                }
                previous = at;
                transitions.push((at, offset));
                offsets.insert(offset);
            }
            let zone = CalendarZone {
                initial,
                transitions,
                offsets,
            };
            if zones.insert(name, zone).is_some() {
                return None;
            }
        }
        cursor.is_empty().then_some(Self { zones })
    }

    /// Tìm tên canonical theo artifact, loại tên alias hoặc tên chỉ tồn tại trên host.
    pub fn zone(&self, name: &str) -> Option<&CalendarZone> {
        self.zones.get(name)
    }
}

impl CalendarZone {
    /// Ánh xạ UTC sang wall time theo offset có hiệu lực tại instant có pin.
    pub fn to_local(&self, utc: DateTime<Utc>) -> Option<NaiveDateTime> {
        let offset = self.offset_at(utc.timestamp())?;
        utc.naive_utc()
            .checked_add_signed(TimeDelta::seconds(i64::from(offset)))
    }

    /// Dò các offset của zone rồi round-trip, tách gap khỏi overlap theo thứ tự UTC.
    pub fn to_utc(&self, local: NaiveDateTime) -> MappedLocalTime<DateTime<Utc>> {
        let mut earliest = None;
        let mut latest = None;
        for &offset in &self.offsets {
            let Some(candidate) = local.checked_sub_signed(TimeDelta::seconds(i64::from(offset)))
            else {
                continue;
            };
            let utc = candidate.and_utc();
            if self.offset_at(utc.timestamp()) != Some(offset) {
                continue;
            }
            earliest = Some(earliest.map_or(utc, |previous: DateTime<Utc>| previous.min(utc)));
            latest = Some(latest.map_or(utc, |previous: DateTime<Utc>| previous.max(utc)));
        }
        match (earliest, latest) {
            (Some(first), Some(last)) if first != last => MappedLocalTime::Ambiguous(first, last),
            (Some(utc), _) => MappedLocalTime::Single(utc),
            _ => MappedLocalTime::None,
        }
    }

    /// Tìm offset bằng transition cuối cùng, dùng chu kỳ đã kiểm khi qua 2499.
    fn offset_at(&self, timestamp: i64) -> Option<i32> {
        if !(LOWER..UPPER).contains(&timestamp) {
            return None;
        }
        let lookup = if timestamp >= CYCLE_END {
            CYCLE_START + (timestamp - CYCLE_START) % CYCLE_SECONDS
        } else {
            timestamp
        };
        let end = self.transitions.partition_point(|(at, _)| *at <= lookup);
        Some(
            end.checked_sub(1)
                .map_or(self.initial, |index| self.transitions[index].1),
        )
    }
}

/// Đọc đúng số byte rồi tăng cursor để mọi lần decode đều kiểm biên.
fn take<const N: usize>(cursor: &mut &[u8]) -> Option<[u8; N]> {
    let (value, rest) = cursor.split_at_checked(N)?;
    *cursor = rest;
    value.try_into().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::num::NonZeroU16;

    use chrono::NaiveDate;
    use iot_domain::rule_schedule::{
        CalendarDecision, ScheduleMode, next_occurrence, resolve_occurrence,
    };

    /// Kiểm DST gap, lần overlap đầu, và lịch tương lai trong phần chu kỳ của cùng artifact.
    #[test]
    fn spring_gap_and_earliest_fall_overlap_use_the_pinned_profile() {
        let (calendar, profile) = current().unwrap();
        let zone = calendar.zone("America/New_York").unwrap();
        let gap = NaiveDate::from_ymd_opt(2026, 3, 8)
            .unwrap()
            .and_hms_opt(2, 30, 0)
            .unwrap();
        let overlap = NaiveDate::from_ymd_opt(2026, 11, 1)
            .unwrap()
            .and_hms_opt(1, 30, 0)
            .unwrap();
        let first = "2026-11-01T05:30:00Z".parse::<DateTime<Utc>>().unwrap();
        assert_eq!(zone.to_utc(gap), MappedLocalTime::None);
        assert_eq!(
            resolve_occurrence(
                &ScheduleMode::Daily,
                overlap.date(),
                zone.to_utc(overlap),
                first
            )
            .unwrap(),
            CalendarDecision::DueAt(first),
        );
        assert_eq!(zone.to_local(first), Some(overlap));
        let future = NaiveDate::from_ymd_opt(2800, 7, 1)
            .unwrap()
            .and_hms_opt(12, 0, 0)
            .unwrap();
        assert_eq!(
            zone.to_utc(future).single().unwrap(),
            "2800-07-01T16:00:00Z".parse::<DateTime<Utc>>().unwrap(),
        );
        assert!(pinned(profile.policy_version, "2024b", profile.artifact_sha256).is_none());
        assert!(pinned(profile.policy_version, profile.tzdb_version, "wrong").is_none());
    }

    /// Kiểm zone mới của 2025b để phân biệt artifact với ICU oracle 2024b.
    #[test]
    fn coyhaique_does_not_follow_santiago_in_april_2025() {
        let (calendar, _) = current().unwrap();
        let utc = "2025-04-06T06:00:00Z".parse::<DateTime<Utc>>().unwrap();
        let city = calendar.zone("America/Coyhaique").unwrap();
        let capital = calendar.zone("America/Santiago").unwrap();
        assert_eq!(
            city.to_local(utc),
            Some((utc - TimeDelta::hours(3)).naive_utc())
        );
        assert_eq!(
            capital.to_local(utc),
            Some((utc - TimeDelta::hours(4)).naive_utc())
        );
    }

    /// Lịch DAILY đi qua gap, dùng giờ địa phương đã pin và không bù occurrence bỏ lỡ.
    #[test]
    fn next_occurrence_skips_the_gap_without_catch_up() {
        let (calendar, _) = current().unwrap();
        let zone = calendar.zone("America/New_York").unwrap();
        let after = "2026-03-07T08:00:00Z".parse::<DateTime<Utc>>().unwrap();
        let local = zone.to_local(after).unwrap();
        assert_eq!(
            next_occurrence(
                &ScheduleMode::Daily,
                local.date(),
                NonZeroU16::new(4).unwrap(),
                after,
                after,
                |date| zone.to_utc(date.and_hms_opt(2, 30, 0).unwrap()),
            )
            .unwrap()
            .unwrap()
            .due_at,
            "2026-03-09T06:30:00Z".parse::<DateTime<Utc>>().unwrap(),
        );
    }
}
