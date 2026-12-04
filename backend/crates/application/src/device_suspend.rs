//! Suspend 039 dưới quyền Admin hiện hành, trước giai đoạn worker ingress.

use chrono::{DateTime, Utc};
use iot_domain::{
    device_revocation::suspend_reason,
    identity::{Principal, SessionProof},
    workspace::WorkspaceAdmission,
};
use uuid::Uuid;

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
};

#[derive(Debug, PartialEq, Eq)]
pub struct SuspendAdmission {
    pub operation: Uuid,
    pub revision: i64,
    pub lifecycle_epoch: i64,
}

pub struct LockedSuspend {
    pub revision: i64,
    pub current: Option<SuspendAdmission>,
    pub available: bool,
    pub supersedes_resume: Option<Uuid>,
}

pub struct SuspendIntent<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub principal: &'a Principal,
    pub device: Uuid,
    pub revision: i64,
    pub supersedes_resume: Option<Uuid>,
    pub correlation: Uuid,
    pub reason: String,
    pub now: DateTime<Utc>,
}

pub trait DeviceSuspendTransaction: WorkspaceTransaction {
    /// Khóa Device theo tenant trước khi lấy precondition và operation frontier.
    fn lock_suspend(
        &mut self,
        workspace: Uuid,
        device: Uuid,
    ) -> impl Future<Output = Result<Option<LockedSuspend>, ApplicationError>> + Send;

    /// Đọc clock sau khi khóa Device để kiểm hiệu lực session.
    fn suspend_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Ghi durable pending intent, giữ zero ingress slot và network operation.
    fn persist_suspend(
        &mut self,
        intent: SuspendIntent<'_>,
    ) -> impl Future<Output = Result<SuspendAdmission, ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: DeviceSuspendTransaction,
{
    /// Chặn backend và commit pending revoke/cancel trước khi worker xử lý broker.
    pub async fn suspend_device(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        device: Uuid,
        revision: i64,
        correlation: Uuid,
        reason: &str,
    ) -> Result<SuspendAdmission, ApplicationError> {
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
        let target = tx
            .lock_suspend(scope.workspace_id, device)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        let now = tx.suspend_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        if revision != target.revision {
            return Err(ApplicationError::StaleRevision);
        }
        let reason = suspend_reason(reason).ok_or(ApplicationError::InvalidInput)?;
        if let Some(current) = target.current {
            tx.commit().await?;
            return Ok(current);
        }
        if !target.available || revision >= 9_007_199_254_740_991 {
            return Err(ApplicationError::Conflict);
        }
        let admission = tx
            .persist_suspend(SuspendIntent {
                scope: &scope,
                principal: &principal,
                device,
                revision,
                supersedes_resume: target.supersedes_resume,
                correlation,
                reason,
                now,
            })
            .await?;
        tx.commit().await?;
        Ok(admission)
    }
}
