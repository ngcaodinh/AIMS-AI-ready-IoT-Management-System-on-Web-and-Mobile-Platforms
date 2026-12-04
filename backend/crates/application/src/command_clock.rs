//! Clock evidence port shared by admission and final claim.

use iot_domain::command_clock::{
    ClockBinding, ClockEvidence, ClockPolicy, VerifiedDeadline, verify_command_clock,
};

use crate::error::ApplicationError;

pub trait CommandClockSource {
    /// Resolve issuer evidence for the current binding from a trusted transport or protected store.
    fn clock_observation(
        &mut self,
        binding: ClockBinding,
    ) -> impl Future<Output = Result<Option<ClockEvidence>, ApplicationError>> + Send;
}

/// Verify the observation against the authoritative DB instant sampled under the caller's fences.
pub async fn command_deadline_from_clock(
    source: &mut impl CommandClockSource,
    policy: ClockPolicy,
    binding: ClockBinding,
    db_now_ms: i64,
    expires_ms: i64,
) -> Result<Option<VerifiedDeadline>, ApplicationError> {
    Ok(source
        .clock_observation(binding)
        .await?
        .and_then(|evidence| {
            verify_command_clock(policy, binding, evidence, db_now_ms, expires_ms)
        }))
}
