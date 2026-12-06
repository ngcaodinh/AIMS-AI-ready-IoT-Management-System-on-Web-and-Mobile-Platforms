//! Biên đọc FEAT029, chỉ cung cấp snapshot đã kiểm quyền cho evaluator thuần.

use chrono::{DateTime, Utc};
use iot_domain::{
    identity::{ActorAccountSnapshot, SessionProof, SessionSnapshot},
    workspace::{WorkspaceAdmission, WorkspaceSnapshot},
};
use std::time::Duration;
use uuid::Uuid;

use crate::{error::ApplicationError, rule_draft::RuleWriteError};

pub enum DryRunSource<D> {
    Draft { definition: D },
    Published { version_id: Uuid },
}

/// LIVE chụp điểm hiện tại; SAMPLES chỉ chụp schema, quyền và guard facts dùng chung.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum DryRunInputMode {
    LiveSnapshot,
    Samples,
}

pub struct DryRunReadRequest<'a, D> {
    pub proof: &'a SessionProof,
    pub workspace_id: Uuid,
    pub rule_id: Uuid,
    pub source: DryRunSource<D>,
    pub mode: DryRunInputMode,
    pub simulated_at: Option<DateTime<Utc>>,
    pub maximum_db_time: Duration,
}

pub struct DryRunSnapshot<F> {
    pub frame: F,
    pub snapshot_at: DateTime<Utc>,
    pub simulated_at: DateTime<Utc>,
    pub source_revision: Option<i64>,
}

pub trait DryRunStore {
    type Transaction: DryRunReadTransaction;

    /// Mở snapshot chỉ đọc trước truy vấn đầu tiên, không cấp port audit hoặc dispatch.
    fn begin_dry_run(
        &self,
        maximum_db_time: Duration,
    ) -> impl Future<Output = Result<Self::Transaction, ApplicationError>> + Send;
}

pub trait DryRunReadTransaction: Send {
    type Definition: Send;
    type Frame: Send;

    /// Đọc account, session và một clock UTC trong cùng snapshot; không đọc verifier.
    fn read_session(
        &mut self,
        proof: &SessionProof,
    ) -> impl Future<
        Output = Result<(ActorAccountSnapshot, SessionSnapshot, DateTime<Utc>), ApplicationError>,
    > + Send;

    /// Đọc workspace và grant hiện hành tại cùng visibility với session và Rule.
    fn read_workspace(
        &mut self,
        workspace_id: Uuid,
        user_id: Uuid,
    ) -> impl Future<Output = Result<WorkspaceSnapshot, ApplicationError>> + Send;

    /// Chỉ trả revision của chính owner, bất kể vai trò Admin của người gọi.
    fn read_owner_revision(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> impl Future<Output = Result<Option<i64>, ApplicationError>> + Send;

    /// Xác minh version/bindings rồi mới đọc input; logical clock không chọn lịch sử trong DB.
    fn read_frame(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
        source: DryRunSource<Self::Definition>,
        mode: DryRunInputMode,
        snapshot_at: DateTime<Utc>,
        simulated_at: DateTime<Utc>,
    ) -> impl Future<Output = Result<Self::Frame, RuleWriteError>> + Send;

    /// Đóng snapshot trước khi evaluator chạy CPU; không có domain mutation để commit.
    fn finish(self) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct DryRunReader<S> {
    store: S,
}

impl<S: DryRunStore> DryRunReader<S> {
    /// Gắn service với duy nhất port snapshot để caller không thể dispatch từ simulation.
    pub const fn new(store: S) -> Self {
        Self { store }
    }

    /**
     * Authorize session, workspace, Rule owner và pin draft trước khi chụp input.
     * Input
     * Param: request — scope, source, chế độ input và logical clock của yêu cầu mô phỏng.
     * Param: precondition — kiểm If-Match của draft sau khi đã chứng minh owner.
     * Output: facts bất biến và hai clock để evaluator dùng sau khi transaction đã đóng.
     * Errors: sai quyền, stale revision, binding sai hoặc storage unavailable; không trả facts một phần.
     */
    pub async fn capture<E: From<RuleWriteError>>(
        &self,
        request: DryRunReadRequest<'_, <S::Transaction as DryRunReadTransaction>::Definition>,
        precondition: impl FnOnce() -> Result<i64, E> + Send,
    ) -> Result<DryRunSnapshot<<S::Transaction as DryRunReadTransaction>::Frame>, E> {
        let mut tx = self
            .store
            .begin_dry_run(request.maximum_db_time)
            .await
            .map_err(RuleWriteError::from)?;
        let (account, session, snapshot_at) = tx
            .read_session(request.proof)
            .await
            .map_err(RuleWriteError::from)?;
        let principal = session
            .authorize_actor(&account, request.proof, snapshot_at, false)
            .map_err(|error| RuleWriteError::from(ApplicationError::from(error)))?;
        let workspace = tx
            .read_workspace(request.workspace_id, principal.user_id())
            .await
            .map_err(RuleWriteError::from)?;
        let scope = workspace
            .authorize(&principal, false)
            .map_err(|error| RuleWriteError::from(ApplicationError::from(error)))?;
        let current_revision = tx
            .read_owner_revision(&scope, request.rule_id)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(
                ApplicationError::ResourceNotFound,
            ))?;
        let source_revision = if matches!(&request.source, DryRunSource::Draft { .. }) {
            if precondition()? != current_revision {
                return Err(RuleWriteError::VersionConflict(current_revision).into());
            }
            Some(current_revision)
        } else {
            None
        };
        let simulated_at = request.simulated_at.unwrap_or(snapshot_at);
        let frame = tx
            .read_frame(
                &scope,
                request.rule_id,
                request.source,
                request.mode,
                snapshot_at,
                simulated_at,
            )
            .await?;
        tx.finish().await.map_err(RuleWriteError::from)?;
        Ok(DryRunSnapshot {
            frame,
            snapshot_at,
            simulated_at,
            source_revision,
        })
    }
}
