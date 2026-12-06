//! FEAT-TN-020-B: owner tạo dashboard rỗng và đọc metadata dưới fence IAM hiện hành.

use crate::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use chrono::{DateTime, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    dashboard::{
        DashboardDetail, DashboardKey, DashboardName, DashboardSummary, MAX_DASHBOARD_REVISION,
        DashboardWidget,
    },
    dashboard_candidate::validate_placement,
    identity::{AuditRecord, Principal, SessionProof},
    workspace::WorkspaceAdmission,
};
use std::future::Future;
use uuid::Uuid;

/// Mở rộng cùng giao dịch IAM cho dashboard; không mở liên kết riêng giữa scope và truy vấn.
pub trait DashboardTransaction: WorkspaceTransaction {
    /// Đọc clock DB sau khi đã khóa scope; dùng cho post-lock session expiry và cursor.
    fn dashboard_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Thêm dashboard rỗng vào scope đã kiểm; trả metadata canonical từ DB.
    fn insert_empty_dashboard(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
        name: &DashboardName,
    ) -> impl Future<Output = Result<DashboardSummary, ApplicationError>> + Send;

    /// Đọc document theo đúng owner, workspace và lifecycle, kèm cờ dữ liệu legacy.
    fn read_dashboard(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> impl Future<Output = Result<Option<(DashboardDetail, bool)>, ApplicationError>> + Send;

    /// Giữ khóa thiết bị theo UUID và kiểm stream VALUE thuộc schema pin của thiết bị.
    fn first_unavailable_binding(
        &mut self,
        scope: &WorkspaceAdmission,
        widgets: &[DashboardWidget],
    ) -> impl Future<Output = Result<Option<usize>, ApplicationError>> + Send;

    /// Ghi candidate hoặc tombstone theo owner/scope/revision và thêm outbox trong cùng giao dịch.
    fn write_dashboard(
        &mut self,
        dashboard: &DashboardDetail,
        deleted: bool,
    ) -> impl Future<Output = Result<Option<DashboardSummary>, ApplicationError>> + Send;

    /// Lấy metadata owner theo tuple giảm dần, có thể đọc thêm một dòng để phát continuation.
    fn list_own_dashboards(
        &mut self,
        scope: &WorkspaceAdmission,
        after: Option<DashboardKey>,
        limit: i64,
    ) -> impl Future<Output = Result<Vec<DashboardSummary>, ApplicationError>> + Send;
}

/// Tách cursor lỗi khỏi lỗi IAM, storage và commit của application.
#[derive(Debug, PartialEq, Eq)]
pub enum DashboardPageError {
    InvalidCursor,
    Application(ApplicationError),
}

/// Thao tác đã parse tại HTTP sau khi kiểm thấy tài nguyên trong scope.
pub enum DashboardMutation {
    Patch {
        name: Option<DashboardName>,
        widgets: Option<Vec<DashboardWidget>>,
    },
    Delete,
}

/// Lỗi riêng của CAS, chỉ conflict được trả revision đã kiểm scope.
pub enum DashboardMutationError {
    Application(ApplicationError),
    VersionConflict(i64),
    RevisionLimit,
    InvalidPlacement,
    BindingUnavailable(usize),
}

impl From<ApplicationError> for DashboardPageError {
    /// Giữ nguyên lỗi IAM/storage khi đi qua boundary list.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

/// Kết quả list gồm context dùng để ký continuation, không trả context này ra JSON.
pub struct DashboardPage {
    pub items: Vec<DashboardSummary>,
    pub next_key: Option<DashboardKey>,
    pub scope: WorkspaceAdmission,
    pub now: DateTime<Utc>,
}

/// Use case không sở hữu pool hoặc tự cấp quyền workspace.
#[derive(Clone)]
pub struct DashboardService<S> {
    store: S,
}

impl<S: IdentityStore<Transaction: DashboardTransaction>> DashboardService<S> {
    /** Dựng service từ store thực hiện IAM và dashboard trên cùng transaction. */
    #[must_use]
    pub const fn new(store: S) -> Self {
        Self { store }
    }

    /** Khóa User/Session rồi Workspace/Membership, sau đó kiểm lại expiry bằng DB clock. */
    async fn admit(
        transaction: &mut S::Transaction,
        proof: &SessionProof,
        workspace_id: Uuid,
    ) -> Result<(Principal, WorkspaceAdmission, DateTime<Utc>), ApplicationError> {
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let workspace = transaction
            .lock_workspace(workspace_id, principal.user_id())
            .await?;
        let now = transaction.dashboard_now().await?;
        let principal = locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let admission = workspace.authorize(&principal, false)?;
        Ok((principal, admission, now))
    }

    /** Tạo dashboard revision 1 cùng audit; chỉ trả canonical metadata sau ACK của COMMIT. */
    pub async fn create_empty(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        name: &DashboardName,
        correlation_id: Uuid,
    ) -> Result<DashboardSummary, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let (principal, scope, _) = Self::admit(&mut transaction, proof, workspace_id).await?;
        let dashboard = transaction
            .insert_empty_dashboard(&scope, Uuid::new_v4(), name)
            .await?;
        transaction
            .append_audit(AuditRecord {
                workspace_id: Some(scope.workspace_id),
                actor_user_id: Some(scope.user_id),
                session_id: Some(principal.session_id()),
                client_type: principal.client_type(),
                correlation_id,
                detail: AuditDetail::DashboardCreated {
                    dashboard_id: dashboard.id,
                },
            })
            .await?;
        transaction.commit().await?;
        Ok(dashboard)
    }

    /** Đọc detail của owner hiện hành; dashboard khác owner hoặc đã archive là resource not found. */
    pub async fn detail(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        id: Uuid,
    ) -> Result<DashboardDetail, ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let (_, scope, _) = Self::admit(&mut transaction, proof, workspace_id).await?;
        let (dashboard, legacy) = transaction
            .read_dashboard(&scope, id)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        if legacy {
            return Err(ApplicationError::Unavailable);
        }
        transaction.commit().await?;
        Ok(dashboard)
    }

    /** Giữ fence IAM xuyên suốt CAS, kiểm trọn candidate rồi commit dashboard, audit và outbox. */
    pub async fn mutate<E: From<DashboardMutationError>>(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        id: Uuid,
        correlation_id: Uuid,
        parse: impl FnOnce() -> Result<(i64, DashboardMutation), E>,
    ) -> Result<DashboardDetail, E> {
        let mut transaction = self
            .store
            .begin()
            .await
            .map_err(DashboardMutationError::Application)?;
        let (principal, scope, _) = Self::admit(&mut transaction, proof, workspace_id)
            .await
            .map_err(DashboardMutationError::Application)?;
        // Fence workspace đã serialize writer dashboard. Đọc scope trước lỗi header và khóa
        // Device trước khi UPDATE lấy khóa dashboard, giữ thứ tự khóa đã chốt ở WF022.
        let (mut dashboard, legacy) = transaction
            .read_dashboard(&scope, id)
            .await
            .map_err(DashboardMutationError::Application)?
            .ok_or(DashboardMutationError::Application(
                ApplicationError::ResourceNotFound,
            ))?;
        let (expected, mutation) = parse()?;
        if dashboard.summary.revision != expected {
            return Err(DashboardMutationError::VersionConflict(dashboard.summary.revision).into());
        }
        if expected >= MAX_DASHBOARD_REVISION {
            return Err(DashboardMutationError::RevisionLimit.into());
        }

        let (deleted, name_changed, widgets_changed) = match mutation {
            DashboardMutation::Delete => (true, false, false),
            DashboardMutation::Patch { name, widgets } => {
                if legacy {
                    return Err(
                        DashboardMutationError::Application(ApplicationError::Unavailable).into(),
                    );
                }
                let name_changed = name
                    .as_ref()
                    .is_some_and(|name| name.as_str() != dashboard.summary.name);
                let widgets_changed = widgets
                    .as_ref()
                    .is_some_and(|widgets| *widgets != dashboard.widgets);
                if let Some(name) = name {
                    dashboard.summary.name = name.as_str().to_owned();
                }
                if let Some(widgets) = widgets {
                    dashboard.widgets = widgets;
                }
                validate_placement(
                    dashboard
                        .widgets
                        .iter()
                        .map(|widget| (widget.id.as_str(), widget.mobile_order, widget.layout)),
                )
                .map_err(|_| DashboardMutationError::InvalidPlacement)?;
                if let Some(index) = transaction
                    .first_unavailable_binding(&scope, &dashboard.widgets)
                    .await
                    .map_err(DashboardMutationError::Application)?
                {
                    return Err(DashboardMutationError::BindingUnavailable(index).into());
                }
                (false, name_changed, widgets_changed)
            }
        };
        // Kiểm lại expiry sau khi có thể đã chờ khóa Device; các khóa IAM vẫn giữ nguyên.
        Self::admit(&mut transaction, proof, workspace_id)
            .await
            .map_err(DashboardMutationError::Application)?;
        let saved = transaction
            .write_dashboard(&dashboard, deleted)
            .await
            .map_err(DashboardMutationError::Application)?;
        let Some(saved) = saved else {
            // Không diễn giải UPDATE 0 như conflict mặc định; đọc lại dưới cùng quyền và scope.
            let (current, _) = transaction
                .read_dashboard(&scope, id)
                .await
                .map_err(DashboardMutationError::Application)?
                .ok_or(DashboardMutationError::Application(
                    ApplicationError::ResourceNotFound,
                ))?;
            if current.summary.revision != expected {
                return Err(
                    DashboardMutationError::VersionConflict(current.summary.revision).into(),
                );
            }
            return Err(DashboardMutationError::Application(ApplicationError::Unavailable).into());
        };
        dashboard.summary = saved;
        transaction
            .append_audit(AuditRecord {
                workspace_id: Some(scope.workspace_id),
                actor_user_id: Some(scope.user_id),
                session_id: Some(principal.session_id()),
                client_type: principal.client_type(),
                correlation_id,
                detail: AuditDetail::DashboardChanged {
                    dashboard_id: id,
                    revision: dashboard.summary.revision,
                    deleted,
                    name_changed,
                    widgets_changed,
                },
            })
            .await
            .map_err(DashboardMutationError::Application)?;
        transaction
            .commit()
            .await
            .map_err(DashboardMutationError::Application)?;
        Ok(dashboard)
    }

    /** Kiểm quyền trước decode cursor và giữ fence xuyên suốt lần đọc metadata của owner. */
    pub async fn list(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        limit: u8,
        decode: impl FnOnce(
            &WorkspaceAdmission,
            DateTime<Utc>,
        ) -> Result<Option<DashboardKey>, DashboardPageError>
        + Send,
    ) -> Result<DashboardPage, DashboardPageError> {
        if !(1..=100).contains(&limit) {
            return Err(ApplicationError::InvalidInput.into());
        }
        let mut transaction = self.store.begin().await?;
        let (_, scope, now) = Self::admit(&mut transaction, proof, workspace_id).await?;
        let after = decode(&scope, now)?;
        let mut items = transaction
            .list_own_dashboards(&scope, after, i64::from(limit) + 1)
            .await?;
        let next_key = if items.len() > usize::from(limit) {
            items.truncate(usize::from(limit));
            items.last().map(|last| DashboardKey {
                created_at: last.created_at,
                id: last.id,
            })
        } else {
            None
        };
        transaction.commit().await?;
        Ok(DashboardPage {
            items,
            next_key,
            scope,
            now,
        })
    }
}
