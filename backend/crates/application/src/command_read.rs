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

pub trait CommandReadTransaction: DeviceTransaction {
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
        Self { store, fixture_results: false }
    }

    /// Bật projection result có kiểu trên launcher đã cài routine lab riêng.
    pub fn with_fixture_results(mut self) -> Self {
        self.fixture_results = true;
        self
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
            CommandSelector::Intent { device, route, digest } => {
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
