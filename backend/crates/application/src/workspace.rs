//! Workspace use case giữ session authorization và mutation trong cùng unit of work.

use crate::{
    auth_read::{AuthReadTransaction, WorkspaceDetail},
    error::ApplicationError,
    identity::IdentityService,
    ports::{
        IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceCreationClaim,
        WorkspaceCreationTransaction, WorkspaceTransaction,
    },
};
use iot_domain::audit_write::AuditDetail;
use iot_domain::{
    idempotency::{IdempotencyKey, workspace_request_bytes},
    identity::{AccessFailure, AuditRecord, SessionProof},
    workspace::{WorkspaceAdmission, WorkspaceDraft, WorkspaceRole, WorkspaceSummary},
};
use uuid::Uuid;

/// Kết quả create giữ ID tương thích và detail nguyên bản để replay đúng admission response.
pub struct WorkspaceCreationResponse {
    pub workspace_id: Uuid,
    pub original_detail: Option<WorkspaceDetail>,
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: WorkspaceTransaction,
{
    /// API tương thích cho probe và caller chỉ cần workspace ID.
    pub async fn create_workspace(
        &self,
        proof: &SessionProof,
        name: &str,
        description: Option<&str>,
        timezone: &str,
        key: &IdempotencyKey,
        correlation_id: Uuid,
    ) -> Result<Uuid, ApplicationError>
    where
        S::Transaction: WorkspaceCreationTransaction + AuthReadTransaction,
    {
        self.create_workspace_with_response_snapshot(
            proof,
            name,
            description,
            timezone,
            key,
            correlation_id,
        )
        .await
        .map(|created| created.workspace_id)
        .map_err(|error| match error {
            ApplicationError::AuthContextMismatch => ApplicationError::Conflict,
            other => other,
        })
    }

    /**
     * Tạo aggregate workspace với Admin/grant và audit cùng commit; role không lấy từ request.
     * Input
     * Param: proof — session hiện hành cần resolver và domain policy kiểm lại.
     * Param: name — tên workspace được chuẩn hóa NFC và trim trước khi kiểm giới hạn 1–100 code point.
     * Param: description — mô tả tùy chọn tối đa 500 code point; chuỗi rỗng và trường vắng cùng thành None.
     * Param: timezone — tên timezone cần catalog adapter kiểm tồn tại.
     * Param: key — intent key ổn định của client, chỉ digest vào receipt; retry phải dùng lại cùng key/body.
     * Param: `correlation_id` — định danh audit không secret.
     * Output: ID và snapshot nguyên bản sau commit; receipt cũ chỉ có ID trả snapshot None
     * để HTTP trả lỗi phục hồi sau khi kiểm quyền đọc hiện tại.
     * # Errors
     * Trả lỗi từ chối hoặc lỗi đã mô tả ở trên; không chứa dữ liệu nhạy cảm.
     */
    pub async fn create_workspace_with_response_snapshot(
        &self,
        proof: &SessionProof,
        name: &str,
        description: Option<&str>,
        timezone: &str,
        key: &IdempotencyKey,
        correlation_id: Uuid,
    ) -> Result<WorkspaceCreationResponse, ApplicationError>
    where
        S::Transaction: WorkspaceCreationTransaction + AuthReadTransaction,
    {
        let draft = WorkspaceDraft::new(name, description, timezone)
            .ok_or(ApplicationError::InvalidInput)?;
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal = locked
            .session
            .authorize(&locked.account, proof, locked.observed_at, false)
            .map_err(|failure| match failure {
                AccessFailure::ContextMismatch => ApplicationError::AuthContextMismatch,
                other => other.into(),
            })?;
        let key_digest = self.security.token_digest(key.expose());
        let request_digest = self.security.request_digest(&workspace_request_bytes(
            &draft.name,
            draft.description.as_deref(),
            &draft.timezone,
        ));
        match transaction
            .reserve_workspace_creation(
                principal.user_id(),
                key_digest,
                request_digest,
                locked.observed_at,
            )
            .await?
        {
            WorkspaceCreationClaim::Reserved => {}
            WorkspaceCreationClaim::Existing {
                request_digest: stored,
                workspace_id,
                original_detail,
            } => {
                if stored != request_digest {
                    return Err(ApplicationError::IdempotencyConflict);
                }
                let workspace_id = workspace_id.ok_or(ApplicationError::IdempotencyConflict)?;
                // Cached result không vượt current auth: tenant suspended hoặc membership mất quyền phải bị chặn.
                transaction
                    .lock_workspace(workspace_id, principal.user_id())
                    .await?
                    .authorize(&principal, false)?;
                if original_detail.as_ref().is_some_and(|detail| {
                    detail.summary.workspace_id != workspace_id
                        || detail.creator_id != principal.user_id()
                        || detail.summary.role != WorkspaceRole::Admin
                        || detail.summary.revision != 1
                        || detail.authorization_version != 1
                        || detail.membership_revision != 1
                        || detail.membership_authorization_version != 1
                        || detail.archived_at.is_some()
                }) {
                    return Err(ApplicationError::Unavailable);
                }
                transaction.commit().await?;
                return Ok(WorkspaceCreationResponse {
                    workspace_id,
                    original_detail,
                });
            }
        }
        if !transaction.timezone_exists(&draft.timezone).await? {
            return Err(ApplicationError::InvalidInput);
        }
        let workspace_id = Uuid::new_v4();
        transaction
            .insert_workspace(workspace_id, principal.user_id(), &draft)
            .await?;
        transaction
            .append_audit(AuditRecord {
                workspace_id: Some(workspace_id),
                actor_user_id: Some(principal.user_id()),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::WorkspaceCreated { workspace_id },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await?;
        let original_detail = transaction
            .read_workspace_detail(workspace_id, principal.user_id())
            .await?;
        transaction
            .complete_workspace_creation(
                principal.user_id(),
                key_digest,
                workspace_id,
                &original_detail,
            )
            .await?;
        transaction.commit().await?;
        Ok(WorkspaceCreationResponse {
            workspace_id,
            original_detail: Some(original_detail),
        })
    }

    /**
     * Picker đọc theo current session/membership, không tự mở scope hoặc trả dữ liệu tenant khác.
     * Input
     * Param: proof — full session đã chọn context; limited bị domain từ chối.
     * Param: after — identity cuối trang; HTTP adapter phải ký cursor trước khi phát cho client.
     * Param: limit — số hàng1–100, không cho unlimited.
     * Output: summary theo UUID; quyền phải kiểm lại trong request tiếp theo.
     * # Errors
     * Trả lỗi từ chối hoặc lỗi đã mô tả ở trên; không chứa dữ liệu nhạy cảm.
     */
    pub async fn list_workspaces(
        &self,
        proof: &SessionProof,
        after: Option<Uuid>,
        limit: i64,
    ) -> Result<Vec<WorkspaceSummary>, ApplicationError> {
        if !(1..=100).contains(&limit) {
            return Err(ApplicationError::InvalidInput);
        }
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let summaries = transaction
            .list_workspaces(principal.user_id(), after, limit)
            .await?;
        transaction.commit().await?;
        Ok(summaries)
    }

    /**
     * Kiểm authority hiện hành trong request này; mutation khác phải giữ cùng transaction tới commit.
     * Input
     * Param: proof — credential/context cần resolve lại, không nhận principal do client dựng.
     * Param: `workspace_id` — selector tenant chưa được tin cậy.
     * Param: `require_admin` — use case quyết định có cần Admin, không dựa role request.
     * Output: admission snapshot hoặc forbidden, không là capability cho request tương lai.
     * # Errors
     * Trả lỗi từ chối hoặc lỗi đã mô tả ở trên; không chứa dữ liệu nhạy cảm.
     */
    pub async fn admit_workspace(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        require_admin: bool,
    ) -> Result<WorkspaceAdmission, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let workspace = transaction
            .lock_workspace(workspace_id, principal.user_id())
            .await?;
        let admission = workspace.authorize(&principal, require_admin)?;
        transaction.commit().await?;
        Ok(admission)
    }
}
