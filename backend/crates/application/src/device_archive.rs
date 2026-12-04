//! Đọc blocker FEAT039 cho Admin dưới cùng fence IAM, không quyết định archive.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use chrono::{DateTime, Utc};
use iot_domain::{device_archive::ArchiveLifecycle, identity::SessionProof};
use uuid::Uuid;

#[derive(Debug, PartialEq, Eq)]
pub struct ArchiveLedgerFacts {
    pub lifecycle: ArchiveLifecycle,
    pub revision: i64,
    pub unsettled_command: bool,
    pub unsettled_ota: bool,
    pub unsettled_operation: bool,
}

pub trait ArchiveReadTransaction: WorkspaceTransaction {
    /// Đọc Device và các cờ blocker trong cùng snapshot; selector luôn thuộc tenant đã duyệt.
    fn archive_ledger_facts(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> impl Future<Output = Result<Option<(ArchiveLedgerFacts, DateTime<Utc>)>, ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: ArchiveReadTransaction,
{
    /**
     * Chỉ current Admin đọc trạng thái ledger của Device, trước mọi xử lý archive thật.
     * Input: proof, workspace và device phải được kiểm lại trong transaction hiện hành.
     * Output: dữ kiện tại lúc đọc; không xác nhận revocation hay cấp quyền cho mutation sau đó.
     * # Errors
     * Phiên hết quyền, thiết bị thiếu/ngoài tenant hoặc lỗi lưu trữ.
     */
    pub async fn read_archive_ledger_facts(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
    ) -> Result<ArchiveLedgerFacts, ApplicationError> {
        let mut tx = self.store.begin().await?;
        let locked = tx.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let scope = tx
            .lock_workspace(workspace, principal.user_id())
            .await?
            .authorize(&principal, true)?;
        let result = tx.archive_ledger_facts(scope.workspace_id, device).await?;
        let (facts, checked_at) = result.ok_or(ApplicationError::ResourceNotFound)?;
        locked
            .session
            .authorize(&locked.account, proof, checked_at, false)?;
        tx.commit().await?;
        Ok(facts)
    }
}
