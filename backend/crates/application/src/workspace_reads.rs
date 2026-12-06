//! Read-only projection Batch 3; auth được kiểm lại dưới session/workspace/member fences.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
    preferences::PreferenceTransaction,
};
use chrono::{DateTime, Utc};
use iot_domain::{
    identity::SessionProof,
    workspace::{WorkspaceAdmission, WorkspaceRole},
};
use std::future::Future;
use uuid::Uuid;

/// Mỗi projection dùng bảng/allowlist cố định; HTTP không chọn SQL.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WorkspaceProjection {
    Inbox,
    Events,
    PushDeliveries,
    Audit,
}

/// Bộ lọc đã normalize, kèm keyset được adapter xác thực dưới cùng authority epoch.
pub struct ProjectionQuery {
    pub kind: WorkspaceProjection,
    pub from: DateTime<Utc>,
    pub to: DateTime<Utc>,
    pub before: Option<(DateTime<Utc>, Uuid)>,
    pub limit: i64,
    pub status: Option<String>,
    pub actor_id: Option<Uuid>,
    pub action: Option<String>,
    pub resource_type: Option<String>,
    pub resource_id: Option<Uuid>,
    pub correlation_id: Option<Uuid>,
    pub exact_id: Option<Uuid>,
    pub include_rule_audit: bool,
}

/// Một hàng read model đã được allowlist kèm identity dùng tạo cursor tiếp theo.
pub struct ProjectionRow<Payload> {
    pub id: Uuid,
    pub created_at: DateTime<Utc>,
    pub body: Payload,
}

/// Read port độc lập với write producer và network.
pub trait WorkspaceProjectionTransaction: PreferenceTransaction + WorkspaceTransaction {
    /// Payload đã lọc thuộc adapter; application chỉ giữ transaction và quyền đọc.
    type Payload: Send;
    /// Đọc projection theo scope hiện hành và bộ lọc đã chuẩn hóa; không chiếu raw ledger.
    fn read_projection(
        &mut self,
        scope: &WorkspaceAdmission,
        query: &ProjectionQuery,
    ) -> impl Future<Output = Result<Vec<ProjectionRow<Self::Payload>>, ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: WorkspaceProjectionTransaction,
{
    /**
     * Kiểm current ACL trước page, áp fence authority epoch và không mở quyền ghi từ read.
     * Input: proof phiên, expected scope từ preflight/cursor, query với limit/range đã kiểm.
     * Output: hàng đã chiếu đúng workspace; lỗi khi đổi quyền, hết phiên hoặc storage không sẵn sàng.
     */
    pub async fn read_workspace_projection(
        &self,
        proof: &SessionProof,
        expected: &WorkspaceAdmission,
        query: &ProjectionQuery,
    ) -> Result<
        Vec<ProjectionRow<<S::Transaction as WorkspaceProjectionTransaction>::Payload>>,
        ApplicationError,
    > {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let workspace = transaction
            .lock_workspace(expected.workspace_id, principal.user_id())
            .await?;
        let current = if query.kind == WorkspaceProjection::Audit {
            workspace.authorize_audit(&principal)?
        } else {
            workspace.authorize(
                &principal,
                query.kind == WorkspaceProjection::PushDeliveries,
            )?
        };
        if projection_authority(&current) != projection_authority(expected) {
            return Err(ApplicationError::ReadAuthorityChanged);
        }
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let rows = transaction.read_projection(&current, query).await?;
        transaction.commit().await?;
        Ok(rows)
    }

    /// Preflight audit cho current Admin kể cả workspace historical theo 040, không cấp live mutation.
    pub async fn admit_audit_projection(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
    ) -> Result<WorkspaceAdmission, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let scope = transaction
            .lock_workspace(workspace_id, principal.user_id())
            .await?
            .authorize_audit(&principal)?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        transaction.commit().await?;
        Ok(scope)
    }
}

/// Cursor không nhận quyền từ role cache; so sánh toàn bộ identity và phiên bản authority hiện hành.
#[must_use]
pub fn projection_authority(
    scope: &WorkspaceAdmission,
) -> (Uuid, Uuid, WorkspaceRole, i64, i64, i64) {
    (
        scope.user_id,
        scope.workspace_id,
        scope.role,
        scope.grant_generation,
        scope.workspace_authorization_version,
        scope.membership_authorization_version,
    )
}
