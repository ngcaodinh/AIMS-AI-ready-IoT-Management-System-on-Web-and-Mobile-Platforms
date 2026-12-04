//! Admission PUSH_TEST chính chủ, một target, cap toàn account và replay có scope.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
    preferences::{PreferenceTransaction, WorkspacePushPreferenceTransaction},
    push_installations::{
        InstallationSelector, PushInstallationTransaction, PushPermission, StoredInstallation,
    },
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    idempotency::IdempotencyKey,
    identity::{AuditRecord, ClientType, SessionProof},
    workspace::WorkspaceAdmission,
};
use std::future::Future;
use uuid::Uuid;

/// Phân biệt lookup namespace từ endpoint route khác, dù client gửi cùng key.
pub const PUSH_TEST_ROUTE: &str = "PUSH_TEST_ADMIT_V1";

/// Receipt bền vững của chính request đã commit; không chứa token, permission, profile hay provider status.
pub struct PushTestReceipt {
    pub notification_id: Uuid,
    pub request_digest: [u8; 32],
}

/// Dữ liệu đã authorize cho một write atomic gồm đúng một Notification và một delivery.
pub struct PushTestAdmission<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub session_id: Uuid,
    pub installation: &'a StoredInstallation,
    pub key_digest: [u8; 32],
    pub receipt: PushTestReceipt,
    pub admitted_at: DateTime<Utc>,
}

pub trait PushTestTransaction:
    PushInstallationTransaction + WorkspacePushPreferenceTransaction
{
    /// Đọc receipt 24h bằng khóa actor/workspace/route, không dùng session validation cache.
    fn push_test_receipt(
        &mut self,
        scope: &WorkspaceAdmission,
        key_digest: &[u8; 32],
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<Option<PushTestReceipt>, ApplicationError>> + Send;
    /// Đọc lần admit mới nhất của account qua workspace; cap không reset khi user đổi workspace.
    fn last_push_test(
        &mut self,
        user_id: Uuid,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<Option<DateTime<Utc>>, ApplicationError>> + Send;
    /// Ghi test Notification, delivery duy nhất, receipt và outbox cùng transaction.
    fn insert_push_test(
        &mut self,
        admission: &PushTestAdmission<'_>,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: PushTestTransaction,
{
    /**
     * Nhận test cho Android binding hiện hành, áp replay trước cap và không tạo Event giả.
     * Input: proof phiên, workspace đã chọn, client_installation_id, key cố định và correlation audit.
     * Output: notification ID sau commit hoặc replay chính same actor/scope/body còn quyền.
     * Errors: thiếu binding, quyền OS/server, cap toàn account, mismatch key hoặc storage chưa rõ.
     */
    pub async fn admit_push_test(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        client_installation_id: Uuid,
        key: &IdempotencyKey,
        correlation_id: Uuid,
    ) -> Result<Uuid, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        if principal.client_type() != ClientType::Android {
            return Err(ApplicationError::Forbidden);
        }
        let scope = transaction
            .lock_workspace(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let installation = transaction
            .lock_installation(InstallationSelector::Client(client_installation_id))
            .await?
            .filter(|record| record.binding == Some((principal.user_id(), principal.session_id())))
            .ok_or(ApplicationError::ResourceNotFound)?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let key_digest = self.security.request_digest(key.expose().as_bytes());
        let request_digest = self
            .security
            .request_digest(client_installation_id.as_bytes());
        if let Some(receipt) = transaction
            .push_test_receipt(&scope, &key_digest, now)
            .await?
        {
            if receipt.request_digest != request_digest {
                return Err(ApplicationError::IdempotencyConflict);
            }
            transaction.commit().await?;
            return Ok(receipt.notification_id);
        }
        if installation.status.permission != PushPermission::Granted {
            return Err(ApplicationError::PushPermissionRequired);
        }
        if !installation.status.enabled
            || installation.token_invalidated
            || installation.token_digest.is_none()
        {
            return Err(ApplicationError::PushInstallationDisabled);
        }
        if !transaction
            .lock_workspace_push_preference(workspace_id, principal.user_id())
            .await?
            .push_enabled
        {
            return Err(ApplicationError::PushPreferenceDisabled);
        }
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        // User fence serialize cap cả khi hai session chọn workspace khác nhau.
        if let Some(last) = transaction.last_push_test(principal.user_id(), now).await? {
            let wait = (last + TimeDelta::seconds(60)).signed_duration_since(now);
            if wait > TimeDelta::zero() {
                return Err(ApplicationError::RateLimited {
                    retry_after_seconds: (wait.num_microseconds().unwrap_or(60_000_000) + 999_999)
                        / 1_000_000,
                });
            }
        }
        let notification_id = Uuid::new_v4();
        transaction
            .insert_push_test(&PushTestAdmission {
                scope: &scope,
                session_id: principal.session_id(),
                installation: &installation,
                key_digest,
                receipt: PushTestReceipt {
                    notification_id,
                    request_digest,
                },
                admitted_at: now,
            })
            .await?;
        transaction
            .append_audit(AuditRecord {
                workspace_id: Some(workspace_id),
                actor_user_id: Some(principal.user_id()),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::PushTestAdmitted { notification_id },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await
            .map_err(|_| ApplicationError::AuditUnavailable)?;
        transaction.commit().await?;
        Ok(notification_id)
    }
}
