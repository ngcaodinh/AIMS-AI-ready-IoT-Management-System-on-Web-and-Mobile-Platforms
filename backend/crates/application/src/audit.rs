//! Use case audit yêu cầu current Admin, không dùng resource snapshot hoặc picker cũ làm quyền.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{
        AuditReadTransaction, IdentitySecurity, IdentityStore, IdentityTransaction,
        WorkspaceTransaction,
    },
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{
    audit::{AuditCursor, AuditEntry, AuditReadWindow},
    identity::SessionProof,
    workspace::WorkspaceAdmission,
};
use uuid::Uuid;

/// Bộ lọc exact-match của audit workspace, không mang raw SQL hoặc lookup quyền resource.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AuditFilters<'a> {
    pub actor_id: Option<Uuid>,
    pub action: Option<&'a str>,
    pub resource_type: Option<&'a str>,
    pub resource_id: Option<Uuid>,
    pub correlation_id: Option<Uuid>,
}

/// Cận request UTC; page sau phải chuyển lại from/to đã resolve từ cursor đã xác minh.
pub struct AuditRange {
    pub from: Option<DateTime<Utc>>,
    pub to: Option<DateTime<Utc>>,
}

pub struct AuditPageRequest<'a> {
    pub range: AuditRange,
    pub filters: AuditFilters<'a>,
    pub limit: u8,
}

pub struct AuditContinuation {
    pub window: AuditReadWindow,
    pub before: AuditCursor,
}

pub struct AuditPage {
    pub entries: Vec<AuditEntry>,
    pub next: Option<AuditContinuation>,
    pub scope: WorkspaceAdmission,
    pub checked_at: DateTime<Utc>,
}

#[derive(Debug)]
pub enum AuditPageError {
    Application(ApplicationError),
    InvalidCursor,
}

impl From<ApplicationError> for AuditPageError {
    /// Giữ lỗi IAM/storage phân biệt khỏi cursor không hợp lệ cho adapter xử lý đúng precedence.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: AuditReadTransaction,
{
    /// Giữ User/Session rồi Workspace/Membership, kiểm lại expiry sau khi lấy đồng hồ DB.
    async fn authorize_audit_read(
        transaction: &mut S::Transaction,
        proof: &SessionProof,
        workspace_id: Uuid,
    ) -> Result<(WorkspaceAdmission, DateTime<Utc>), ApplicationError> {
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let scope = transaction
            .lock_workspace(workspace_id, principal.user_id())
            .await?
            .authorize_audit(&principal)?;
        let now = transaction.audit_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        Ok((scope, now))
    }

    /**
     * Đọc một page audit, chỉ cho transport verify/giải mã cursor sau current Admin fence.
     * Input
     * Param: proof — phiên hiện hành; workspace_id là selector phải authorize lại.
     * Param: request — filters exact và cận UTC đã parse từ request.
     * Param: decode — xác minh cursor theo scope, filters và clock hiện hành; trả khoảng đã đóng.
     * Output: allowlist rows, continuation nếu còn hàng, scope/clock để ký token.
     * # Errors
     * IAM/storage, cận không hợp lệ hoặc cursor không khớp cận request.
     */
    pub async fn list_audit_page<'filters>(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        request: AuditPageRequest<'filters>,
        decode: impl FnOnce(
            &WorkspaceAdmission,
            DateTime<Utc>,
            AuditFilters<'filters>,
        ) -> Result<Option<AuditContinuation>, AuditPageError>
        + Send,
    ) -> Result<AuditPage, AuditPageError> {
        if !(1..=100).contains(&request.limit) {
            return Err(ApplicationError::InvalidInput.into());
        }
        let mut tx = self.store.begin().await?;
        let (scope, now) = Self::authorize_audit_read(&mut tx, proof, workspace_id).await?;
        let continuation = decode(&scope, now, request.filters)?;
        let window = if let Some(continuation) = &continuation {
            let window = continuation.window;
            if request.range.from.is_some_and(|from| from != window.from)
                || request.range.to.is_some_and(|to| to != window.to)
            {
                return Err(AuditPageError::InvalidCursor);
            }
            window
        } else {
            AuditReadWindow::resolve(request.range.from, request.range.to, now)
                .map_err(|_| ApplicationError::InvalidInput)?
        };
        let mut entries = tx
            .list_audit(
                scope.workspace_id,
                now - TimeDelta::days(30),
                Some(window),
                request.filters,
                continuation
                    .as_ref()
                    .map(|continuation| &continuation.before),
                i64::from(request.limit) + 1,
            )
            .await?;
        let next = if entries.len() > usize::from(request.limit) {
            entries.truncate(usize::from(request.limit));
            entries.last().map(|last| AuditContinuation {
                window,
                before: AuditCursor {
                    created_at: last.created_at,
                    audit_event_id: last.audit_event_id,
                },
            })
        } else {
            None
        };
        tx.commit().await?;
        Ok(AuditPage {
            entries,
            next,
            scope,
            checked_at: now,
        })
    }

    /**
     * Đọc lịch sử tenant khi principal vẫn là Admin hiện hành, với cutoff30 ngày không chờ purge.
     * Input
     * Param: proof — credential/context phải qua current session policy.
     * Param: `workspace_id` — selector chưa tin cậy, phải có ACTIVE ADMIN membership/current grant.
     * Param: before — tuple cuối trang trước; HTTP adapter phải xác minh chữ ký và scope cursor.
     * Param: limit — số hàng1–100, không cho unlimited hoặc đọc global auth audit.
     * Output: projection audit allowlist thuộc đúng tenant, không chứa diff/raw payload.
     * # Errors
     * Validation, session/context/limited failure, forbidden hoặc storage error đã lọc.
     */
    pub async fn list_audit(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        before: Option<&AuditCursor>,
        limit: i64,
    ) -> Result<Vec<AuditEntry>, ApplicationError> {
        self.read_audit(
            proof,
            workspace_id,
            None,
            AuditFilters::default(),
            before,
            limit,
        )
        .await
        .map(|(_, rows)| rows)
    }

    /**
     * Dùng cùng authorization cho audit có bộ lọc và đóng from/to ở clock server hiện hành.
     * Input
     * Param: proof — credential/context đã parse, phải authorize lại.
     * Param: workspace_id — tenant chỉ tin sau check current Admin.
     * Param: range — cận UTC tùy chọn, chuẩn hóa [from,to) tối đa 30 ngày.
     * Param: filters — giá trị exact match, không thay scope.
     * Param: before — keyset từ adapter đã xác minh signature/scope/filters khi có.
     * Param: limit — số hàng từ 1 đến 100.
     * Output: khoảng đã đóng để reuse cho page sau và allowlist rows theo createdAt DESC.
     * # Errors
     * Cận không hợp lệ, mất quyền hoặc lỗi lưu trữ.
     */
    pub async fn list_audit_filtered(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        range: AuditRange,
        filters: AuditFilters<'_>,
        before: Option<&AuditCursor>,
        limit: i64,
    ) -> Result<(AuditReadWindow, Vec<AuditEntry>), ApplicationError> {
        let (window, rows) = self
            .read_audit(proof, workspace_id, Some(range), filters, before, limit)
            .await?;
        Ok((window.ok_or(ApplicationError::Unavailable)?, rows))
    }

    /// Giữ một đường authorize/cutoff cho cả caller cũ và mới, không commit trước khi đọc xong.
    async fn read_audit(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        range: Option<AuditRange>,
        filters: AuditFilters<'_>,
        before: Option<&AuditCursor>,
        limit: i64,
    ) -> Result<(Option<AuditReadWindow>, Vec<AuditEntry>), ApplicationError> {
        if !(1..=100).contains(&limit) {
            return Err(ApplicationError::InvalidInput);
        }
        let mut transaction = self.store.begin().await?;
        let (scope, now) =
            Self::authorize_audit_read(&mut transaction, proof, workspace_id).await?;
        let window = range
            .map(|range| AuditReadWindow::resolve(range.from, range.to, now))
            .transpose()
            .map_err(|_| ApplicationError::InvalidInput)?;
        // Logical retention áp trong read dù purge chậm; scope/cutoff/cursor đều được adapter bind.
        let entries = transaction
            .list_audit(
                scope.workspace_id,
                now - TimeDelta::days(30),
                window,
                filters,
                before,
                limit,
            )
            .await?;
        transaction.commit().await?;
        Ok((window, entries))
    }
}
