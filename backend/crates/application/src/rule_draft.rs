//! FEAT-TN-023: đọc draft riêng của owner dưới cùng transaction với IAM.

use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
};
use iot_domain::{
    audit_write::RuleLifecycleOperation,
    identity::{Principal, SessionProof},
    rule_lifecycle::{RuleLifecycleMutation, RuleRuntimeChange, RuleStatus, RuleVersionPointers},
    rule_schedule::CalendarProfile,
    workspace::WorkspaceAdmission,
};

/// Metadata dùng chung cho trang list và draft; hai con trỏ phiên bản độc lập.
pub struct RuleSummary {
    pub id: Uuid,
    pub workspace_id: Uuid,
    pub owner_id: Uuid,
    pub name: String,
    pub status: String,
    pub published_version_id: Option<Uuid>,
    pub active_version_id: Option<Uuid>,
    pub next_run_at: Option<DateTime<Utc>>,
    pub revision: i64,
    pub draft_revision: i64,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

pub struct RuleDraft<D> {
    pub summary: RuleSummary,
    pub definition: D,
}

pub const MAX_RULE_REVISION: i64 = 9_007_199_254_740_991;

pub struct DraftContent<D> {
    pub name: String,
    pub definition: D,
}

pub struct RuleRevision {
    pub revision: i64,
    pub draft_revision: i64,
    pub archived: bool,
}

impl RuleRevision {
    /// Dùng cùng CAS precedence sau khi đã tìm Rule thuộc owner; không xét draft body khi revision cũ.
    fn check_mutation(&self, expected: i64) -> Result<(), RuleWriteError> {
        if expected != self.revision {
            return Err(RuleWriteError::VersionConflict(self.revision));
        }
        if self.archived {
            return Err(RuleWriteError::StateConflict);
        }
        if self.revision >= MAX_RULE_REVISION {
            return Err(RuleWriteError::RevisionLimit);
        }
        Ok(())
    }
}

/// Bằng chứng kiểm trước publish; chỉ có giá trị quan sát, không cấp quyền commit ngoài transaction.
pub struct CheckedRulePublication {
    pub source_draft_revision: i64,
    pub next_aggregate_revision: i64,
    pub pointers: RuleVersionPointers,
    pub runtime_change: RuleRuntimeChange,
}

pub struct RulePublicationPin {
    pub path: String,
    pub kind: &'static str,
    pub stream: Option<String>,
    pub device_id: Uuid,
    pub template_version: Uuid,
}

pub struct InactiveRulePublication<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub principal: &'a Principal,
    pub draft: &'a RuleSummary,
    pub version_id: Uuid,
    pub status: RuleStatus,
    pub digest: [u8; 32],
    pub calendar: Option<CalendarProfile>,
    pub correlation_id: Uuid,
    pub pins: Vec<RulePublicationPin>,
}

pub struct RuleLifecycleWrite<'a> {
    pub scope: &'a WorkspaceAdmission,
    pub principal: &'a Principal,
    pub before: &'a RuleSummary,
    pub before_status: RuleStatus,
    pub pointers: RuleVersionPointers,
    pub runtime_change: RuleRuntimeChange,
    pub operation: RuleLifecycleOperation,
    pub correlation_id: Uuid,
}

pub trait RuleLifecycleTransaction: RuleDraftWriteTransaction {
    /// Giữ WorkspaceQuota và RuleRuntime theo thứ tự chung với admission trước khóa aggregate CAS.
    fn lock_lifecycle_runtime(
        &mut self,
        scope: &WorkspaceAdmission,
        rule_id: Uuid,
    ) -> impl Future<Output = Result<(), RuleWriteError>> + Send;

    /// Ghi fence, CAS, audit và cancellation intent atomically, không đổi history đã dispatch.
    fn persist_lifecycle(
        &mut self,
        change: RuleLifecycleWrite<'_>,
    ) -> impl Future<Output = Result<DateTime<Utc>, RuleWriteError>> + Send;
}

pub trait RulePublicationTransaction:
    RuleDraftWriteTransaction<Pins = Vec<RulePublicationPin>>
{
    /// Đọc definition exact JSONB và pin lịch sau khóa Rule để hash đúng artifact.
    fn publication_definition(
        &mut self,
        scope: &WorkspaceAdmission,
        rule: Uuid,
    ) -> impl Future<Output = Result<(String, Option<CalendarProfile>), RuleWriteError>> + Send;
    /// Ghi parent/children bất biến, CAS pointer và effects cùng transaction, không chạy runtime.
    fn persist_inactive_publication(
        &mut self,
        publication: InactiveRulePublication<'_>,
    ) -> impl Future<Output = Result<DateTime<Utc>, RuleWriteError>> + Send;
}

#[derive(Debug)]
pub enum RuleWriteError {
    Application(ApplicationError),
    VersionConflict(i64),
    RevisionLimit,
    StateConflict,
    AuditUnavailable,
    Candidate {
        path: String,
        code: &'static str,
        reason: &'static str,
    },
}

impl From<ApplicationError> for RuleWriteError {
    /// Giữ lỗi storage/IAM cho HTTP lọc, không chuyển lỗi thành conflict giả.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

pub trait RuleDraftWriteTransaction: RuleDraftTransaction {
    type Pins: Send;
    /// Giữ row fence của rule sau IAM, đọc revision mà không parse draft cũ.
    fn lock_rule_revision(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> impl Future<Output = Result<Option<RuleRevision>, ApplicationError>> + Send;

    /// Kiểm toàn bộ config và các pin hiện hành, khóa Device theo thứ tự ổn định.
    fn validate_draft(
        &mut self,
        scope: &WorkspaceAdmission,
        definition: &Self::Definition,
    ) -> impl Future<Output = Result<Self::Pins, RuleWriteError>> + Send;

    /// Ghi canonical draft và đúng một audit/outbox trong transaction giữ quyền.
    fn persist_draft(
        &mut self,
        save: DraftSave<'_, Self::Definition, Self::Pins>,
    ) -> impl Future<Output = Result<DateTime<Utc>, RuleWriteError>> + Send;
}

pub struct DraftSave<'a, D, P> {
    pub scope: &'a WorkspaceAdmission,
    pub principal: &'a Principal,
    pub correlation_id: Uuid,
    pub rule_id: Uuid,
    pub before: Option<RuleRevision>,
    pub after: &'a DraftContent<D>,
    pub changed: Vec<iot_domain::audit_write::RuleDraftField>,
    pub pins: P,
}

pub type RulePageKey = (DateTime<Utc>, Uuid);

pub struct RulePage {
    pub items: Vec<RuleSummary>,
    pub next_key: Option<RulePageKey>,
    pub scope: WorkspaceAdmission,
    pub now: DateTime<Utc>,
}

#[derive(Debug)]
pub enum RulePageError {
    Application(ApplicationError),
    InvalidCursor,
}

impl From<ApplicationError> for RulePageError {
    /// Giữ lỗi IAM/lưu trữ riêng với lỗi cursor của transport.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

pub trait RuleDraftTransaction: WorkspaceTransaction {
    type Definition: Send + Sync;

    /// Lấy giờ DB sau khi giữ khóa IAM để kiểm expiry và chốt trang.
    fn rule_read_now(
        &mut self,
    ) -> impl Future<Output = Result<DateTime<Utc>, ApplicationError>> + Send;

    /// Đọc draft dưới workspace và owner đã authorize, gồm các action theo thứ tự.
    fn read_rule_draft(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<Option<RuleDraft<Self::Definition>>, ApplicationError>> + Send;

    /// Chọn metadata owner theo keyset ổn định, không tải nội dung draft.
    fn list_rule_summaries(
        &mut self,
        scope: &WorkspaceAdmission,
        after: Option<RulePageKey>,
        limit: i64,
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<Vec<RuleSummary>, ApplicationError>> + Send;
}

#[derive(Clone)]
pub struct RuleDraftService<S> {
    store: S,
}

impl<S: IdentityStore<Transaction: RuleDraftTransaction>> RuleDraftService<S> {
    /// Dựng use case trên store giữ IAM và read scope cùng một transaction.
    #[must_use]
    pub const fn new(store: S) -> Self {
        Self { store }
    }

    /// Giữ khóa User/Session trước Workspace/Membership và kiểm lại expiry sau khóa.
    async fn admit(
        transaction: &mut S::Transaction,
        proof: &SessionProof,
        workspace: Uuid,
    ) -> Result<(Principal, WorkspaceAdmission, DateTime<Utc>), ApplicationError> {
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        let authority = transaction
            .lock_workspace(workspace, principal.user_id())
            .await?;
        let now = transaction.rule_read_now().await?;
        let principal = locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let scope = authority.authorize(&principal, false)?;
        Ok((principal, scope, now))
    }

    /**
     * Đọc draft cho chính owner, kể cả archived hoặc binding cũ cần sửa.
     * Input: proof và workspace từ phiên hiện tại; id là resource cần đọc.
     * Output: draft đã lưu; không hydrate Device hoặc lấy active version làm draft.
     * # Errors
     * Lỗi IAM/lưu trữ hoặc ẩn resource ngoài scope qua ResourceNotFound.
     */
    pub async fn detail(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        id: Uuid,
    ) -> Result<RuleDraft<<S::Transaction as RuleDraftTransaction>::Definition>, ApplicationError>
    {
        let mut transaction = self.store.begin().await?;
        let (_, scope, now) = Self::admit(&mut transaction, proof, workspace).await?;
        let draft = transaction
            .read_rule_draft(&scope, id, now)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        transaction.commit().await?;
        Ok(draft)
    }

    /**
     * Liệt kê metadata của owner và chỉ decode cursor sau khi đã kiểm scope hiện hành.
     * Input: proof, workspace, kích thước trang và callback xác minh cursor từ HTTP.
     * Output: một trang và khóa nối nếu vẫn còn hàng.
     * # Errors
     * Limit ngoài 1–100, cursor sai hoặc lỗi IAM/lưu trữ.
     */
    pub async fn list(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        limit: u8,
        decode: impl FnOnce(
            &WorkspaceAdmission,
            DateTime<Utc>,
        ) -> Result<Option<RulePageKey>, RulePageError>
        + Send,
    ) -> Result<RulePage, RulePageError> {
        if !(1..=100).contains(&limit) {
            return Err(ApplicationError::InvalidInput.into());
        }
        let mut transaction = self.store.begin().await?;
        let (_, scope, now) = Self::admit(&mut transaction, proof, workspace).await?;
        let after = decode(&scope, now)?;
        let mut items = transaction
            .list_rule_summaries(&scope, after, i64::from(limit) + 1, now)
            .await?;
        let next_key = if items.len() > usize::from(limit) {
            items.truncate(usize::from(limit));
            items.last().map(|item| (item.created_at, item.id))
        } else {
            None
        };
        transaction.commit().await?;
        Ok(RulePage {
            items,
            next_key,
            scope,
            now,
        })
    }
}

impl<S: IdentityStore<Transaction: RuleDraftWriteTransaction>> RuleDraftService<S> {
    /**
     * Kiểm nguồn publish 030 với current owner, CAS và toàn bộ pin 023, dùng domain để dự kiến con trỏ.
     * Input
     * Param: proof — phiên hiện hành, workspace và rule_id được resolve lại dưới lock.
     * Param: expected_revision — aggregate If-Match đã parse từ caller nội bộ.
     * Param: activate — yêu cầu chọn bản publish làm active; chỉ tính plan, không thực thi.
     * Output: source revision và con trỏ dự kiến, không có version/operation đã commit.
     * # Errors
     * Mất scope, stale CAS, lifecycle conflict hoặc binding không hợp lệ.
     */
    pub async fn check_publication(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        rule_id: Uuid,
        expected_revision: i64,
        activate: bool,
    ) -> Result<CheckedRulePublication, RuleWriteError> {
        let mut tx = self.store.begin().await?;
        let (_, scope, now) = Self::admit(&mut tx, proof, workspace).await?;
        let revision = tx
            .lock_rule_revision(&scope, rule_id)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        revision.check_mutation(expected_revision)?;
        let draft = tx
            .read_rule_draft(&scope, rule_id, now)
            .await?
            .ok_or(ApplicationError::Unavailable)?;
        let (pointers, runtime_change) =
            publication_pointers(&draft.summary, Uuid::new_v4(), activate)?;
        tx.validate_draft(&scope, &draft.definition).await?;
        // Đọc lại expiry sau khi lấy Device locks; caller ghi version phải tự giữ lại toàn bộ fence.
        Self::admit(&mut tx, proof, workspace).await?;
        tx.commit().await?;
        Ok(CheckedRulePublication {
            source_draft_revision: revision.draft_revision,
            next_aggregate_revision: revision.revision + 1,
            pointers,
            runtime_change,
        })
    }

    /**
     * Tạo hoặc thay draft cùng scope, dùng aggregate revision cho CAS và không động runtime.
     * Input: proof/workspace giữ authority, target là id của PATCH, correlation_id do server cấp.
     * Callback precondition đọc header sau owner fence; edit tạo candidate và diff canonical.
     * Output: draft đã commit cùng audit và outbox.
     * # Errors
     * Lỗi scope, precondition, validation, hiệu lực phiên, audit hoặc commit.
     */
    pub async fn save<E: From<RuleWriteError>>(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        target: Option<Uuid>,
        correlation_id: Uuid,
        precondition: impl FnOnce() -> Result<i64, E>,
        edit: impl FnOnce(
            Option<&RuleDraft<<S::Transaction as RuleDraftTransaction>::Definition>>,
        ) -> Result<
            (
                DraftContent<<S::Transaction as RuleDraftTransaction>::Definition>,
                Vec<iot_domain::audit_write::RuleDraftField>,
            ),
            E,
        >,
    ) -> Result<RuleDraft<<S::Transaction as RuleDraftTransaction>::Definition>, E> {
        let mut transaction = self.store.begin().await.map_err(RuleWriteError::from)?;
        let (principal, scope, now) = Self::admit(&mut transaction, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        let (rule_id, before, current) = if let Some(id) = target {
            let before = transaction
                .lock_rule_revision(&scope, id)
                .await
                .map_err(RuleWriteError::from)?
                .ok_or(RuleWriteError::Application(
                    ApplicationError::ResourceNotFound,
                ))?;
            before.check_mutation(precondition()?)?;
            if before.draft_revision >= MAX_RULE_REVISION {
                return Err(RuleWriteError::RevisionLimit.into());
            }
            let draft = transaction
                .read_rule_draft(&scope, id, now)
                .await
                .map_err(RuleWriteError::from)?
                .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?;
            (id, Some(before), Some(draft))
        } else {
            (Uuid::new_v4(), None, None)
        };
        let (candidate, changed) = edit(current.as_ref())?;
        let pins = transaction
            .validate_draft(&scope, &candidate.definition)
            .await?;
        // Đọc lại expiry sau chờ Device, giữ các khóa authority đã lấy từ đầu.
        Self::admit(&mut transaction, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        let saved_at = transaction
            .persist_draft(DraftSave {
                scope: &scope,
                principal: &principal,
                correlation_id,
                rule_id,
                before,
                after: &candidate,
                changed,
                pins,
            })
            .await?;
        let saved = transaction
            .read_rule_draft(&scope, rule_id, saved_at)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?;
        transaction.commit().await.map_err(RuleWriteError::from)?;
        Ok(saved)
    }
}

impl<S: IdentityStore<Transaction: RulePublicationTransaction>> RuleDraftService<S> {
    /**
     * Publish bản đang khóa, chỉ cập nhật published pointer và aggregate revision có CAS.
     * Input: proof/workspace/rule từ request nội bộ và correlation server cấp.
     * Param: precondition — kiểm yêu cầu inactive và đọc aggregate revision sau owner fence.
     * Param: digest — canonical hash của definition exact, binding pins và profile lịch dưới cùng lock.
     * Output: metadata Rule sau commit, giữ active pointer và draft revision ban đầu.
     * # Errors
     * Lỗi scope/CAS, binding, thiếu resolver pin, audit/outbox hoặc commit.
     */
    pub async fn publish_inactive<E: From<RuleWriteError>>(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        rule: Uuid,
        correlation_id: Uuid,
        precondition: impl FnOnce() -> Result<i64, E>,
        digest: impl FnOnce(
            &str,
            &[RulePublicationPin],
            Option<CalendarProfile>,
        ) -> Result<[u8; 32], ApplicationError>
        + Send,
    ) -> Result<RuleSummary, E> {
        let mut tx = self.store.begin().await.map_err(RuleWriteError::from)?;
        let (principal, scope, now) = Self::admit(&mut tx, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        let revision = tx
            .lock_rule_revision(&scope, rule)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(
                ApplicationError::ResourceNotFound,
            ))?;
        revision.check_mutation(precondition()?)?;
        let draft = tx
            .read_rule_draft(&scope, rule, now)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?;
        let version_id = Uuid::new_v4();
        let status = publication_pointers(&draft.summary, version_id, false)?
            .0
            .status;
        let pins = tx.validate_draft(&scope, &draft.definition).await?;
        let (definition, calendar) = tx.publication_definition(&scope, rule).await?;
        let digest = digest(&definition, &pins, calendar).map_err(RuleWriteError::from)?;
        Self::admit(&mut tx, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        let written_at = tx
            .persist_inactive_publication(InactiveRulePublication {
                scope: &scope,
                principal: &principal,
                draft: &draft.summary,
                version_id,
                status,
                digest,
                calendar,
                correlation_id,
                pins,
            })
            .await?;
        let written = tx
            .read_rule_draft(&scope, rule, written_at)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?
            .summary;
        tx.commit().await.map_err(RuleWriteError::from)?;
        Ok(written)
    }
}

impl<S: IdentityStore<Transaction: RuleLifecycleTransaction>> RuleDraftService<S> {
    /**
     * Tắt hoặc lưu trữ Rule dưới owner CAS rồi commit gen fence cùng effects.
     * Input
     * Param: proof — actor session hiện hành.
     * Param: workspace — tenant nhận mutation.
     * Param: rule — Rule thuộc owner.
     * Param: operation — Disable hoặc Archive do route chọn.
     * Param: correlation_id — ID của request do server cấp.
     * Param: precondition — đọc quoted revision sau scope.
     * Output: metadata và revision đã commit; command đã claim vẫn thuộc execution cũ.
     */
    pub async fn change_lifecycle<E: From<RuleWriteError>>(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        rule: Uuid,
        operation: RuleLifecycleOperation,
        correlation_id: Uuid,
        precondition: impl FnOnce() -> Result<i64, E> + Send,
    ) -> Result<RuleSummary, E> {
        let mut tx = self.store.begin().await.map_err(RuleWriteError::from)?;
        let (principal, scope, now) = Self::admit(&mut tx, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        tx.lock_lifecycle_runtime(&scope, rule).await?;
        let revision = tx
            .lock_rule_revision(&scope, rule)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(
                ApplicationError::ResourceNotFound,
            ))?;
        revision.check_mutation(precondition()?)?;
        let before = tx
            .read_rule_draft(&scope, rule, now)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?
            .summary;
        let mutation = match operation {
            RuleLifecycleOperation::Disable => RuleLifecycleMutation::Disable,
            RuleLifecycleOperation::Archive => RuleLifecycleMutation::Archive,
        };
        let previous_pointers = version_pointers(&before)?;
        let (pointers, runtime_change) = previous_pointers
            .transition(mutation)
            .map_err(|_| RuleWriteError::StateConflict)?;
        Self::admit(&mut tx, proof, workspace)
            .await
            .map_err(RuleWriteError::from)?;
        let written_at = tx
            .persist_lifecycle(RuleLifecycleWrite {
                scope: &scope,
                principal: &principal,
                before: &before,
                before_status: previous_pointers.status,
                pointers,
                runtime_change,
                operation,
                correlation_id,
            })
            .await?;
        let summary = tx
            .read_rule_draft(&scope, rule, written_at)
            .await
            .map_err(RuleWriteError::from)?
            .ok_or(RuleWriteError::Application(ApplicationError::Unavailable))?
            .summary;
        tx.commit().await.map_err(RuleWriteError::from)?;
        Ok(summary)
    }
}

/// Decode trạng thái theo enum domain trước khi dùng chung cho lifecycle và publish.
fn version_pointers(summary: &RuleSummary) -> Result<RuleVersionPointers, RuleWriteError> {
    let status = match summary.status.as_str() {
        "DRAFT" => RuleStatus::Draft,
        "DISABLED" => RuleStatus::Disabled,
        "ENABLED" => RuleStatus::Enabled,
        "ERROR_DISABLED" => RuleStatus::ErrorDisabled,
        "ARCHIVED" => RuleStatus::Archived,
        _ => return Err(ApplicationError::Unavailable.into()),
    };
    Ok(RuleVersionPointers {
        status,
        published: summary.published_version_id,
        active: summary.active_version_id,
    })
}

/// Dùng chung state machine cho preflight và publish, nhận version ID do server tạo.
fn publication_pointers(
    summary: &RuleSummary,
    version_id: Uuid,
    activate: bool,
) -> Result<(RuleVersionPointers, RuleRuntimeChange), RuleWriteError> {
    version_pointers(summary)?
        .transition(RuleLifecycleMutation::Publish {
            version_id,
            activate,
        })
        .map_err(|_| RuleWriteError::StateConflict)
}
