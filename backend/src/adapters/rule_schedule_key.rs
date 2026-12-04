//! Định danh local occurrence FEAT026 từ calendar profile bất biến.

use chrono::{NaiveDate, NaiveTime, Timelike};
use iot_application::error::ApplicationError;
use iot_domain::rule_schedule::ScheduleMode;
use serde_json::json;
use uuid::Uuid;

/// Hash tuple v1 của giờ địa phương đã validate; dueAt và lease không thuộc identity.
pub fn occurrence_digest(
    workspace_id: Uuid,
    rule_version_id: Uuid,
    mode: &ScheduleMode,
    local_date: NaiveDate,
    local_time: NaiveTime,
    canonical_zone: &str,
    calendar_policy_version: u32,
) -> Result<[u8; 32], ApplicationError> {
    if local_time.second() != 0 || local_time.nanosecond() != 0 {
        return Err(ApplicationError::Unavailable);
    }
    let mode = match mode {
        ScheduleMode::Once(date) if *date == local_date => "ONCE",
        ScheduleMode::Once(_) => return Err(ApplicationError::Unavailable),
        ScheduleMode::Daily => "DAILY",
        ScheduleMode::Weekly(_) => "WEEKLY",
    };
    crate::device_canonical::body_hash(&json!([
        1,
        workspace_id,
        rule_version_id,
        mode,
        local_date.format("%Y-%m-%d").to_string(),
        local_time.format("%H:%M").to_string(),
        canonical_zone,
        calendar_policy_version
    ]))
    .map_err(|_| ApplicationError::Unavailable)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{DateTime, MappedLocalTime, TimeDelta, Weekday};
    use iot_domain::rule_schedule::{CalendarDecision, ScheduleError, resolve_occurrence};
    use serde_json::Value;

    /// Dùng mapping DST độc lập đã pin trong fixture để kiểm hash, gap và repeat.
    #[test]
    fn occurrence_vectors_use_local_calendar_and_earlier_repeat() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../contracts/fixtures/rule/schedule-occurrence.v1.json"
        ))
        .unwrap();
        for vector in fixture["vectors"].as_array().unwrap() {
            let tuple = vector["input"].as_array().unwrap();
            let date: NaiveDate = tuple[4].as_str().unwrap().parse().unwrap();
            let mode = match tuple[3].as_str().unwrap() {
                "ONCE" => ScheduleMode::Once(date),
                "DAILY" => ScheduleMode::Daily,
                "WEEKLY" => ScheduleMode::Weekly(vec![Weekday::Sun]),
                _ => panic!("invalid schedule fixture mode"),
            };
            let digest = occurrence_digest(
                tuple[1].as_str().unwrap().parse().unwrap(),
                tuple[2].as_str().unwrap().parse().unwrap(),
                &mode,
                date,
                NaiveTime::parse_from_str(tuple[5].as_str().unwrap(), "%H:%M").unwrap(),
                tuple[6].as_str().unwrap(),
                tuple[7].as_u64().unwrap().try_into().unwrap(),
            )
            .unwrap();
            assert_eq!(
                digest
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect::<String>(),
                vector["sha256"]
            );
            let instants: Vec<_> = vector["instants"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| {
                    item.as_str()
                        .unwrap()
                        .parse::<DateTime<chrono::Utc>>()
                        .unwrap()
                })
                .collect();
            let published = date
                .pred_opt()
                .unwrap()
                .and_hms_opt(0, 0, 0)
                .unwrap()
                .and_utc();
            if let [first, second] = instants.as_slice() {
                assert_eq!(*second - *first, TimeDelta::hours(1));
                assert_eq!(
                    resolve_occurrence(
                        &mode,
                        date,
                        MappedLocalTime::Ambiguous(*second, *first),
                        published
                    ),
                    Ok(CalendarDecision::DueAt(*first))
                );
            } else {
                assert!(instants.is_empty());
                assert_eq!(
                    resolve_occurrence(&mode, date, MappedLocalTime::None, published),
                    Ok(CalendarDecision::DstGap)
                );
                assert_eq!(
                    resolve_occurrence(
                        &ScheduleMode::Once(date),
                        date,
                        MappedLocalTime::None,
                        published
                    ),
                    Err(ScheduleError::InvalidOnce)
                );
            }
        }
    }
}
