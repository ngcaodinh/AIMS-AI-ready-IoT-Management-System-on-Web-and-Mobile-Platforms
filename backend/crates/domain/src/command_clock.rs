//! FEAT018 boot-scoped clock verification and monotonic expiration.

use uuid::Uuid;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ClockBinding {
    pub workspace: Uuid,
    pub device: Uuid,
    pub boot: Uuid,
    pub credential: Uuid,
    pub credential_generation: i64,
    pub connection: Uuid,
    pub connection_generation: i64,
    pub fence_revision: i64,
}

/// Returned by an independently authenticated clock source, never by HELLO.
#[derive(Clone, Copy, Debug)]
pub struct ClockEvidence {
    pub issuer: Uuid,
    pub binding: ClockBinding,
    pub observed_at_ms: i64,
    pub device_utc_at_observation_ms: i64,
    pub device_monotonic_at_observation_ms: u64,
    pub uncertainty_ms: u64,
}

/// Values supplied by the deployment's independently approved clock policy.
#[derive(Clone, Copy, Debug)]
pub struct ClockPolicy {
    pub issuer: Uuid,
    pub max_age_ms: u64,
    pub max_uncertainty_ms: u64,
}

/// Deadline in the reporting device's current monotonic clock.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct VerifiedDeadline {
    observed_monotonic_ms: u64,
    deadline_monotonic_ms: u64,
}

impl VerifiedDeadline {
    /// Exact expiry is exclusive, and a different boot/binding must be verified again.
    #[must_use]
    pub const fn permits(self, device_monotonic_ms: u64) -> bool {
        device_monotonic_ms >= self.observed_monotonic_ms
            && device_monotonic_ms < self.deadline_monotonic_ms
    }
}

/// Compare the issuer's observation with current DB UTC, independently of device wall clock jumps.
#[must_use]
pub fn verify_command_clock(
    policy: ClockPolicy,
    binding: ClockBinding,
    observation: ClockEvidence,
    db_now_ms: i64,
    command_expires_ms: i64,
) -> Option<VerifiedDeadline> {
    if policy.issuer.is_nil()
        || observation.issuer != policy.issuer
        || observation.binding != binding
        || binding.boot.is_nil()
        || binding.credential.is_nil()
        || binding.connection.is_nil()
        || binding.credential_generation <= 0
        || binding.connection_generation <= 0
        || binding.fence_revision <= 0
        || policy.max_age_ms == 0
        || policy.max_uncertainty_ms == 0
        || observation.uncertainty_ms == 0
        || observation.uncertainty_ms > policy.max_uncertainty_ms
        || observation
            .device_utc_at_observation_ms
            .abs_diff(observation.observed_at_ms)
            > observation.uncertainty_ms
    {
        return None;
    }
    let elapsed_ms = u64::try_from(db_now_ms.checked_sub(observation.observed_at_ms)?).ok()?;
    if elapsed_ms >= policy.max_age_ms || db_now_ms >= command_expires_ms {
        return None;
    }
    let latest_device_time = observation
        .device_utc_at_observation_ms
        .checked_add(i64::try_from(observation.uncertainty_ms).ok()?)?;
    let budget_ms = u64::try_from(
        command_expires_ms.checked_sub(latest_device_time.max(observation.observed_at_ms))?,
    )
    .ok()?;
    if budget_ms <= elapsed_ms {
        return None;
    }
    Some(VerifiedDeadline {
        observed_monotonic_ms: observation.device_monotonic_at_observation_ms,
        deadline_monotonic_ms: observation
            .device_monotonic_at_observation_ms
            .checked_add(budget_ms)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> (ClockPolicy, ClockBinding, ClockEvidence) {
        let binding = ClockBinding {
            workspace: Uuid::from_u128(1),
            device: Uuid::from_u128(2),
            boot: Uuid::from_u128(3),
            credential: Uuid::from_u128(4),
            credential_generation: 2,
            connection: Uuid::from_u128(5),
            connection_generation: 3,
            fence_revision: 4,
        };
        let issuer = Uuid::from_u128(6);
        (
            ClockPolicy {
                issuer,
                max_age_ms: 100,
                max_uncertainty_ms: 20,
            },
            binding,
            ClockEvidence {
                issuer,
                binding,
                observed_at_ms: 1_000,
                device_utc_at_observation_ms: 1_010,
                device_monotonic_at_observation_ms: 10_000,
                uncertainty_ms: 15,
            },
        )
    }

    #[test]
    fn deadline_uses_uncertainty_and_expires_on_monotonic_boundary() {
        let (policy, binding, observation) = fixture();
        let deadline = verify_command_clock(policy, binding, observation, 1_050, 1_200).unwrap();
        assert!(!deadline.permits(9_999));
        assert!(deadline.permits(10_174));
        assert!(!deadline.permits(10_175));
        assert_eq!(
            verify_command_clock(policy, binding, observation, 1_099, 1_124),
            None
        );
        assert_eq!(
            verify_command_clock(policy, binding, observation, 1_100, 1_200),
            None
        );
        assert_eq!(
            verify_command_clock(policy, binding, observation, 999, 1_200),
            None
        );
    }

    #[test]
    fn issuer_binding_and_uncertainty_must_all_match() {
        let (policy, binding, observation) = fixture();
        let verify = |observation| verify_command_clock(policy, binding, observation, 1_010, 1_200);
        assert_eq!(
            verify(ClockEvidence {
                issuer: Uuid::from_u128(9),
                ..observation
            }),
            None
        );
        for stale in [
            ClockBinding {
                workspace: Uuid::from_u128(9),
                ..binding
            },
            ClockBinding {
                boot: Uuid::from_u128(9),
                ..binding
            },
            ClockBinding {
                credential_generation: 1,
                ..binding
            },
            ClockBinding {
                connection: Uuid::from_u128(9),
                ..binding
            },
            ClockBinding {
                fence_revision: 3,
                ..binding
            },
        ] {
            assert_eq!(
                verify(ClockEvidence {
                    binding: stale,
                    ..observation
                }),
                None
            );
        }
        for uncertainty_ms in [0, 5, 21] {
            assert_eq!(
                verify(ClockEvidence {
                    uncertainty_ms,
                    ..observation
                }),
                None
            );
        }
        assert_eq!(
            verify(ClockEvidence {
                device_monotonic_at_observation_ms: u64::MAX,
                ..observation
            }),
            None
        );
    }
}
