//! Ghi aggregate 023 cùng audit và outbox; lưu definition pin, không mở runtime.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::IdentityTransaction,
    rule_draft::{DraftSave, RuleDraftWriteTransaction, RuleRevision, RuleWriteError},
};
use iot_domain::{
    audit_write::{AuditDetail, RuleDraftAudit},
    identity::AuditRecord,
    workspace::WorkspaceAdmission,
};
use sqlx::{Row, types::Json};
use uuid::Uuid;

use super::{
    PgUnitOfWork, RuleAction, RuleDraftDefinition, RuleTrigger, storage_error,
    validation::{PinnedReference, validate},
};

impl RuleDraftWriteTransaction for PgUnitOfWork {
    type Pins = Vec<PinnedReference>;

    /// Khóa Rule dưới IAM; không dùng Admin như quyền đọc của owner.
    async fn lock_rule_revision(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> Result<Option<RuleRevision>, ApplicationError> {
        // Chỉ lấy cột phục vụ precondition, không giải mã nội dung draft trước kiểm revision.
        let row = sqlx::query(
            "SELECT revision,draft_revision,lifecycle_status='ARCHIVED' AS archived
             FROM rules WHERE workspace_id=$1 AND owner_user_id=$2 AND rule_id=$3 FOR UPDATE",
        )
        .bind(scope.workspace_id)
        .bind(scope.user_id)
        .bind(id)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        row.map(|row| {
            Ok(RuleRevision {
                revision: row.try_get("revision").map_err(storage_error)?,
                draft_revision: row.try_get("draft_revision").map_err(storage_error)?,
                archived: row.try_get("archived").map_err(storage_error)?,
            })
        })
        .transpose()
    }

    /// Giữ các Device/pin đã authorize đến cuối transaction để không lưu reference stale.
    async fn validate_draft(
        &mut self,
        scope: &WorkspaceAdmission,
        definition: &RuleDraftDefinition,
    ) -> Result<Self::Pins, RuleWriteError> {
        validate(self, scope, definition, None).await
    }

    /// Commit ở application; lỗi ở CAS, aggregate, audit hoặc outbox làm rollback toàn bộ.
    async fn persist_draft(
        &mut self,
        save: DraftSave<'_, RuleDraftDefinition, Self::Pins>,
    ) -> Result<DateTime<Utc>, RuleWriteError> {
        let scope = save.scope;
        let expected = save.before.as_ref().map(|before| before.revision);
        let (revision, draft_revision, saved_at) = if let Some(expected) = expected {
            // Predicate owner/tenant/revision vẫn bắt buộc dù row đã khóa; chỉ sửa cột của draft.
            sqlx::query_as::<_, (i64, i64, DateTime<Utc>)>(
                "UPDATE rules SET name=$5,revision=revision+1,draft_revision=draft_revision+1,updated_at=clock_timestamp()
                 WHERE workspace_id=$1 AND rule_id=$2 AND owner_user_id=$3 AND revision=$4 AND lifecycle_status<>'ARCHIVED'
                 RETURNING revision,draft_revision,updated_at",
            ).bind(scope.workspace_id).bind(save.rule_id).bind(scope.user_id).bind(expected).bind(&save.after.name)
                .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?
                .ok_or(ApplicationError::Unavailable)?
        } else {
            // ID do server tạo; trạng thái và revision sử dụng default DRAFT/1/1 của schema.
            sqlx::query_as::<_, (i64, i64, DateTime<Utc>)>(
                "INSERT INTO rules(workspace_id,rule_id,owner_user_id,name,created_at,updated_at)
                 VALUES($1,$2,$3,$4,statement_timestamp(),statement_timestamp())
                 RETURNING revision,draft_revision,updated_at",
            )
            .bind(scope.workspace_id)
            .bind(save.rule_id)
            .bind(scope.user_id)
            .bind(&save.after.name)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?
        };
        persist_definition(self, &save).await?;
        persist_effects(self, save, revision, draft_revision, saved_at).await?;
        Ok(saved_at)
    }
}

/**
 * Ghi nội dung canonical sau CAS, dùng cùng khóa scope cho parent/child.
 * Input: transaction vật lý của writer; save gồm nội dung và pins đã kiểm.
 * Output: mọi child cùng revision; lỗi trước commit hủy thay đổi.
 */
async fn persist_definition(
    transaction: &mut PgUnitOfWork,
    save: &DraftSave<'_, RuleDraftDefinition, Vec<PinnedReference>>,
) -> Result<(), RuleWriteError> {
    let definition = &save.after.definition;
    let workspace = save.scope.workspace_id;
    let id = save.rule_id;
    let trigger_type = match definition.trigger {
        RuleTrigger::Manual {} => "MANUAL",
        RuleTrigger::Threshold { .. } => "THRESHOLD",
        RuleTrigger::Schedule { .. } => "SCHEDULE",
        RuleTrigger::Connectivity { .. } => "CONNECTIVITY",
    };
    // Chỉ upsert phần draft; rule_versions và runtime không nằm trong câu lệnh.
    sqlx::query("INSERT INTO rule_drafts(workspace_id,rule_id,schema_version,trigger_type,trigger_config,condition_ast,priority,cooldown_seconds,on_failure)
        VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9)
        ON CONFLICT(workspace_id,rule_id) DO UPDATE SET schema_version=excluded.schema_version,trigger_type=excluded.trigger_type,
            trigger_config=excluded.trigger_config,condition_ast=excluded.condition_ast,priority=excluded.priority,
            cooldown_seconds=excluded.cooldown_seconds,on_failure=excluded.on_failure")
        .bind(workspace).bind(id).bind(definition.schema_version).bind(trigger_type)
        .bind(Json(&definition.trigger)).bind(Json(&definition.conditions)).bind(&definition.policy.priority)
        .bind(i32::from(definition.policy.cooldown_seconds)).bind(&definition.policy.on_failure)
        .execute(&mut *transaction.transaction).await.map_err(storage_error)?;
    if save.before.is_some() {
        // Thay dãy hoàn chỉnh theo scope giống template draft; CAS parent đã giữ row fence.
        for statement in [
            "DELETE FROM rule_draft_actions WHERE workspace_id=$1 AND rule_id=$2",
            "DELETE FROM rule_draft_references WHERE workspace_id=$1 AND rule_id=$2",
        ] {
            sqlx::query(statement)
                .bind(workspace)
                .bind(id)
                .execute(&mut *transaction.transaction)
                .await
                .map_err(storage_error)?;
        }
    }
    for (position, action) in definition.actions.iter().enumerate() {
        insert_action(transaction, workspace, id, position, action, &save.pins).await?;
    }
    for pin in &save.pins {
        // Reference path ổn định theo canonical AST; FK workspace + pin bảo vệ ngay cả khi application lỗi.
        sqlx::query("INSERT INTO rule_draft_references(workspace_id,rule_id,reference_path,device_id,template_version_id,stream_key,reference_kind)
                     VALUES($1,$2,$3,$4,$5,$6,$7)")
            .bind(workspace).bind(id).bind(&pin.path).bind(pin.device_id).bind(pin.template_version)
            .bind(&pin.stream).bind(pin.kind)
            .execute(&mut *transaction.transaction).await.map_err(storage_error)?;
    }
    Ok(())
}

/// Ánh xạ một action typed sang cột v1 theo index, giữ ID client và pin đã authorize.
async fn insert_action(
    transaction: &mut PgUnitOfWork,
    workspace: Uuid,
    rule_id: Uuid,
    position: usize,
    action: &RuleAction,
    pins: &[PinnedReference],
) -> Result<(), ApplicationError> {
    let position = i32::try_from(position).map_err(|_| ApplicationError::Unavailable)?;
    let (definition_id, kind, wait, target, version, stream, value, message) = match action {
        RuleAction::Wait { id, seconds } => (
            *id,
            "WAIT",
            Some(i32::from(*seconds)),
            None,
            None,
            None,
            None,
            None,
        ),
        RuleAction::Notify { id, message } => (
            *id,
            "NOTIFY",
            None,
            None,
            None,
            None,
            None,
            Some(message.as_str()),
        ),
        RuleAction::SetValue {
            id,
            device_id,
            stream,
            value,
        } => {
            let path = format!("/actions/{position}");
            let pin = pins
                .iter()
                .find(|pin| pin.path == path)
                .ok_or(ApplicationError::Unavailable)?;
            (
                *id,
                "SET_VALUE",
                None,
                Some(*device_id),
                Some(pin.template_version),
                Some(stream.as_str()),
                Some(Json(value)),
                None,
            )
        }
    };
    // Bind cấu hình, không nội suy tên stream hoặc message vào SQL.
    sqlx::query("INSERT INTO rule_draft_actions(workspace_id,rule_id,action_position,action_definition_id,action_type,wait_seconds,
        target_device_id,target_template_version_id,target_stream_key,target_value,notification_config)
        VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,CASE WHEN $11::text IS NOT NULL THEN jsonb_build_object('message',$11::text) END)")
        .bind(workspace).bind(rule_id).bind(position).bind(definition_id).bind(kind).bind(wait).bind(target).bind(version)
        .bind(stream).bind(value).bind(message).execute(&mut *transaction.transaction).await.map_err(storage_error)?;
    Ok(())
}

/// Stage đúng một audit và outbox cùng savedAt/correlation, không gửi thông báo trực tiếp.
async fn persist_effects(
    transaction: &mut PgUnitOfWork,
    save: DraftSave<'_, RuleDraftDefinition, Vec<PinnedReference>>,
    revision: i64,
    draft_revision: i64,
    saved_at: DateTime<Utc>,
) -> Result<(), RuleWriteError> {
    transaction
        .append_audit(AuditRecord {
            workspace_id: Some(save.scope.workspace_id),
            actor_user_id: Some(save.scope.user_id),
            session_id: Some(save.principal.session_id()),
            correlation_id: save.correlation_id,
            client_type: save.principal.client_type(),
            detail: AuditDetail::RuleDraftSaved(RuleDraftAudit {
                rule_id: save.rule_id,
                previous_revisions: save
                    .before
                    .map(|before| (before.revision, before.draft_revision)),
                revision,
                draft_revision,
                changed: save.changed,
                occurred_at: saved_at,
            }),
        })
        .await
        .map_err(|_| RuleWriteError::AuditUnavailable)?;
    append_rule_invalidation(
        transaction,
        save.scope.workspace_id,
        save.rule_id,
        revision,
        saved_at,
        save.correlation_id,
    )
    .await
}

/// Ghi đúng một invalidation theo revision đã commit; consumer kiểm lại owner trước khi gửi.
pub(crate) async fn append_rule_invalidation(
    transaction: &mut PgUnitOfWork,
    workspace: Uuid,
    rule: Uuid,
    revision: i64,
    occurred_at: DateTime<Utc>,
    correlation: Uuid,
) -> Result<(), RuleWriteError> {
    // Giữ payload tối thiểu của projection RULE v1 và bind mọi giá trị của mutation.
    sqlx::query("INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
                 VALUES($1,$2,$3,'config.updated',1,jsonb_build_object(
                   'eventId',$1::uuid,'type','config.updated','workspaceId',$2::uuid,'resourceId',$4::uuid,
                   'revision',$5::bigint,'occurredAt',to_char($6::timestamptz AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'),
                   'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED'),'correlationId',$7::uuid),$6)")
        .bind(Uuid::new_v4()).bind(workspace).bind(format!("rule:{rule}:{revision}"))
        .bind(rule).bind(revision).bind(occurred_at).bind(correlation)
        .execute(&mut *transaction.transaction).await.map_err(storage_error)?;
    Ok(())
}
