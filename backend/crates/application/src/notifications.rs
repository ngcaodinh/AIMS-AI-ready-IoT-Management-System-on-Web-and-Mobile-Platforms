//! Đọc hiện trạng hoặc đánh dấu mục inbox đã được commit; không tạo Event hoặc fanout.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
    preferences::PreferenceTransaction,
};
use chrono::{DateTime, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    identity::{AuditRecord, SessionProof},
    workspace::WorkspaceAdmission,
};
use serde_json::{Value, json};
use std::future::Future;
use uuid::Uuid;

/// Projection của một mục inbox, chỉ tiết lộ sau khi áp current recipient và target policy.
pub struct NotificationSnapshot {
    pub id: Uuid,
    pub event_id: Option<Uuid>,
    pub text: String,
    pub target: NotificationTarget,
    pub created_at: DateTime<Utc>,
    pub read_at: Option<DateTime<Utc>>,
}

/// Target do server lưu, không nhận URI/ID đích từ payload ngoài.
pub enum NotificationTarget {
    Event(Uuid),
    Device(Uuid),
    Execution(Uuid),
    PushTest(Uuid),
}

impl NotificationSnapshot {
    /// Chỉ readAt thay đổi trong projection này; lặp lại cùng read giữ nguyên revision 2.
    #[must_use]
    pub const fn revision(&self) -> i64 {
        if self.read_at.is_some() { 2 } else { 1 }
    }

    /// Chiếu cùng NotificationDTO cho detail, read và list sau khi caller đã áp recipient scope.
    #[must_use]
    pub fn wire(&self, workspace_id: Uuid, recipient: Uuid) -> Value {
        let (kind, route, target) = match self.target {
            NotificationTarget::Event(id) => ("EVENT", "EVENT", id),
            NotificationTarget::Device(id) => ("EVENT", "DEVICE", id),
            NotificationTarget::Execution(id) => ("EVENT", "EXECUTION", id),
            NotificationTarget::PushTest(id) => ("PUSH_TEST", "NOTIFICATION", id),
        };
        json!({
            "schemaVersion":1,"kind":kind,"workspaceId":workspace_id,
            "notificationId":self.id,"eventId":self.event_id,"recipientId":recipient,
            "text":self.text,"target":{"type":route,"id":target},
            "createdAt":self.created_at,"readAt":self.read_at,
            "revision":self.revision(),"updatedAt":self.read_at.unwrap_or(self.created_at)
        })
    }
}

pub trait NotificationTransaction: PreferenceTransaction + WorkspaceTransaction {
    /// Lấy mục chính chủ và giữ scope của source/target trong cùng transaction khóa membership.
    fn lock_notification(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> impl Future<Output = Result<NotificationSnapshot, ApplicationError>> + Send;
    /// Ghi transition read độc lập Event và lưu intent realtime riêng cho recipient.
    fn record_notification_read(
        &mut self,
        scope: &WorkspaceAdmission,
        notification: &NotificationSnapshot,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: NotificationTransaction,
{
    /**
     * Đọc/đánh dấu một mục inbox đã commit sau auth hiện hành và current target authorization.
     * Input: proof là phiên; workspace_id/id chỉ là locator; read_correlation kích hoạt explicit read.
     * Output: snapshot và recipient đã xác thực. Foreign Admin nhận cùng lỗi như ID không tồn tại.
     */
    pub async fn notification(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        id: Uuid,
        read_correlation: Option<Uuid>,
    ) -> Result<(Uuid, NotificationSnapshot), ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let user_id = principal.user_id();
        let scope = transaction
            .lock_workspace(workspace_id, user_id)
            .await?
            .authorize(&principal, false)?;
        let mut snapshot = transaction.lock_notification(&scope, id).await?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        if let Some(correlation_id) = read_correlation.filter(|_| snapshot.read_at.is_none()) {
            transaction
                .record_notification_read(&scope, &snapshot, now)
                .await?;
            transaction
                .append_audit(AuditRecord {
                    workspace_id: Some(workspace_id),
                    actor_user_id: Some(user_id),
                    session_id: Some(principal.session_id()),
                    client_type: principal.client_type(),
                    correlation_id,
                    detail: AuditDetail::NotificationRead {
                        notification_id: id,
                    },
                })
                .await
                .map_err(|_| ApplicationError::AuditUnavailable)?;
            snapshot.read_at = Some(now);
        }
        transaction.commit().await?;
        Ok((user_id, snapshot))
    }
}
