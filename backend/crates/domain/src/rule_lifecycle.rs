//! Quy tắc con trỏ phiên bản FEAT-TN-030 trước khi ghi CAS và cancellation intent.

use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleStatus {
    Draft,
    Disabled,
    Enabled,
    ErrorDisabled,
    Archived,
}

impl RuleStatus {
    /// Mã trạng thái FEAT030 dùng cho snapshot metadata và audit.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Draft => "DRAFT",
            Self::Disabled => "DISABLED",
            Self::Enabled => "ENABLED",
            Self::ErrorDisabled => "ERROR_DISABLED",
            Self::Archived => "ARCHIVED",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RuleVersionPointers {
    pub status: RuleStatus,
    pub published: Option<Uuid>,
    pub active: Option<Uuid>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleLifecycleMutation {
    Publish { version_id: Uuid, activate: bool },
    Enable,
    Disable,
    Archive,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleLifecycleError {
    StateConflict,
    NotPublished,
    VersionConflict,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleRuntimeChange {
    None,
    Activate { replaces: Option<Uuid> },
    Disable { previous_active: Option<Uuid> },
}

impl RuleVersionPointers {
    /**
     * Tách version vừa publish khỏi version đang chạy để thay đổi draft không tác động runtime.
     * Input
     * Param: self — con trỏ của rule đã authorize và khóa tại revision hiện hành.
     * Param: mutation — thao tác đã kiểm schema/binding và version mới nếu publish.
     * Output: con trỏ mới cùng yêu cầu fence runtime cần commit trong cùng transaction.
     * # Errors
     * trạng thái không cho phép hoặc bật rule chưa có bản publish.
     */
    pub fn transition(
        self,
        mutation: RuleLifecycleMutation,
    ) -> Result<(Self, RuleRuntimeChange), RuleLifecycleError> {
        use RuleLifecycleError::{NotPublished, StateConflict};
        use RuleLifecycleMutation::{Archive, Disable, Enable, Publish};
        use RuleStatus::{Archived, Disabled, Draft, Enabled, ErrorDisabled};

        match mutation {
            Publish { .. } if self.status == Archived => Err(StateConflict),
            Publish {
                version_id,
                activate: false,
            } => Ok((
                Self {
                    status: if self.status == Draft {
                        Disabled
                    } else {
                        self.status
                    },
                    published: Some(version_id),
                    ..self
                },
                RuleRuntimeChange::None,
            )),
            Publish { activate: true, .. } | Enable if self.status == ErrorDisabled => {
                Err(StateConflict)
            }
            Publish {
                version_id,
                activate: true,
            } => Ok((
                Self {
                    status: Enabled,
                    published: Some(version_id),
                    active: Some(version_id),
                },
                RuleRuntimeChange::Activate {
                    replaces: self.active,
                },
            )),
            Enable if self.status == Archived => Err(StateConflict),
            Enable if self.status != Disabled => Err(if self.published.is_none() {
                NotPublished
            } else {
                StateConflict
            }),
            Enable => {
                let active = self.published.ok_or(NotPublished)?;
                Ok((
                    Self {
                        status: Enabled,
                        active: Some(active),
                        ..self
                    },
                    RuleRuntimeChange::Activate { replaces: None },
                ))
            }
            Disable if matches!(self.status, Enabled | ErrorDisabled) => Ok((
                Self {
                    status: Disabled,
                    active: None,
                    ..self
                },
                RuleRuntimeChange::Disable {
                    previous_active: self.active,
                },
            )),
            Archive if self.status == Disabled => Ok((
                Self {
                    status: Archived,
                    active: None,
                    ..self
                },
                RuleRuntimeChange::None,
            )),
            Disable | Archive => Err(StateConflict),
        }
    }

    /**
     * Chọn bản active để admission `RunNow` mới sau khi đã kiểm replay có quyền truy cập.
     * Input
     * Param: self — con trỏ hiện hành dưới fence.
     * Param: requested — version người gọi đã xác nhận, nếu có.
     * Output: ID immutable được pin cho lần admission.
     * # Errors
     * rule chưa bật hoặc version được xác nhận đã thay đổi.
     */
    pub fn run_version(self, requested: Option<Uuid>) -> Result<Uuid, RuleLifecycleError> {
        let active = self
            .active
            .filter(|_| self.status == RuleStatus::Enabled)
            .ok_or(RuleLifecycleError::StateConflict)?;
        if requested.is_some_and(|requested| requested != active) {
            return Err(RuleLifecycleError::VersionConflict);
        }
        Ok(active)
    }
}
