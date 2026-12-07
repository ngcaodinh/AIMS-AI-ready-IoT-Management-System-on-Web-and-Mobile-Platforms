//! FEAT-TN-038: Event transition hiện hành, audit và durable fanout cùng transaction.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use chrono::{DateTime, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    event::{EventOperation, EventState},
    identity::{AuditRecord, SessionProof},
    workspace::WorkspaceAdmission,
};
use std::future::Future;
use uuid::Uuid;

/// Projection mutation chỉ dành cho actor đã được authorize theo resource của Event.
pub struct EventMutationSnapshot {
    pub event_id: Uuid,
    pub state: EventState,
    pub acknowledged_at: Option<DateTime<Utc>>,
    pub acknowledged_by: Option<Uuid>,
    pub resolved_at: Option<DateTime<Utc>>,
    pub resolved_by: Option<Uuid>,
    pub resolution_reason: Option<String>,
    pub revision: i64,
    pub updated_at: DateTime<Utc>,
}

pub trait EventMutationTransaction: WorkspaceTransaction {
    /// Khóa Event theo policy device trước, hoặc rule owner khi không có device; kiểm trước replay.
    fn lock_event_for_transition(
        &mut self,
        scope: &WorkspaceAdmission,
        event_id: Uuid,
    ) -> impl Future<Output = Result<EventMutationSnapshot, ApplicationError>> + Send;

    /// Lấy DB clock sau khi khóa Event, để session expiry và mốc mutation dùng cùng nguồn.
    fn event_transition_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Ghi một transition, revision, occurrence và đích fanout đã đóng băng; không gọi network.
    fn stage_event_transition(
        &mut self,
        scope: &WorkspaceAdmission,
        before: &EventMutationSnapshot,
        operation: &EventOperation,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<EventMutationSnapshot, ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: EventMutationTransaction,
{
    /**
     * ACK/resolve sau current auth; retry trả snapshot winner và không làm lại fanout/audit.
     * Input: proof xác thực phiên; workspace_id/event_id là locator; operation đã validate;
     * correlation_id do server tạo cho response/audit.
     * Output: snapshot committed và cờ idempotent, hoặc lỗi permission/commit đã lọc.
     */
    pub async fn transition_event(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        event_id: Uuid,
        operation: &EventOperation,
        correlation_id: Uuid,
    ) -> Result<(EventMutationSnapshot, bool), ApplicationError> {
        let mut tx = self.store.begin().await?;
        let locked = tx.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let scope = tx
            .lock_workspace(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let before = tx.lock_event_for_transition(&scope, event_id).await?;
        let now = tx.event_transition_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        if before.state.next(operation).is_none() {
            tx.commit().await?;
            return Ok((before, true));
        }

        let after = tx
            .stage_event_transition(&scope, &before, operation, now)
            .await?;
        let revision = after.revision;
        let detail = match operation {
            EventOperation::Acknowledge => AuditDetail::EventAcknowledged { event_id, revision },
            EventOperation::Resolve(_) => AuditDetail::EventResolved { event_id, revision },
        };
        tx.append_audit(AuditRecord {
            workspace_id: Some(workspace_id),
            actor_user_id: Some(scope.user_id),
            session_id: Some(principal.session_id()),
            client_type: principal.client_type(),
            correlation_id,
            detail,
        })
        .await
        .map_err(|_| ApplicationError::AuditUnavailable)?;
        tx.commit().await?;
        Ok((after, false))
    }
}
