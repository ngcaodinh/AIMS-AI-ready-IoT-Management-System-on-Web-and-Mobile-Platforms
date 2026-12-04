//! Preference chính chủ: authorization và CAS/audit cùng transaction, không cần workspace selector.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use chrono::{DateTime, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    identity::{AuditRecord, SessionProof},
    preferences::{
        DisplayTimezone, PreferenceFailure, PreferenceSnapshot, WorkspacePushPreference,
        WorkspacePushPreferencePatch,
    },
};
use std::future::Future;
use uuid::Uuid;

pub trait PreferenceTransaction: IdentityTransaction {
    /// Khóa preference sau current User; thiếu row trả UTC/1 mà không INSERT khi GET.
    fn lock_preferences(
        &mut self,
        user_id: Uuid,
    ) -> impl Future<Output = Result<PreferenceSnapshot, ApplicationError>> + Send;
    /// Lấy clock mới sau preference lock để session hết hạn trong lúc chờ không được admit.
    fn preferences_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;
    /// Tra exact timezone trong catalog engine bằng parameter binding, không parse SQL time expression.
    fn preference_timezone_exists(
        &mut self,
        timezone: &str,
    ) -> impl Future<Output = Result<bool, ApplicationError>> + Send;
    /// Materialize UTC/1 nếu thiếu rồi CAS snapshot mới; caller rollback khi audit lỗi.
    fn save_preferences(
        &mut self,
        before: &PreferenceSnapshot,
        after: &PreferenceSnapshot,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

pub trait WorkspacePushPreferenceTransaction: PreferenceTransaction + WorkspaceTransaction {
    /// Đọc hàng preference của đúng khóa tenant/thành viên sau khi authorize và khóa membership.
    fn lock_workspace_push_preference(
        &mut self,
        workspace_id: Uuid,
        user_id: Uuid,
    ) -> impl Future<Output = Result<WorkspacePushPreference, ApplicationError>> + Send;

    /// Ghi CAS cho đúng khóa dưới fence hiện hành; revision 0 ánh xạ vào INSERT lần đầu.
    fn save_workspace_push_preference(
        &mut self,
        workspace_id: Uuid,
        user_id: Uuid,
        expected_revision: i64,
        next: &WorkspacePushPreference,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: WorkspacePushPreferenceTransaction,
{
    /**
     * Đọc hoặc đổi preference chính chủ trong cùng fence phiên và membership.
     * Input
     * Param: proof — bằng chứng phiên đã qua bảo vệ transport.
     * Param: workspace_id — tenant do client chọn, vẫn phải có membership ACTIVE.
     * Param: mutation — patch, revision và mã liên kết audit; None chỉ đọc.
     * Output: snapshot sau commit; GET hàng thiếu chỉ trả trạng thái ảo.
     * Errors: mất quyền, revision cũ, lỗi storage/audit hoặc commit chưa rõ.
     */
    pub async fn workspace_push_preference(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        mutation: Option<(&WorkspacePushPreferencePatch, i64, Uuid)>,
    ) -> Result<WorkspacePushPreference, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let user_id = principal.user_id();
        let workspace = transaction.lock_workspace(workspace_id, user_id).await?;
        workspace.authorize(&principal, false)?;
        let before = transaction
            .lock_workspace_push_preference(workspace_id, user_id)
            .await?;
        let now = transaction.preferences_now().await?;
        // Sau mọi lock wait, kiểm lại expiry trước CAS để phiên đã hết hạn không ghi được.
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let Some((patch, expected_revision, correlation_id)) = mutation else {
            transaction.commit().await?;
            return Ok(before);
        };
        if expected_revision != before.revision {
            return Err(ApplicationError::PreferenceRevisionConflict {
                current_revision: before.revision,
            });
        }
        let next = WorkspacePushPreference {
            push_enabled: patch.push_enabled.unwrap_or(before.push_enabled),
            min_severity: patch.min_severity.unwrap_or(before.min_severity),
            revision: before
                .revision
                .checked_add(1)
                .ok_or(ApplicationError::Unavailable)?,
            effective_at: Some(now),
        };
        transaction
            .save_workspace_push_preference(workspace_id, user_id, before.revision, &next)
            .await?;
        transaction
            .append_audit(AuditRecord {
                workspace_id: Some(workspace_id),
                actor_user_id: Some(user_id),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::WorkspacePushPreferenceChanged {
                    user_id,
                    revision_before: before.revision,
                    revision_after: next.revision,
                    push_enabled_changed: next.push_enabled != before.push_enabled,
                    min_severity_changed: next.min_severity != before.min_severity,
                },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await
            .map_err(|_| ApplicationError::AuditUnavailable)?;
        transaction.commit().await?;
        Ok(next)
    }
}

impl From<PreferenceFailure> for ApplicationError {
    /// Giữ lỗi CAS riêng với lỗi miền counter để transport không biến overflow thành thành công.
    fn from(failure: PreferenceFailure) -> Self {
        match failure {
            PreferenceFailure::StaleRevision => Self::StaleRevision,
            PreferenceFailure::RevisionExhausted => Self::Unavailable,
        }
    }
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: PreferenceTransaction,
{
    /**
     * Đọc preference của principal hiện hành, bao gồm default legacy không ghi ngầm khi GET.
     * Input
     * Param: proof — full session/context chính chủ, không nhận target userId để tránh account override.
     * Output: snapshot chỉ timezone/revision/identity sau read commit.
     * # Errors
     * Invalid/limited/expired/context mismatch hoặc storage/commit chưa rõ, không cấp quyền Admin global.
     */
    pub async fn get_preferences(
        &self,
        proof: &SessionProof,
    ) -> Result<PreferenceSnapshot, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let snapshot = transaction.lock_preferences(principal.user_id()).await?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        if snapshot.user_id != principal.user_id() {
            return Err(ApplicationError::Unavailable);
        }
        transaction.commit().await?;
        Ok(snapshot)
    }

    /**
     * Đổi timezone hiển thị bằng CAS chính chủ và required audit, không reschedule rule hoặc sửa instant.
     * Input
     * Param: proof — full session/context chính chủ được kiểm lại sau lock wait.
     * Param: timezone — exact name có shape hợp lệ, còn phải tra catalog qua port.
     * Param: `expected_revision` — If-Match preference đã đọc, không phải user/session revision.
     * Param: `correlation_id` — UUID audit liên kết, không raw timezone hoặc hồ sơ.
     * Output: snapshot mới sau commit; revision tăng kể cả cùng giá trị.
     * # Errors
     * Invalid timezone, stale CAS, current authority hoặc storage/unknown commit; lỗi audit rollback cả materialization.
     */
    pub async fn update_preferences(
        &self,
        proof: &SessionProof,
        timezone: &DisplayTimezone,
        expected_revision: i64,
        correlation_id: Uuid,
    ) -> Result<PreferenceSnapshot, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let before = transaction.lock_preferences(principal.user_id()).await?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        if before.user_id != principal.user_id() {
            return Err(ApplicationError::Unavailable);
        }
        if !timezone.is_supported()
            || !transaction
                .preference_timezone_exists(timezone.as_str())
                .await?
        {
            return Err(ApplicationError::TimezoneInvalid);
        }
        let after =
            before
                .change(timezone, expected_revision)
                .map_err(|failure| match failure {
                    PreferenceFailure::StaleRevision => {
                        ApplicationError::PreferenceRevisionConflict {
                            current_revision: before.revision,
                        }
                    }
                    other => other.into(),
                })?;
        transaction.save_preferences(&before, &after, now).await?;
        transaction
            .append_audit(AuditRecord {
                workspace_id: None,
                actor_user_id: Some(principal.user_id()),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::PreferencesChanged {
                    user_id: principal.user_id(),
                    revision_before: before.revision,
                    revision_after: after.revision,
                    timezone_changed: before.display_timezone != after.display_timezone,
                },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await
            .map_err(|_| ApplicationError::AuditUnavailable)?;
        transaction.commit().await?;
        Ok(after)
    }
}
