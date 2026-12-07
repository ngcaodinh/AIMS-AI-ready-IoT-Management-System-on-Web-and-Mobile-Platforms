//! FEAT-TN-035: quyền rule owner hiện hành và một snapshot đã commit cho mỗi lần đọc.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use chrono::{DateTime, TimeDelta, Utc};
use iot_domain::{identity::SessionProof, workspace::WorkspaceAdmission};
use std::future::Future;
use uuid::Uuid;

/// Thời gian giữ lịch sử tính từ mốc tạo decision, theo FEAT035.
pub const EXECUTION_RETENTION: TimeDelta = TimeDelta::days(30);

pub struct HistoryQuery {
    pub from: DateTime<Utc>,
    pub to: DateTime<Utc>,
    pub status: Option<ExecutionStatus>,
    pub before: Option<(DateTime<Utc>, Uuid)>,
    /// Gồm thêm một hàng để xác định trang kế tiếp.
    pub fetch_limit: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExecutionStatus {
    Evaluating,
    Running,
    Waiting,
    NoMatch,
    Skipped,
    Succeeded,
    Partial,
    Failed,
    NeedsAttention,
    Cancelled,
}

impl ExecutionStatus {
    /// Trả mã lưu trữ cố định cho trạng thái history, dùng làm giá trị bind trong truy vấn.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Evaluating => "EVALUATING",
            Self::Running => "RUNNING",
            Self::Waiting => "WAITING",
            Self::NoMatch => "NO_MATCH",
            Self::Skipped => "SKIPPED",
            Self::Succeeded => "SUCCEEDED",
            Self::Partial => "PARTIAL",
            Self::Failed => "FAILED",
            Self::NeedsAttention => "NEEDS_ATTENTION",
            Self::Cancelled => "CANCELLED",
        }
    }
}

/// Payload projection do adapter sở hữu; port không trả row hoặc kiểu của SQLx.
pub struct HistoryRow<P> {
    pub execution_id: Uuid,
    pub created_at: DateTime<Utc>,
    pub payload: P,
}

pub trait RuleHistoryTransaction: WorkspaceTransaction {
    type Projection: Send;

    /// Khóa rule chính chủ trước khi xử lý cursor; rule archived vẫn đọc được lịch sử đã ghi.
    fn lock_history_rule(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;

    /// Đọc đồng hồ server sau khi đã giữ fence quyền, dùng chung cho range và cutoff.
    fn history_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Lấy trang keyset theo workspace/rule/owner và cutoff đã kiểm trong cùng transaction.
    fn list_execution_history(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
        cutoff: DateTime<Utc>,
        query: HistoryQuery,
    ) -> impl Future<Output = Result<Vec<HistoryRow<Self::Projection>>, ApplicationError>> + Send;

    /// Lấy snapshot execution, version và timeline đã commit dưới một snapshot câu lệnh.
    fn execution_history_detail(
        &mut self,
        scope: &WorkspaceAdmission,
        execution_id: Uuid,
        cutoff: DateTime<Utc>,
    ) -> impl Future<Output = Result<Self::Projection, ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: RuleHistoryTransaction,
{
    /**
     * Đọc trang history sau khi xác thực phiên và khóa workspace/membership/rule chính chủ.
     * Input: proof xác thực phiên; workspace_id và rule_id chỉ định scope; prepare_query kiểm cursor
     * và chuẩn hóa filter theo scope/giờ DB đã kiểm, trả metadata ký trang kế tiếp.
     * Output: request lỗi hoặc trang đã commit kèm metadata, không giữ khóa qua các trang.
     */
    pub async fn rule_execution_history<M, E>(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        rule_id: Uuid,
        prepare_query: impl FnOnce(&WorkspaceAdmission, DateTime<Utc>) -> Result<(HistoryQuery, M), E>
        + Send,
    ) -> Result<
        (
            Vec<HistoryRow<<S::Transaction as RuleHistoryTransaction>::Projection>>,
            M,
        ),
        E,
    >
    where
        E: From<ApplicationError>,
        M: Send,
    {
        let mut tx = self.store.begin().await?;
        let locked = tx.lock_session(proof).await?;
        let principal = locked
            .session
            .authorize(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_workspace(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)
            .map_err(ApplicationError::from)?;
        tx.lock_history_rule(&scope, rule_id).await?;
        let now = tx.history_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        let (query, metadata) = prepare_query(&scope, now)?;
        let rows = tx
            .list_execution_history(&scope, rule_id, now - EXECUTION_RETENTION, query)
            .await?;
        tx.commit().await?;
        Ok((rows, metadata))
    }

    /**
     * Đọc chi tiết một execution thuộc rule chính chủ trong retention của workspace active.
     * Input: proof là phiên; workspace_id và execution_id là locator chưa tin cậy.
     * Output: projection đã commit hoặc cùng lỗi not found cho ID sai scope, hết hạn và thiếu.
     */
    pub async fn rule_execution_detail(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        execution_id: Uuid,
    ) -> Result<<S::Transaction as RuleHistoryTransaction>::Projection, ApplicationError> {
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
        let now = tx.history_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let detail = tx
            .execution_history_detail(&scope, execution_id, now - EXECUTION_RETENTION)
            .await?;
        tx.commit().await?;
        Ok(detail)
    }
}
