//! FEAT016/018 scoped admission replay and fail-closed fresh intent guards.

use chrono::{DateTime, Utc};
use iot_domain::{
    command_admission::{AdmissionDecision, AdmissionFacts, decide_admission},
    command_clock::{ClockEvidence, ClockPolicy, verify_command_clock},
    command_deadline::command_expiry_ms,
    identity::{Principal, SessionProof},
    template::{StreamType, StreamValue},
    workspace::{WorkspaceAdmission, WorkspaceRole},
};
use uuid::Uuid;

use crate::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
};

pub struct AdmissionKey<'a> {
    pub route: &'a str,
    pub key_digest: &'a [u8; 32],
    pub request_digest: &'a [u8; 32],
}

pub struct OriginalAdmission {
    pub command: Uuid,
    pub issued_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
}

pub struct CommandReplay {
    pub digest: [u8; 32],
    pub replay_until: DateTime<Utc>,
    pub original: OriginalAdmission,
}

pub enum CommandAdmissionError {
    Application(ApplicationError),
    InvalidCapability,
    KeyExpired,
    State,
    Maintenance,
    Offline,
    ClockUnsynced,
    Busy,
}

impl From<ApplicationError> for CommandAdmissionError {
    fn from(value: ApplicationError) -> Self {
        Self::Application(value)
    }
}

pub struct FreshCommand<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub principal: &'a Principal,
    pub device: Uuid,
    pub stream: &'a str,
    pub stream_type: StreamType,
    pub requested: &'a StreamValue,
    pub key: &'a AdmissionKey<'a>,
}

pub trait CommandAdmissionTransaction: DeviceTransaction {
    /// Acquire the scoped broker slot before taking any IAM or device lock.
    fn lock_fixture_command_clock(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> impl Future<Output = Result<bool, ApplicationError>> + Send;

    /// Resolve the trusted observation and configured policy after the device lock.
    fn fixture_command_clock(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> impl Future<Output = Result<Option<(ClockPolicy, ClockEvidence)>, ApplicationError>> + Send;

    /// Reserve or preempt an eligible actuator and stage the atomic admission.
    fn stage_fresh_command(
        &mut self,
        command: FreshCommand<'_>,
    ) -> impl Future<Output = Result<OriginalAdmission, CommandAdmissionError>> + Send;

    /// Scope replay to the current actor, device, canonical route and key.
    fn command_replay(
        &mut self,
        scope: &WorkspaceAdmission,
        device: Uuid,
        key: &AdmissionKey<'_>,
    ) -> impl Future<Output = Result<Option<CommandReplay>, ApplicationError>> + Send;

    /// Read presence and maintenance under the Device fence, without granting clock authority.
    fn command_runtime(
        &mut self,
        scope: &WorkspaceAdmission,
        device: Uuid,
        active: bool,
    ) -> impl Future<Output = Result<AdmissionFacts, ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct CommandAdmissionService<S> {
    store: S,
    fixture_clock: bool,
}

impl<S: DeviceStore<Transaction: CommandAdmissionTransaction>> CommandAdmissionService<S> {
    pub fn new(store: S) -> Self {
        Self {
            store,
            fixture_clock: false,
        }
    }

    /// Enable the separately provisioned owned-fixture clock authority.
    pub fn with_fixture_clock(mut self) -> Self {
        self.fixture_clock = true;
        self
    }

    /// Verify the current actor and pinned capability before reading idempotency.
    pub async fn replay_or_deny(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
        actuator: &str,
        requested: &StreamValue,
        key: &AdmissionKey<'_>,
    ) -> Result<OriginalAdmission, CommandAdmissionError> {
        let mut tx = self.store.begin_device().await?;
        let clock_fenced =
            self.fixture_clock && tx.lock_fixture_command_clock(workspace, device).await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_device_scope(workspace, principal.user_id())
            .await?
            .authorize(&principal, false)
            .map_err(ApplicationError::from)?;
        let target = tx
            .lock_device_metadata(workspace, device)
            .await?
            .filter(|target| {
                scope.role == WorkspaceRole::Admin || target.pin.owner_user_id == scope.user_id
            })
            .ok_or(ApplicationError::ResourceNotFound)?;
        let schema = tx
            .pinned_schema(workspace, target.pin.template_version_id)
            .await?;
        let stream = schema
            .content
            .draft()
            .streams
            .iter()
            .find(|stream| stream.key == actuator && stream.accepts_set_value(requested))
            .ok_or(CommandAdmissionError::InvalidCapability)?;
        let replay = tx.command_replay(&scope, device, key).await?;
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        if let Some(row) = replay {
            if now >= row.replay_until {
                return Err(CommandAdmissionError::KeyExpired);
            }
            if row.digest != *key.request_digest {
                return Err(ApplicationError::IdempotencyConflict.into());
            }
            tx.commit_device().await?;
            return Ok(row.original);
        }

        let mut facts = tx
            .command_runtime(&scope, device, target.lifecycle == "ACTIVE")
            .await?;
        let clock = if clock_fenced {
            tx.fixture_command_clock(workspace, device).await?
        } else {
            None
        };
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        let now_ms = now.timestamp_millis();
        facts.clock_synced = clock.is_some_and(|(policy, observation)| {
            command_expiry_ms(now_ms).is_some_and(|expires| {
                verify_command_clock(policy, observation.binding, observation, now_ms, expires)
                    .is_some()
            })
        });
        match decide_admission::<()>(now_ms, key.request_digest, None, facts) {
            AdmissionDecision::Admit { .. } => {
                let original = tx
                    .stage_fresh_command(FreshCommand {
                        scope: &scope,
                        principal: &principal,
                        device,
                        stream: actuator,
                        stream_type: stream.data_type,
                        requested,
                        key,
                    })
                    .await?;
                let clock = tx.fixture_command_clock(workspace, device).await?;
                let now = tx.device_now().await?;
                locked
                    .session
                    .authorize_actor(&locked.account, proof, now, false)
                    .map_err(ApplicationError::from)?;
                let last_clock_valid = clock.is_some_and(|(policy, observation)| {
                    verify_command_clock(
                        policy,
                        observation.binding,
                        observation,
                        now.timestamp_millis(),
                        original.expires_at.timestamp_millis(),
                    )
                    .is_some()
                });
                if !last_clock_valid {
                    return Err(CommandAdmissionError::ClockUnsynced);
                }
                if !matches!(
                    decide_admission::<()>(now.timestamp_millis(), key.request_digest, None, facts),
                    AdmissionDecision::Admit { .. }
                ) {
                    return Err(CommandAdmissionError::Offline);
                }
                tx.commit_device().await?;
                Ok(original)
            }
            denial => Err(match denial {
                AdmissionDecision::StateConflict => CommandAdmissionError::State,
                AdmissionDecision::Maintenance => CommandAdmissionError::Maintenance,
                AdmissionDecision::Offline => CommandAdmissionError::Offline,
                AdmissionDecision::ClockUnsynced => CommandAdmissionError::ClockUnsynced,
                _ => ApplicationError::Unavailable.into(),
            }),
        }
    }
}
