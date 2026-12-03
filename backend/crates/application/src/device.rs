//! Use case registry và schema assignment; không làm broker I/O hoặc nâng trạng thái ONLINE.

use crate::{
    device_ports::{DeviceStore, DeviceTransaction},
    error::ApplicationError,
    template_ports::TemplateDigest,
};
use chrono::{DateTime, Utc};
use iot_domain::{
    audit_write::AuditDetail,
    device::{
        ApprovedDeviceModels, DeviceDraft, DeviceMetadataField, DeviceMetadataPatch, DeviceRecord,
        DeviceUpdatedIntent, DeviceValidation, RegisteredDevice, valid_device_serial,
    },
    identity::{AccessFailure, AuditRecord, SessionProof},
    template::ValidatedTemplate,
    template_snapshot::TemplateVersionSnapshot,
    workspace::WorkspaceRole,
};
use uuid::Uuid;

/// Giữ lỗi Web context khi kiểm lại phiên PATCH dưới khóa để tách khỏi lỗi giao dịch.
fn metadata_access_error(failure: AccessFailure) -> ApplicationError {
    match failure {
        AccessFailure::ContextMismatch => ApplicationError::AuthContextMismatch,
        other => other.into(),
    }
}

/// Kết quả đọc device cùng nội dung immutable đúng version đang được pin.
pub struct DeviceDetailRead {
    pub device: DeviceRecord,
    pub template: TemplateVersionSnapshot,
    pub snapshot_at: DateTime<Utc>,
}

/// Composition phải truyền policy model đã duyệt; không cho template tự quyết model phần cứng hợp lệ.
#[derive(Clone)]
pub struct DeviceService<S, C> {
    store: S,
    digest: C,
    models: Option<ApprovedDeviceModels>,
}

impl From<DeviceValidation> for ApplicationError {
    /// Phân loại lỗi ổn định cho transport, không phản chiếu serial hoặc metadata tenant khác.
    fn from(failure: DeviceValidation) -> Self {
        match failure {
            DeviceValidation::SerialInvalid | DeviceValidation::NameInvalid => Self::InvalidInput,
            DeviceValidation::ModelUnsupported => Self::DeviceModelUnsupported,
            DeviceValidation::ModelMismatch => Self::DeviceModelMismatch,
        }
    }
}

impl<S: DeviceStore, C: TemplateDigest> DeviceService<S, C> {
    /**
     * Dựng registry service từ các port và policy đã duyệt, không tự cấp model hoặc mở kết nối.
     * Input
     * Param: store — factory giữ một transaction xuyên suốt auth và aggregate.
     * Param: digest — SHA256 canonical published content.
     * Param: models — allowlist bootstrap được composition chịu trách nhiệm phê duyệt.
     * Output: service không phụ thuộc `SQLx`/Tokio hoặc crypto implementation.
     */
    #[must_use]
    pub const fn new(store: S, digest: C, models: ApprovedDeviceModels) -> Self {
        Self {
            store,
            digest,
            models: Some(models),
        }
    }

    /**
     * Dựng service chỉ cho các đường đọc khi composition chưa có allowlist model được duyệt.
     *
     * # Input
     * Param: store — factory transaction dùng chung để kiểm session, workspace và pin.
     * Param: digest — bộ kiểm nội dung published immutable.
     *
     * # Output
     * Service giữ được read path; đăng ký fail-closed với `Unavailable` khi thiếu model policy.
     */
    pub const fn without_models(store: S, digest: C) -> Self {
        Self {
            store,
            digest,
            models: None,
        }
    }

    /**
     * Gắn allowlist model có nguồn từ composition để mutation không lấy approval từ request.
     *
     * # Input
     * Param: models — tập model exact đã được phê duyệt ngoài luồng HTTP.
     *
     * # Output
     * Service dùng cùng store/digest với policy mới.
     */
    #[must_use]
    pub fn with_models(mut self, models: ApprovedDeviceModels) -> Self {
        self.models = Some(models);
        self
    }

    /**
     * Kiểm digest từ immutable rows trước sử dụng schema để không phát cấu hình thiếu hoặc sai snapshot.
     * Input
     * Param: schema — content và digest do persistence port trả về.
     * Output: thành công khi khớp; Errors: Unavailable nếu persisted content hỏng.
     */
    fn verify_digest(&self, schema: &TemplateVersionSnapshot) -> Result<(), ApplicationError> {
        if self
            .digest
            .content_digest(&schema.content.canonical_bytes())
            != schema.content_digest
        {
            return Err(ApplicationError::Unavailable);
        }
        Ok(())
    }

    /**
     * Admin đăng ký device cùng runtime/actuators/audit, chỉ trả receipt sau commit được xác nhận.
     * Input
     * Param: proof — full session/context của actor, phải còn hạn sau mọi lock wait.
     * Param: `workspace_id` — selector tenant được authorize qua current membership.
     * Param: draft — input registry, không có metadata hardware/firmware hoặc credential.
     * Param: `correlation_id` — trace required audit, không chứa raw serial/name.
     * Output: registry receipt REGISTERED/UNKNOWN không có credential ACTIVE.
     * # Errors
     * Quyền, owner invalid, model invalid, duplicate serial, storage hoặc `CommitUnknown`.
     * Side effects: một commit gồm registry/runtime/actuator/audit, không provisioning network.
     */
    pub async fn register(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        draft: DeviceDraft,
        correlation_id: Uuid,
    ) -> Result<RegisteredDevice, ApplicationError> {
        self.register_with_schema(proof, workspace_id, draft, correlation_id)
            .await
            .map(|(receipt, _)| receipt)
    }

    /**
     * Đăng ký registry và trả capability từ published pin trong cùng unit of work.
     *
     * # Input
     * Param: proof — session/context phải còn hiệu lực sau tất cả lock wait.
     * Param: workspace_id — tenant cần current Admin admission.
     * Param: draft — serial/name/model/owner/version từ request đã parse, chưa mang quyền.
     * Param: correlation_id — trace cho required audit, không chứa dữ liệu đầu vào.
     *
     * # Output
     * Receipt đã commit cùng cấu hình từ đúng version UUID; không phát credential.
     *
     * # Errors
     * Quyền, input/model, owner, duplicate, storage hoặc `CommitUnknown`; không tự replay mutation.
     */
    pub async fn register_with_schema(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        mut draft: DeviceDraft,
        correlation_id: Uuid,
    ) -> Result<(RegisteredDevice, ValidatedTemplate), ApplicationError> {
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction
            .lock_device_actor(proof, Some(draft.owner_user_id))
            .await?;
        let principal =
            locked
                .session
                .authorize_actor(&locked.account, proof, locked.observed_at, false)?;
        transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, true)?;
        // Kiểm NFC trước cận scalar; không thêm dependency hoặc chuẩn hóa serial làm đổi natural key.
        draft.name = transaction.normalize_device_name(&draft.name).await?;
        let draft = draft.validate()?;
        if !transaction
            .owner_is_current(workspace_id, draft.owner_user_id)
            .await?
        {
            return Err(ApplicationError::DeviceOwnerInvalid);
        }
        let schema = match transaction
            .registration_schema(workspace_id, draft.template_version_id)
            .await
        {
            Ok(schema) => schema,
            Err(failure) => {
                // Lỗi schema (draft nội tenant, not-found) có thể đến sau lúc chờ khóa root;
                // lỗi đọc clock trên kết quả không thuộc storage phải fail-closed để tránh lộ draft cho phiên hết hạn.
                match transaction.device_now().await {
                    Ok(now) => {
                        locked
                            .session
                            .authorize_actor(&locked.account, proof, now, false)?;
                    }
                    Err(clock_error)
                        if !matches!(
                            failure,
                            ApplicationError::Unavailable | ApplicationError::Conflict
                        ) =>
                    {
                        return Err(clock_error);
                    }
                    Err(_) => {}
                }
                return Err(failure);
            }
        };
        self.verify_digest(&schema)?;
        self.models
            .as_ref()
            .ok_or(ApplicationError::Unavailable)?
            .validate(&draft.model, &schema.content.draft().model)?;
        // User/Workspace/root fences giữ quyền ổn định; clock phải mới sau khi đã chờ toàn bộ khóa.
        let now = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        let device_id = Uuid::new_v4();
        let receipt = transaction
            .insert_registered_device(workspace_id, device_id, &draft, now)
            .await?;
        /* Unique(serial) có thể chờ transaction của tenant khác dù mọi User/Workspace fence đã giữ.
         * Đọc lại clock sau INSERT để rollback registry nếu session hết hạn trong lúc chờ uniqueness. */
        let now = transaction.device_now().await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        transaction
            .append_device_audit(AuditRecord {
                workspace_id: Some(workspace_id),
                actor_user_id: Some(principal.user_id()),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::DeviceRegistered {
                    device_id,
                    template_version_id: draft.template_version_id,
                    actuator_count: receipt.actuator_count,
                },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await?;
        transaction.commit_device().await?;
        Ok((receipt, schema.content))
    }

    /**
     * Tìm serial exact trong tenant dưới current Admin và dựng cấu hình từ version UUID đã pin.
     *
     * # Input
     * Param: proof — session/context cần được kiểm lại dưới actor lock.
     * Param: workspace_id — tenant selector; không tra cứu serial ở workspace khác.
     * Param: serial — natural key opaque, không trim hoặc case-fold.
     *
     * # Output
     * `Some` metadata và capability khi tìm thấy trong tenant, `None` khi không có.
     *
     * # Errors
     * Serial sai dạng, authority, snapshot/digest hoặc storage; selector foreign không bị tiết lộ.
     */
    pub async fn recover(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        serial: &str,
    ) -> Result<Option<(DeviceRecord, ValidatedTemplate)>, ApplicationError> {
        if !valid_device_serial(serial) {
            return Err(ApplicationError::InvalidInput);
        }
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction.lock_device_actor(proof, None).await?;
        let principal =
            locked
                .session
                .authorize_actor(&locked.account, proof, locked.observed_at, false)?;
        transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, true)?;
        let result = if let Some(device) = transaction.recover_device(workspace_id, serial).await? {
            let schema = transaction
                .pinned_schema(workspace_id, device.pin.template_version_id)
                .await?;
            self.verify_digest(&schema)?;
            Some((device, schema.content))
        } else {
            None
        };
        let now = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        transaction.commit_device().await?;
        Ok(result)
    }

    /**
     * Đọc schema qua assigned device/current pin, không cho USER dùng version UUID để đọc toàn tenant.
     * Input
     * Param: proof — full session/context hiện hành của Admin hoặc owner.
     * Param: `workspace_id` — tenant ACTIVE cần kiểm membership/grant hiện hành.
     * Param: `device_id` — selector trong tenant, không owner hoặc version do client tự khai.
     * Output: immutable published snapshot đúng pin.
     * # Errors
     * Not-found chung cho foreign/unassigned, quyền/storage.
     */
    pub async fn schema(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        device_id: Uuid,
    ) -> Result<TemplateVersionSnapshot, ApplicationError> {
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction.lock_device_actor(proof, None).await?;
        let principal =
            locked
                .session
                .authorize_actor(&locked.account, proof, locked.observed_at, false)?;
        let admission = transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let pin = transaction.device_pin(workspace_id, device_id).await?;
        if !pin.permits_schema(&admission) {
            return Err(ApplicationError::ResourceNotFound);
        }
        let schema = transaction
            .pinned_schema(workspace_id, pin.template_version_id)
            .await?;
        self.verify_digest(&schema)?;
        let now = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)?;
        transaction.commit_device().await?;
        Ok(schema)
    }

    /**
     * Xác nhận current Admin có thể thấy device trước khi HTTP parse If-Match/body.
     * Input: proof, workspace và device selector chưa được tin cậy từ request.
     * Output: Ok chỉ khi current membership là Admin và device readable trong tenant.
     * Errors: missing/foreign/unassigned cùng ResourceNotFound; readable non-Admin là Forbidden.
     */
    pub async fn authorize_metadata_patch(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        device_id: Uuid,
    ) -> Result<(), ApplicationError> {
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction.lock_device_actor(proof, None).await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(metadata_access_error)?;
        let admission = transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let pin = transaction.device_pin(workspace_id, device_id).await?;
        if !pin.permits_schema(&admission) {
            return Err(ApplicationError::ResourceNotFound);
        }
        if admission.role != WorkspaceRole::Admin {
            return Err(ApplicationError::Forbidden);
        }
        let now = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, now, false)
            .map_err(metadata_access_error)?;
        transaction.commit_device().await
    }

    /**
     * CAS metadata, audit redacted và intent device.updated trong một PostgreSQL transaction.
     * Input: current session/scope, revision từ If-Match, patch đã normalize và correlation UUID.
     * Output: Device projection đã commit cùng template snapshot đúng pin để serialize DTO.
     * Errors: 404 scope, 403 role, stale revision trước archived conflict, validation hoặc storage.
     * Side effects: tăng revision đúng một lần cả normalized no-op; không ghi device_runtime/presence.
     */
    pub async fn patch_metadata(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        device_id: Uuid,
        expected_revision: i64,
        patch: DeviceMetadataPatch,
        correlation_id: Uuid,
    ) -> Result<DeviceDetailRead, ApplicationError> {
        let patch = patch
            .normalize()
            .map_err(|_| ApplicationError::InvalidInput)?;
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction.lock_device_actor(proof, None).await?;
        let principal = locked
            .session
            .authorize_actor(&locked.account, proof, locked.observed_at, false)
            .map_err(metadata_access_error)?;
        let admission = transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let current = transaction
            .lock_device_metadata(workspace_id, device_id)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        if !current.pin.permits_schema(&admission) {
            return Err(ApplicationError::ResourceNotFound);
        }
        if admission.role != WorkspaceRole::Admin {
            return Err(ApplicationError::Forbidden);
        }
        if current.revision != expected_revision {
            return Err(ApplicationError::StaleRevision);
        }
        if current.lifecycle == "ARCHIVED" {
            return Err(ApplicationError::DeviceArchived);
        }
        let revision_after = current
            .revision
            .checked_add(1)
            .ok_or(ApplicationError::Unavailable)?;
        let name = patch.name.clone().unwrap_or_else(|| current.name.clone());
        let room = patch.room.clone().unwrap_or_else(|| current.room.clone());
        let tags = patch.tags.clone().unwrap_or_else(|| current.tags.clone());
        let mut changed_fields = Vec::with_capacity(3);
        if name != current.name {
            changed_fields.push(DeviceMetadataField::Name);
        }
        if room != current.room {
            changed_fields.push(DeviceMetadataField::Room);
        }
        if tags != current.tags {
            changed_fields.push(DeviceMetadataField::Tags);
        }
        let no_op = changed_fields.is_empty();
        let observed_at = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, observed_at, false)
            .map_err(metadata_access_error)?;
        let updated_at = observed_at.max(current.updated_at + chrono::Duration::microseconds(1));
        transaction
            .update_device_metadata(
                workspace_id,
                device_id,
                expected_revision,
                &name,
                room.as_deref(),
                &tags,
                updated_at,
            )
            .await?;
        let device = transaction
            .device_detail(workspace_id, device_id)
            .await?
            .ok_or(ApplicationError::Unavailable)?;
        let template = transaction
            .pinned_schema(workspace_id, device.pin.template_version_id)
            .await?;
        self.verify_digest(&template)?;
        if template.workspace_id != workspace_id
            || template.template_version_id != device.pin.template_version_id
        {
            return Err(ApplicationError::Unavailable);
        }
        transaction
            .append_device_audit(AuditRecord {
                workspace_id: Some(workspace_id),
                actor_user_id: Some(principal.user_id()),
                session_id: Some(principal.session_id()),
                detail: AuditDetail::DeviceMetadataPatched {
                    device_id,
                    revision_before: current.revision,
                    revision_after,
                    changed_fields: changed_fields.clone(),
                    no_op,
                },
                client_type: principal.client_type(),
                correlation_id,
            })
            .await?;
        transaction
            .append_device_updated_intent(DeviceUpdatedIntent {
                event_id: Uuid::new_v4(),
                workspace_id,
                device_id,
                revision: revision_after,
                changed_fields,
                occurred_at: updated_at,
            })
            .await?;
        let snapshot_at = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, snapshot_at, false)?;
        transaction.commit_device().await?;
        Ok(DeviceDetailRead {
            device,
            template,
            snapshot_at,
        })
    }

    /**
     * Đọc device trong workspace hiện hành rồi mới kiểm assignment/Admin trước khi tải exact pin.
     *
     * # Input
     * Param: proof — session/context hiện hành của actor.
     * Param: `workspace_id` — tenant selector cần admission hiện hành.
     * Param: `device_id` — UUID không cấp quyền và không được dùng để tra cứu ngoài tenant.
     *
     * # Output
     * Device DTO source, snapshot immutable đúng pin và thời điểm đọc từ database.
     *
     * # Errors
     * Device thiếu, foreign hoặc không được assign cho USER đều trả `ResourceNotFound`.
     */
    pub async fn detail(
        &self,
        proof: &SessionProof,
        workspace_id: Uuid,
        device_id: Uuid,
    ) -> Result<DeviceDetailRead, ApplicationError> {
        let mut transaction = self.store.begin_device().await?;
        let locked = transaction.lock_device_actor(proof, None).await?;
        let principal =
            locked
                .session
                .authorize_actor(&locked.account, proof, locked.observed_at, false)?;
        let admission = transaction
            .lock_device_scope(workspace_id, principal.user_id())
            .await?
            .authorize(&principal, false)?;
        let device = transaction
            .device_detail(workspace_id, device_id)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        if !device.pin.permits_schema(&admission) {
            return Err(ApplicationError::ResourceNotFound);
        }
        let template = transaction
            .pinned_schema(workspace_id, device.pin.template_version_id)
            .await?;
        self.verify_digest(&template)?;
        if template.workspace_id != workspace_id
            || template.template_version_id != device.pin.template_version_id
        {
            return Err(ApplicationError::Unavailable);
        }
        let snapshot_at = transaction.device_now().await?;
        locked
            .session
            .authorize_actor(&locked.account, proof, snapshot_at, false)?;
        transaction.commit_device().await?;
        Ok(DeviceDetailRead {
            device,
            template,
            snapshot_at,
        })
    }
}
