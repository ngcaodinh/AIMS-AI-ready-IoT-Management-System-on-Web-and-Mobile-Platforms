use std::num::NonZeroU16;

use chrono::{DateTime, MappedLocalTime, NaiveDate, TimeDelta, Weekday};
use iot_domain::{
    rule_condition::Connectivity,
    rule_connectivity::{
        ConnectivityDecision, ConnectivityFence, ConnectivityTransition, Direction,
        evaluate_transition,
    },
    rule_schedule::{
        CalendarDecision, DueDecision, ScheduleError, ScheduleMode, UpcomingOccurrence,
        check_schedule_due, next_occurrence, resolve_occurrence,
    },
    rule_wait::{
        LockedWait, WaitClaim, WaitCompletion, WaitDecision, WaitError, check_wait,
        check_wait_completion, wait_due_at,
    },
};
use uuid::Uuid;

/// Chọn occurrence đầu tiên khi local time lặp, bỏ gap của lịch lặp và từ chối ONCE sai.
#[test]
fn classifies_calendar_mapping_and_misfire() {
    let date = NaiveDate::from_ymd_opt(2026, 11, 1).unwrap();
    let first = DateTime::from_timestamp(1_793_511_000, 0).unwrap();
    let second = first + TimeDelta::hours(1);
    let published_at = first - TimeDelta::days(1);
    let weekly = ScheduleMode::Weekly(vec![Weekday::Sun]);
    assert_eq!(
        resolve_occurrence(
            &weekly,
            date,
            MappedLocalTime::Ambiguous(second, first),
            published_at
        ),
        Ok(CalendarDecision::DueAt(first))
    );
    assert_eq!(
        resolve_occurrence(&weekly, date, MappedLocalTime::None, published_at),
        Ok(CalendarDecision::DstGap)
    );
    assert_eq!(
        resolve_occurrence(
            &ScheduleMode::Once(date),
            date,
            MappedLocalTime::None,
            published_at
        ),
        Err(ScheduleError::InvalidOnce)
    );
    assert_eq!(
        resolve_occurrence(
            &ScheduleMode::Once(date),
            date,
            MappedLocalTime::Single(first),
            first
        ),
        Err(ScheduleError::InvalidOnce)
    );
    assert_eq!(
        resolve_occurrence(
            &ScheduleMode::Weekly(vec![Weekday::Sun, Weekday::Sun]),
            date,
            MappedLocalTime::Single(first),
            published_at
        ),
        Err(ScheduleError::InvalidWeekdays)
    );
    assert_eq!(check_schedule_due(first, published_at), DueDecision::NotDue);
    assert_eq!(
        check_schedule_due(first, first + TimeDelta::seconds(5)),
        DueDecision::WithinGrace
    );
    assert_eq!(
        check_schedule_due(first, first + TimeDelta::milliseconds(5001)),
        DueDecision::SkippedMisfire
    );
}

/// NextRun bỏ DST gap và không mở instant thứ hai của cùng một giờ lặp khi instant đầu đã qua.
#[test]
fn finds_only_future_calendar_occurrences_within_the_configured_bound() {
    let today = NaiveDate::from_ymd_opt(2026, 11, 1).unwrap();
    let tomorrow = today.succ_opt().unwrap();
    let first = DateTime::from_timestamp(1_793_511_000, 0).unwrap();
    let second = first + TimeDelta::hours(1);
    let next_day = first + TimeDelta::days(1);
    let published_at = first - TimeDelta::days(1);
    let horizon = NonZeroU16::new(2).unwrap();
    let next = UpcomingOccurrence {
        local_date: tomorrow,
        due_at: next_day,
    };
    assert_eq!(
        next_occurrence(
            &ScheduleMode::Daily,
            today,
            horizon,
            published_at,
            first,
            |date| {
                if date == today {
                    MappedLocalTime::Ambiguous(second, first)
                } else {
                    MappedLocalTime::Single(next_day)
                }
            }
        ),
        Ok(Some(next))
    );
    assert_eq!(
        next_occurrence(
            &ScheduleMode::Daily,
            today,
            horizon,
            published_at,
            first,
            |date| {
                if date == today {
                    MappedLocalTime::None
                } else {
                    MappedLocalTime::Single(next_day)
                }
            }
        ),
        Ok(Some(next))
    );
    let mut checks = 0;
    assert_eq!(
        next_occurrence(
            &ScheduleMode::Once(today),
            today,
            horizon,
            published_at,
            first,
            |_| {
                checks += 1;
                MappedLocalTime::Single(first)
            }
        ),
        Ok(None)
    );
    assert_eq!(checks, 2);
}

/// Kiểm intake đúng 30 giây, replay stale, version cũ, maintenance và scope sai.
#[test]
fn guards_connectivity_intake() {
    let occurred_at = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let transition = ConnectivityTransition {
        workspace_id: Uuid::from_u128(1),
        device_id: Uuid::from_u128(2),
        from: Connectivity::Online,
        to: Connectivity::Offline,
        occurred_at,
        presence_version: 4,
    };
    let fence = ConnectivityFence {
        workspace_id: transition.workspace_id,
        device_id: transition.device_id,
        current: transition.to,
        presence_version: 4,
        planned_maintenance: false,
    };
    let direction = Direction::OnlineToOffline;
    let boundary = occurred_at + TimeDelta::seconds(30);
    assert_eq!(
        evaluate_transition(direction, transition, fence, boundary),
        ConnectivityDecision::Evaluate
    );
    assert_eq!(
        evaluate_transition(
            direction,
            transition,
            fence,
            boundary + TimeDelta::milliseconds(1)
        ),
        ConnectivityDecision::SkippedStaleTrigger
    );
    assert_eq!(
        evaluate_transition(
            direction,
            transition,
            ConnectivityFence {
                current: Connectivity::Online,
                presence_version: 5,
                ..fence
            },
            boundary
        ),
        ConnectivityDecision::SkippedStateStale
    );
    assert_eq!(
        evaluate_transition(
            direction,
            transition,
            ConnectivityFence {
                planned_maintenance: true,
                ..fence
            },
            boundary
        ),
        ConnectivityDecision::SkippedMaintenance
    );
    assert_eq!(
        evaluate_transition(
            direction,
            transition,
            ConnectivityFence {
                workspace_id: Uuid::nil(),
                ..fence
            },
            boundary
        ),
        ConnectivityDecision::Quarantined
    );
    assert_eq!(
        evaluate_transition(
            Direction::OfflineToOnline,
            ConnectivityTransition {
                from: Connectivity::Unknown,
                to: Connectivity::Online,
                ..transition
            },
            ConnectivityFence {
                current: Connectivity::Online,
                ..fence
            },
            boundary
        ),
        ConnectivityDecision::DirectionMismatch
    );
}

/// WAIT dùng hạn lưu ban đầu sau restart và deadline chặn kể cả đúng dueAt.
#[test]
fn preserves_wait_due_time_and_absolute_deadline() {
    let entered_at = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let original_due = wait_due_at(entered_at, 60).unwrap();
    let deadline = entered_at + TimeDelta::seconds(900);
    assert_eq!(original_due, entered_at + TimeDelta::seconds(60));
    assert_eq!(
        check_wait(original_due, deadline, entered_at + TimeDelta::seconds(20)),
        WaitDecision::Pending
    );
    assert_eq!(
        check_wait(original_due, deadline, original_due),
        WaitDecision::Ready
    );
    assert_eq!(
        check_wait(original_due, original_due, original_due),
        WaitDecision::CancelledDeadline
    );
    assert_eq!(wait_due_at(entered_at, 4), Err(WaitError::InvalidDuration));
    assert_eq!(
        wait_due_at(entered_at, 601),
        Err(WaitError::InvalidDuration)
    );
}

/// Worker cũ không settle sau takeover; live lease vẫn phải qua guard và deadline.
#[test]
fn fences_wait_completion_before_settling_the_original_due_time() {
    let now = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
    let claim = WaitClaim {
        workspace_id: Uuid::from_u128(101),
        execution_id: Uuid::from_u128(1),
        action_index: 1,
        rule_generation: 3,
        lease_generation: 5,
    };
    let mut locked = LockedWait {
        claim,
        due_at: now,
        deadline: now + TimeDelta::seconds(5),
        lease_until: now + TimeDelta::seconds(10),
        execution_permitted: true,
    };
    assert_eq!(
        check_wait_completion(claim, &locked, now),
        WaitCompletion::Timing(WaitDecision::Ready)
    );
    assert_eq!(
        check_wait_completion(claim, &locked, locked.deadline),
        WaitCompletion::Timing(WaitDecision::CancelledDeadline)
    );
    assert_eq!(
        check_wait_completion(claim, &locked, locked.lease_until),
        WaitCompletion::ObsoleteClaim
    );
    assert_eq!(
        check_wait_completion(
            WaitClaim {
                workspace_id: Uuid::from_u128(102),
                ..claim
            },
            &locked,
            now
        ),
        WaitCompletion::ObsoleteClaim
    );
    locked.claim.lease_generation += 1;
    assert_eq!(
        check_wait_completion(claim, &locked, now),
        WaitCompletion::ObsoleteClaim
    );
    locked.execution_permitted = false;
    assert_eq!(
        check_wait_completion(locked.claim, &locked, now),
        WaitCompletion::CancelledGuard
    );
}
