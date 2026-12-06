//! Scoped read FEAT016–019 từ Command ledger đã materialize.

use chrono::{DateTime, Utc};
use iot_domain::{identity::SessionProof, workspace::WorkspaceAdmission};
use uuid::Uuid;

use crate::{
    command_admission::CommandAdmissionTransaction,
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
};

enum CommandSelector<'a> {
    Id(Uuid),
    Intent {
        device: Uuid,
        route: &'a str,
        digest: &'a [u8; 32],
    },
}

pub enum RequestedValue {
    Number(f64),
    Boolean(bool),
    Text(String),
}

pub struct CommandLedgerRead {
    pub id: Uuid,
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub actuator_key: String,
    pub source: String,
    pub state: String,
    pub outcome: String,
    pub requested: RequestedValue,
    pub issued_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub completed_at: Option<DateTime<Utc>>,
    pub revision: i64,
    pub fixture_result: Option<String>,
}

/// Dữ liệu ACK đã parse; scope và session vẫn do service xác thực.
pub struct UnknownAcknowledgement<'a> {
    pub command: Uuid,
    pub revision: i64,
    pub key_digest: &'a [u8; 32],
    pub request_digest: &'a [u8; 32],
    pub reason: &'a str,
    pub observation_json: Option<&'a str>,
}

pub enum AcknowledgementError {
    Application(ApplicationError),
    VersionConflict(i64),
    KeyExpired,
    NotUnknown,
    AlreadyResolved,
    InvalidObservation,
}

impl From<ApplicationError> for AcknowledgementError {
    /// Giữ lỗi IAM và storage đã lọc khi chạy qua boundary ACK.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

pub trait CommandReadTransaction: DeviceTransaction {
    /// Stage ACK và receipt dưới session đã xác thực, chỉ trả snapshot sau commit ở service.
    fn acknowledge_unknown(
        &mut self,
        scope: &WorkspaceAdmission,
        session: Uuid,
        input: UnknownAcknowledgement<'_>,
    ) -> impl Future<Output = Result<Option<String>, AcknowledgementError>> + Send;

    /// Param: scope, command — current workspace admission và selector của request.
    /// Output: snapshot không có evidence chưa được qualify qua writer.
    fn read_command_ledger(
        &mut self,
        scope: &WorkspaceAdmission,
        command: Uuid,
        fixture_session: Option<Uuid>,
    ) -> impl Future<Output = Result<Option<CommandLedgerRead>, ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct CommandReadService<S> {
    store: S,
    fixture_results: bool,
}

impl<S> CommandReadService<S>
where
    S: DeviceStore,
    S::Transaction: CommandReadTransaction + CommandAdmissionTransaction,
{
    /// Param: store — transaction factory từ composition hiện hành.
    pub fn new(store: S) -> Self {
        Self {
            store,
            fixture_results: false,
        }
    }

    /// Bật projection result có kiểu trên launcher đã cài routine lab riêng.
    pub fn with_fixture_results(mut self) -> Self {
        self.fixture_results = true;
        self
    }

    /// ACK theo current scope và CAS trên launcher đã cài routine bảo vệ.
    pub async fn acknowledge(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        input: UnknownAcknowledgement<'_>,
    ) -> Result<String, AcknowledgementError> {
        let mut tx = self.store.begin_device().await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_device_scope(workspace, principal.user_id())
            .await?
            .authorize_command_history(&principal)
            .map_err(ApplicationError::from)?;
        if !self.fixture_results {
            return Err(ApplicationError::Unavailable.into());
        }
        let snapshot = tx
            .acknowledge_unknown(&scope, principal.session_id(), input)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        tx.commit_device().await?;
        Ok(snapshot)
    }

    /// Param: proof, workspace, command — session proof và scope/selector cần đối chiếu trong DB.
    /// Output: snapshot Command trong scope, giữ nguyên TTL và revision bền vững.
    pub async fn get(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        command: Uuid,
    ) -> Result<CommandLedgerRead, ApplicationError> {
        self.read(proof, workspace, CommandSelector::Id(command))
            .await?
            .ok_or(ApplicationError::ResourceNotFound)
    }

    /// Tra ý định gốc theo actor và device hiện hành; None vẫn là tình trạng chưa kết luận.
    pub async fn lookup(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
        route: &str,
        digest: &[u8; 32],
    ) -> Result<Option<CommandLedgerRead>, ApplicationError> {
        self.read(
            proof,
            workspace,
            CommandSelector::Intent {
                device,
                route,
                digest,
            },
        )
        .await
    }

    /// Dùng cùng scope cho selector ID hoặc receipt, đọc ledger trong transaction đã khóa IAM.
    async fn read(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        selector: CommandSelector<'_>,
    ) -> Result<Option<CommandLedgerRead>, ApplicationError> {
        let mut tx = self.store.begin_device().await?;
        let locked = tx.lock_device_actor(proof, None).await?;
        let principal =
            locked
                .session
                .authorize_actor(&locked.account, proof, locked.observed_at, false)?;
        let scope = tx
            .lock_device_scope(workspace, principal.user_id())
            .await?
            .authorize_command_history(&principal)?;
        let fixture_session = self.fixture_results.then(|| principal.session_id());
        let command = match selector {
            CommandSelector::Id(command) => Some(command),
            CommandSelector::Intent {
                device,
                route,
                digest,
            } => {
                let target = tx
                    .device_detail(workspace, device)
                    .await?
                    .filter(|target| target.pin.permits_schema(&scope))
                    .ok_or(ApplicationError::ResourceNotFound)?;
                tx.command_replay(&scope, target.pin.device_id, route, digest)
                    .await?
                    .filter(|receipt| receipt.replay_until > locked.observed_at)
                    .map(|receipt| receipt.original.command)
            }
        };
        let result = if let Some(command) = command {
            tx.read_command_ledger(&scope, command, fixture_session)
                .await?
        } else {
            None
        };
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        tx.commit_device().await?;
        Ok(result)
    }
}
