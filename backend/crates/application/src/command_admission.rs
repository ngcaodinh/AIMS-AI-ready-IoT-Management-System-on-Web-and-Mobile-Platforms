//! FEAT016/018 scoped admission replay and fail-closed fresh intent guards.

use chrono::{DateTime, Utc};
use iot_domain::{
    command_admission::{AdmissionDecision, AdmissionFacts, decide_admission},
    identity::SessionProof,
    template::StreamValue,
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
}

impl From<ApplicationError> for CommandAdmissionError {
    fn from(value: ApplicationError) -> Self {
        Self::Application(value)
    }
}

pub trait CommandAdmissionTransaction: DeviceTransaction {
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
pub struct CommandAdmissionService<S>(pub S);

impl<S: DeviceStore<Transaction: CommandAdmissionTransaction>> CommandAdmissionService<S> {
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
        let mut tx = self.0.begin_device().await?;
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
        if !schema
            .content
            .draft()
            .streams
            .iter()
            .any(|stream| stream.key == actuator && stream.accepts_set_value(requested))
        {
            return Err(CommandAdmissionError::InvalidCapability);
        }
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

        let facts = tx
            .command_runtime(&scope, device, target.lifecycle == "ACTIVE")
            .await?;
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        Err(
            match decide_admission::<()>(now.timestamp_millis(), key.request_digest, None, facts) {
                AdmissionDecision::StateConflict => CommandAdmissionError::State,
                AdmissionDecision::Maintenance => CommandAdmissionError::Maintenance,
                AdmissionDecision::Offline => CommandAdmissionError::Offline,
                AdmissionDecision::ClockUnsynced => CommandAdmissionError::ClockUnsynced,
                _ => ApplicationError::Unavailable.into(),
            },
        )
    }
}
