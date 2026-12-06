//! Dữ liệu Batch 3 được chiếu bằng allowlist SQL trước khi qua boundary HTTP.

use crate::{PgUnitOfWork, notifications::list_notifications, storage_error};
use chrono::{DateTime, TimeDelta, Utc};
use iot_application::{
    error::ApplicationError,
    notifications::NotificationSnapshot,
    workspace_reads::{
        ProjectionQuery, ProjectionRow, WorkspaceProjection, WorkspaceProjectionTransaction,
    },
};
use iot_domain::workspace::{WorkspaceAdmission, WorkspaceRole};
use sqlx::types::JsonValue;
use uuid::Uuid;

/// Hàng SQL đã chiếu DTO allowlist hoặc inbox typed để share serializer HTTP với detail và read.
pub enum PgProjectionPayload {
    Inbox(NotificationSnapshot),
    Metadata(JsonValue),
}

impl WorkspaceProjectionTransaction for PgUnitOfWork {
    type Payload = PgProjectionPayload;
    /// Chọn query tập trung theo projection, ghi nhận keyset từ dữ liệu thật đã được scope.
    async fn read_projection(
        &mut self,
        scope: &WorkspaceAdmission,
        query: &ProjectionQuery,
    ) -> Result<Vec<ProjectionRow<Self::Payload>>, ApplicationError> {
        let (before_at, before_id) = query.before.unzip();
        let rows: Vec<(Uuid, DateTime<Utc>, JsonValue)> = match query.kind {
            WorkspaceProjection::Inbox => return list_notifications(self, scope, query).await,
            WorkspaceProjection::Events => sqlx::query_as(EVENTS)
                .bind(scope.workspace_id)
                .bind(scope.user_id)
                .bind(scope.role == WorkspaceRole::Admin)
                .bind(query.from)
                .bind(query.to)
                .bind(before_at)
                .bind(before_id)
                .bind(query.limit)
                .bind(query.exact_id)
                .fetch_all(&mut *self.transaction)
                .await
                .map_err(storage_error)?,
            WorkspaceProjection::PushDeliveries => sqlx::query_as(PUSH_DELIVERIES)
                .bind(scope.workspace_id)
                .bind(query.from)
                .bind(query.to)
                .bind(before_at)
                .bind(before_id)
                .bind(query.status.as_deref())
                .bind(query.limit)
                .fetch_all(&mut *self.transaction)
                .await
                .map_err(storage_error)?,
            WorkspaceProjection::Audit => {
                // Cutoff hiện hành vẫn áp dụng khi cursor hết window retention trong lúc phân trang.
                let cutoff = self.projection_now().await? - TimeDelta::days(30);
                sqlx::query_as(AUDIT)
                    .bind(scope.workspace_id)
                    .bind(query.from.max(cutoff))
                    .bind(query.to)
                    .bind(before_at)
                    .bind(before_id)
                    .bind(query.limit)
                    .bind(query.actor_id)
                    .bind(query.action.as_deref())
                    .bind(query.resource_type.as_deref())
                    .bind(query.resource_id.map(|id| id.to_string()))
                    .bind(query.correlation_id)
                    .bind(query.include_rule_audit)
                    .fetch_all(&mut *self.transaction)
                    .await
                    .map_err(storage_error)?
            }
        };
        Ok(rows
            .into_iter()
            .map(|(id, created_at, body)| ProjectionRow {
                id,
                created_at,
                body: PgProjectionPayload::Metadata(body),
            })
            .collect())
    }
}

impl PgUnitOfWork {
    /// Lấy thời gian DB sau fence để áp retention trên page audit bằng cùng clock của writer.
    async fn projection_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }
}

// Chỉ trả Event có wire provenance đã commit; USER cần đúng owner nguồn, ADMIN không đọc rule riêng.
const EVENTS: &str = r#"
SELECT e.event_id,e.created_at,jsonb_build_object(
  'schemaVersion',1,'eventType',e.wire_event_type,'workspaceId',e.workspace_id,'eventId',e.event_id,
  'episodeKey',e.episode_key,'payloadHash',encode(e.wire_payload_digest,'hex'),'severity',e.severity,'state',e.status,
  'ruleId',e.source_rule_id,'deviceId',e.source_device_id,
  'createdAt',to_char(e.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'acknowledgedAt',to_char(e.acknowledged_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'acknowledgedBy',e.acknowledged_by_user_id,'resolvedBy',e.resolved_by_user_id,
  'resolvedAt',to_char(e.resolved_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'resolutionReason',e.resolution_reason,'revision',e.revision,
  'updatedAt',to_char(e.wire_updated_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
FROM events e
LEFT JOIN devices d ON (d.workspace_id,d.device_id)=(e.workspace_id,e.source_device_id)
LEFT JOIN rules r ON (r.workspace_id,r.rule_id)=(e.workspace_id,e.source_rule_id)
WHERE e.workspace_id=$1 AND e.wire_event_type IS NOT NULL
  AND (e.source_kind='DEVICE' AND d.device_id IS NOT NULL AND ($3 OR d.owner_user_id=$2)
    OR e.source_kind='RULE' AND r.owner_user_id=$2)
  AND e.created_at >= $4 AND e.created_at < $5
  AND ($6::timestamptz IS NULL OR (e.created_at,e.event_id)<($6,$7))
  AND ($9::uuid IS NULL OR e.event_id=$9)
ORDER BY e.created_at DESC,e.event_id DESC LIMIT $8
"#;

// Diagnostic không SELECT recipient/token/provider message. Phân trang parent trước aggregate attempts đúng tenant.
const PUSH_DELIVERIES: &str = r#"
WITH page AS (
  SELECT push_delivery_id,workspace_id,state,created_at,expires_at,next_attempt_at,
         diagnostic_updated_at,diagnostic_revision,diagnostic_reason_code
  FROM push_deliveries
  WHERE workspace_id=$1 AND diagnostic_revision IS NOT NULL
    AND created_at >= GREATEST($2,clock_timestamp()-interval '30 days') AND created_at < $3
    AND ($4::timestamptz IS NULL OR (created_at,push_delivery_id)<($4,$5))
    AND ($6::text IS NULL OR state=$6)
  ORDER BY created_at DESC,push_delivery_id DESC LIMIT $7
)
SELECT p.push_delivery_id,p.created_at,jsonb_build_object(
  'deliveryId',p.push_delivery_id,'workspaceId',p.workspace_id,'status',p.state,
  'reasonCode',CASE WHEN p.diagnostic_reason_code IN
    ('SUPPRESSED_PERMISSION','SUPPRESSED_PREFERENCE','INSTALLATION_REBOUND','SESSION_REVOKED',
     'TOKEN_DISABLED','WORKSPACE_UNAVAILABLE','NOTIFICATION_UNAVAILABLE','TOKEN_INVALID','PAYLOAD_INVALID',
     'PROVIDER_CONFIGURATION','ATTEMPTS_EXHAUSTED','ATTEMPT_RESULT_UNKNOWN','EXPIRED',
     'RATE_LIMITED','PROVIDER_UNAVAILABLE','PROVIDER_PROTOCOL_ERROR','PROVIDER_TIMEOUT')
    THEN p.diagnostic_reason_code END,
  'createdAt',to_char(p.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'expiresAt',to_char(p.expires_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'nextAttemptAt',to_char(p.next_attempt_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'updatedAt',to_char(p.diagnostic_updated_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'revision',p.diagnostic_revision,
  'attemptCount',attempts.attempt_count,'attempts',COALESCE(attempts.items,'[]'::jsonb))
FROM page p CROSS JOIN LATERAL (
 SELECT count(*) AS attempt_count,jsonb_agg(jsonb_build_object(
   'attemptNo',a.attempt_number,
   'startedAt',to_char(a.intent_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'finishedAt',to_char(a.observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'httpStatus',a.diagnostic_http_status,'latencyMs',a.diagnostic_latency_ms,
   'errorCode',CASE WHEN a.diagnostic_error_code IN
     ('TOKEN_INVALID','PAYLOAD_INVALID','PROVIDER_CONFIGURATION','ATTEMPT_RESULT_UNKNOWN',
      'RATE_LIMITED','PROVIDER_UNAVAILABLE','PROVIDER_PROTOCOL_ERROR','PROVIDER_TIMEOUT')
     THEN a.diagnostic_error_code END,
   'resultKnown',a.outcome NOT IN ('INTENT','UNKNOWN')) ORDER BY a.attempt_number) AS items
 FROM push_delivery_attempts a
 WHERE (a.workspace_id,a.push_delivery_id)=(p.workspace_id,p.push_delivery_id)
) attempts ORDER BY p.created_at DESC,p.push_delivery_id DESC
"#;

// Chỉ nhận bộ action/resource/reason/entry point của writer đã khai báo provenance khi commit.
const AUDIT: &str = r#"
SELECT a.audit_event_id,a.created_at,jsonb_strip_nulls(jsonb_build_object(
  'schemaVersion',1,'id',a.audit_event_id,'workspaceId',a.workspace_id,'actorType','USER',
  'actorId',a.actor_user_id,'action',a.event_type,'resourceType',a.resource_type,'resourceId',a.resource_id,
  'phase','MUTATION','result','COMMITTED','reasonCode',a.reason_code,
  'revisionBefore',CASE WHEN jsonb_typeof(a.redacted_diff->'revision_before')='number'
      THEN a.redacted_diff->'revision_before' END,
  'revisionAfter',CASE WHEN jsonb_typeof(a.redacted_diff->'revision_after')='number'
      THEN a.redacted_diff->'revision_after' END,
  'changes',CASE WHEN a.event_type='WORKSPACE_PUSH_PREFERENCE_CHANGED' THEN
      (CASE WHEN a.redacted_diff->'diff' ? 'pushEnabled' THEN '[{"field":"pushEnabled"}]'::jsonb ELSE '[]'::jsonb END)
      || (CASE WHEN a.redacted_diff->'diff' ? 'minSeverity' THEN '[{"field":"minSeverity"}]'::jsonb ELSE '[]'::jsonb END)
      WHEN a.event_type IN ('RULE_DRAFT_CREATED','RULE_DRAFT_CHANGED') THEN
        (SELECT coalesce(jsonb_agg(jsonb_build_object('field',field) ORDER BY position),'[]'::jsonb)
         FROM unnest(ARRAY['name','trigger','conditions','actions','policy']) WITH ORDINALITY AS allowed(field,position)
         WHERE a.redacted_diff->'diff' @> jsonb_build_array(allowed.field))
      WHEN a.event_type='RULE_PUBLISHED' THEN
        '[{"field":"publishedVersionId"}]'::jsonb ||
        CASE WHEN a.redacted_diff->'diff' @> '[{"path":"status"}]'::jsonb
             THEN '[{"field":"status"}]'::jsonb ELSE '[]'::jsonb END
      ELSE '[]'::jsonb END,
  'links','[]'::jsonb,
  'occurredAt',to_char(a.occurred_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'createdAt',to_char(a.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'correlationId',a.correlation_id,'entryPoint',a.redacted_diff->>'entry_point'))
FROM audit_events a
WHERE a.workspace_id=$1 AND a.created_at >= $2 AND a.created_at < $3
 AND a.redacted_diff @> '{"http_projection_version":1,"actor_type":"USER","phase":"MUTATION","result":"COMMITTED"}'::jsonb
 AND a.actor_user_id IS NOT NULL AND a.outcome='SUCCESS'
 AND a.resource_id ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
 AND ((a.event_type,a.resource_type,a.reason_code,a.redacted_diff->>'entry_point')=
        ('WORKSPACE_PUSH_PREFERENCE_CHANGED','MEMBERSHIP','SELF_PUSH_PREFERENCE_CHANGED','PATCH /api/v1/me/workspace-notification-preferences')
   OR (a.event_type,a.resource_type,a.reason_code,a.redacted_diff->>'entry_point')=
        ('NOTIFICATION_READ','NOTIFICATION','SELF_NOTIFICATION_READ','POST /api/v1/notifications/{id}/read')
   OR ($12::boolean AND (a.event_type,a.resource_type,a.reason_code,a.redacted_diff->>'entry_point') IN (
        ('RULE_DRAFT_CREATED','RULE','RULE_DRAFT_CREATED','POST /api/v1/rules'),
        ('RULE_DRAFT_CHANGED','RULE','RULE_DRAFT_CHANGED','PATCH /api/v1/rules/{id}/draft'),
        ('RULE_PUBLISHED','RULE','RULE_PUBLISHED','POST /api/v1/rules/{id}/publish'))))
 AND ($4::timestamptz IS NULL OR (a.created_at,a.audit_event_id)<($4,$5))
 AND ($7::uuid IS NULL OR a.actor_user_id=$7)
 AND ($8::text IS NULL OR a.event_type=$8)
 AND ($9::text IS NULL OR a.resource_type=$9)
 AND ($10::text IS NULL OR a.resource_id=$10)
 AND ($11::uuid IS NULL OR a.correlation_id=$11)
ORDER BY a.created_at DESC,a.audit_event_id DESC LIMIT $6
"#;
