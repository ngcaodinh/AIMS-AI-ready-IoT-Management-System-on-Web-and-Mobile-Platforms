//! Scoped read FEAT016–019 từ Command ledger đã materialize.

use chrono::{DateTime, Utc};
use iot_domain::{identity::SessionProof, workspace::WorkspaceAdmission};
use uuid::Uuid;

use crate::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
};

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
}

pub trait CommandReadTransaction: DeviceTransaction {
    /// Param: scope, command — current workspace admission và selector của request.
    /// Output: snapshot không có evidence chưa được qualify qua writer.
    fn read_command_ledger(
        &mut self,
        scope: &WorkspaceAdmission,
        command: Uuid,
    ) -> impl Future<Output = Result<Option<CommandLedgerRead>, ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct CommandReadService<S> {
    store: S,
}

impl<S: DeviceStore<Transaction: CommandReadTransaction>> CommandReadService<S> {
    /// Param: store — transaction factory từ composition hiện hành.
    pub fn new(store: S) -> Self {
        Self { store }
    }

    /// Param: proof, workspace, command — session proof và scope/selector cần đối chiếu trong DB.
    /// Output: snapshot Command trong scope, giữ nguyên TTL và revision bền vững.
    pub async fn get(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        command: Uuid,
    ) -> Result<CommandLedgerRead, ApplicationError> {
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
        let result = tx.read_command_ledger(&scope, command).await?;
        let now = tx.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        tx.commit_device().await?;
        result.ok_or(ApplicationError::ResourceNotFound)
    }
}
