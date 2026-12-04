use iot_domain::rule_lifecycle::{
    RuleLifecycleError, RuleLifecycleMutation, RuleRuntimeChange, RuleStatus, RuleVersionPointers,
};
use uuid::Uuid;

/// Kiểm publish mới không đổi bản đang chạy cho tới khi chọn activate hoặc enable sau disable.
#[test]
fn preserves_active_version_when_publishing_without_activation() {
    let draft = RuleVersionPointers {
        status: RuleStatus::Draft,
        published: None,
        active: None,
    };
    let first = Uuid::from_u128(1);
    let second = Uuid::from_u128(2);
    let (disabled, change) = draft
        .transition(RuleLifecycleMutation::Publish {
            version_id: first,
            activate: false,
        })
        .unwrap();
    assert_eq!(disabled.status, RuleStatus::Disabled);
    assert_eq!(change, RuleRuntimeChange::None);
    let (running, _) = disabled.transition(RuleLifecycleMutation::Enable).unwrap();
    let (staged, change) = running
        .transition(RuleLifecycleMutation::Publish {
            version_id: second,
            activate: false,
        })
        .unwrap();
    assert_eq!(change, RuleRuntimeChange::None);
    assert_eq!(staged.published, Some(second));
    assert_eq!(staged.run_version(None), Ok(first));
    assert_eq!(
        staged.run_version(Some(second)),
        Err(RuleLifecycleError::VersionConflict)
    );
    let (disabled, change) = staged.transition(RuleLifecycleMutation::Disable).unwrap();
    assert_eq!(
        change,
        RuleRuntimeChange::Disable {
            previous_active: Some(first)
        }
    );
    let (running, _) = disabled.transition(RuleLifecycleMutation::Enable).unwrap();
    assert_eq!(running.run_version(Some(second)), Ok(second));
}

/// Yêu cầu qua disable để review `ERROR_DISABLED` và không mở lại rule đã archive.
#[test]
fn enforces_error_disabled_review_and_archive_gate() {
    let version = Uuid::from_u128(1);
    let error_disabled = RuleVersionPointers {
        status: RuleStatus::ErrorDisabled,
        published: Some(version),
        active: None,
    };
    assert_eq!(
        error_disabled.transition(RuleLifecycleMutation::Enable),
        Err(RuleLifecycleError::StateConflict)
    );
    assert_eq!(
        error_disabled.transition(RuleLifecycleMutation::Publish {
            version_id: version,
            activate: true
        }),
        Err(RuleLifecycleError::StateConflict)
    );
    let (disabled, _) = error_disabled
        .transition(RuleLifecycleMutation::Disable)
        .unwrap();
    let (running, _) = disabled.transition(RuleLifecycleMutation::Enable).unwrap();
    assert_eq!(
        running.transition(RuleLifecycleMutation::Archive),
        Err(RuleLifecycleError::StateConflict)
    );
    let (archived, _) = disabled.transition(RuleLifecycleMutation::Archive).unwrap();
    assert_eq!(archived.published, Some(version));
    assert_eq!(
        archived.run_version(None),
        Err(RuleLifecycleError::StateConflict)
    );
    assert_eq!(
        archived.transition(RuleLifecycleMutation::Enable),
        Err(RuleLifecycleError::StateConflict)
    );
}
