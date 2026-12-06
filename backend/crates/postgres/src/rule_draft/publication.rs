//! Publication inactive 030-B, cùng transaction với CAS và effects.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::IdentityTransaction,
    rule_draft::{InactiveRulePublication, RulePublicationTransaction, RuleWriteError},
};
use iot_domain::{
    audit_write::{AuditDetail, RulePublicationAudit},
    identity::AuditRecord,
    rule_lifecycle::RuleStatus,
    rule_schedule::CalendarProfile,
    workspace::WorkspaceAdmission,
};
use uuid::Uuid;

use super::{DEFINITION_SQL, PgUnitOfWork, storage_error};

impl RulePublicationTransaction for PgUnitOfWork {
    /// Đọc definition và pin artifact thực cho biểu thức thời gian; giữ literal decimal exact.
    async fn publication_definition(
        &mut self,
        scope: &WorkspaceAdmission,
        rule: Uuid,
    ) -> Result<(String, Option<CalendarProfile>), RuleWriteError> {
        let (definition, needs_calendar) = sqlx::query_as::<_, (String, bool)>(&format!(
            r#"SELECT (jsonb_build_object('name',r.name) || {DEFINITION_SQL})::text,
                      d.trigger_type='SCHEDULE' OR jsonb_path_exists(d.condition_ast,'$.** ? (@.type == "TIME_WINDOW")')
               FROM rules r JOIN rule_drafts d USING (workspace_id,rule_id)
               WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3"#
        ))
        .bind(scope.workspace_id)
        .bind(rule)
        .bind(scope.user_id)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let calendar = needs_calendar
            .then(|| {
                crate::rule_calendar::current()
                    .map(|(_, profile)| profile)
                    .ok_or(ApplicationError::Unavailable)
            })
            .transpose()?;
        Ok((definition, calendar))
    }

    /// Ghi snapshot, CAS published pointer và audit/outbox trước khi application commit.
    async fn persist_inactive_publication(
        &mut self,
        publication: InactiveRulePublication<'_>,
    ) -> Result<DateTime<Utc>, RuleWriteError> {
        let workspace = publication.scope.workspace_id;
        let draft = publication.draft;
        let version = publication.version_id;
        let written_at = sqlx::query_scalar::<_, DateTime<Utc>>(
            "INSERT INTO rule_versions(workspace_id,rule_id,rule_version_id,version_number,
                trigger_type,trigger_config,condition_ast,schema_version,cooldown_seconds,priority,on_failure,
                content_digest,published_at,source_draft_revision,name_snapshot,
                calendar_policy_version,tzdb_version,tzdb_artifact_sha256)
             SELECT d.workspace_id,d.rule_id,$3,
                (SELECT COALESCE(max(v.version_number),0)+1 FROM rule_versions v
                 WHERE (v.workspace_id,v.rule_id)=(d.workspace_id,d.rule_id)),
                d.trigger_type,d.trigger_config || jsonb_build_object('type',d.trigger_type),
                d.condition_ast,d.schema_version,d.cooldown_seconds,d.priority,d.on_failure,
                $4,clock_timestamp(),r.draft_revision,r.name,$7,$8,$9
             FROM rule_drafts d JOIN rules r USING(workspace_id,rule_id)
             WHERE d.workspace_id=$1 AND d.rule_id=$2 AND r.owner_user_id=$5 AND r.revision=$6
             RETURNING published_at",
        )
        .bind(workspace).bind(draft.id).bind(version).bind(publication.digest.as_slice())
        .bind(publication.scope.user_id).bind(draft.revision)
        .bind(publication.calendar.map(|pin| pin.policy_version))
        .bind(publication.calendar.map(|pin| pin.tzdb_version))
        .bind(publication.calendar.map(|pin| pin.artifact_sha256))
        .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;

        // Dùng pin vừa được kiểm dưới khóa Device, không sao chép target template pin từ draft.
        for pin in &publication.pins {
            sqlx::query("INSERT INTO rule_version_references(workspace_id,rule_version_id,reference_path,
                         device_id,template_version_id,stream_key,reference_kind) VALUES($1,$2,$3,$4,$5,$6,$7)")
                .bind(workspace).bind(version).bind(&pin.path).bind(pin.device_id)
                .bind(pin.template_version).bind(&pin.stream).bind(pin.kind)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        }
        sqlx::query("INSERT INTO rule_version_actions(workspace_id,rule_version_id,action_position,
                action_definition_id,action_type,wait_seconds,target_device_id,target_template_version_id,
                target_stream_key,target_value,notification_config)
             SELECT a.workspace_id,$3,a.action_position,a.action_definition_id,a.action_type,a.wait_seconds,
                a.target_device_id,p.template_version_id,a.target_stream_key,a.target_value,
                CASE WHEN a.action_type='NOTIFY' THEN jsonb_build_object('message',a.notification_config->'message') END
             FROM rule_draft_actions a LEFT JOIN rule_version_references p ON p.workspace_id=a.workspace_id
                 AND p.rule_version_id=$3 AND p.reference_path='/actions/'||a.action_position
             WHERE a.workspace_id=$1 AND a.rule_id=$2")
            .bind(workspace).bind(draft.id).bind(version)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;

        let revision = sqlx::query_scalar::<_, i64>(
            "UPDATE rules SET published_rule_version_id=$5,lifecycle_status=$6,revision=revision+1,updated_at=$7
             WHERE workspace_id=$1 AND rule_id=$2 AND owner_user_id=$3 AND revision=$4
             RETURNING revision",
        )
        .bind(workspace).bind(draft.id).bind(publication.scope.user_id).bind(draft.revision)
        .bind(version).bind(publication.status.as_str()).bind(written_at)
        .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        persist_effects(self, publication, revision, written_at).await?;
        Ok(written_at)
    }
}

/// Lưu metadata audit hữu hạn và một occurrence v2 riêng với projection draft v1.
async fn persist_effects(
    transaction: &mut PgUnitOfWork,
    publication: InactiveRulePublication<'_>,
    revision: i64,
    written_at: DateTime<Utc>,
) -> Result<(), RuleWriteError> {
    let workspace = publication.scope.workspace_id;
    let draft = publication.draft;
    transaction
        .append_audit(AuditRecord {
            workspace_id: Some(workspace),
            actor_user_id: Some(publication.scope.user_id),
            session_id: Some(publication.principal.session_id()),
            correlation_id: publication.correlation_id,
            client_type: publication.principal.client_type(),
            detail: AuditDetail::RulePublished(RulePublicationAudit {
                rule_id: draft.id,
                revision_before: draft.revision,
                revision_after: revision,
                source_draft_revision: draft.draft_revision,
                published_before: draft.published_version_id,
                published_after: publication.version_id,
                status_before: if draft.status == "DRAFT" {
                    RuleStatus::Draft
                } else {
                    publication.status
                },
                status_after: publication.status,
                occurred_at: written_at,
            }),
        })
        .await
        .map_err(|_| RuleWriteError::AuditUnavailable)?;
    sqlx::query(r#"INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
        VALUES($1,$2,$3,'config.updated',2,jsonb_build_object(
            'eventId',$1::uuid,'type','config.updated','workspaceId',$2::uuid,'resourceId',$4::uuid,
            'revision',$5::bigint,'occurredAt',to_char($6::timestamptz AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'correlationId',$7::uuid,'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED',
                'operation','PUBLISHED','status',$8::text,'publishedVersionId',$9::uuid,'activeVersionId',$10::uuid)),$6)"#)
        .bind(Uuid::new_v4()).bind(workspace).bind(format!("rule:{}:{revision}",draft.id))
        .bind(draft.id).bind(revision).bind(written_at).bind(publication.correlation_id)
        .bind(publication.status.as_str()).bind(publication.version_id).bind(draft.active_version_id)
        .execute(&mut *transaction.transaction).await.map_err(storage_error)?;
    Ok(())
}
