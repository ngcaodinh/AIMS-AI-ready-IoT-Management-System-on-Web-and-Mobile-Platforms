//! DB adapter cho Event transition và occurrence; giữ scope xuyên mutation, audit và wake.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    event_mutation::{EventMutationSnapshot, EventMutationTransaction},
};
use iot_domain::{
    event::{EventOperation, EventState},
    workspace::{WorkspaceAdmission, WorkspaceRole},
};
use sqlx::{Row, postgres::PgRow};
use uuid::Uuid;

// Chỉ các cột DTO v1; đủ provenance giúp hàng legacy không bị đổi thành wire Event giả.
const COLUMNS: &str = "event_id,status,acknowledged_at,acknowledged_by_user_id,resolved_at,
    resolved_by_user_id,resolution_reason,revision,wire_updated_at";

impl EventMutationTransaction for PgUnitOfWork {
    /**
     * Giữ Event và kiểm quyền đúng nguồn trước mọi replay; có device thì chỉ dùng device policy.
     * Input: scope được authorize dưới workspace lock, event_id là selector chưa tin cậy.
     * Output: snapshot dưới khóa hoặc 404 cùng loại cho foreign, missing và chưa có provenance.
     */
    async fn lock_event_for_transition(
        &mut self,
        scope: &WorkspaceAdmission,
        event_id: Uuid,
    ) -> Result<EventMutationSnapshot, ApplicationError> {
        // Quyền dựa trên nguồn persisted cùng workspace; không đọc từ inbox hoặc role client.
        let sql = format!("SELECT {COLUMNS} FROM public.events e
            WHERE e.workspace_id=$1 AND e.event_id=$2 AND e.wire_event_type IS NOT NULL
              AND CASE WHEN e.source_device_id IS NOT NULL THEN EXISTS (
                  SELECT 1 FROM public.devices d WHERE (d.workspace_id,d.device_id)=(e.workspace_id,e.source_device_id)
                    AND ($4 OR d.owner_user_id=$3)
              ) ELSE EXISTS (
                  SELECT 1 FROM public.rules r WHERE (r.workspace_id,r.rule_id)=(e.workspace_id,e.source_rule_id)
                    AND r.owner_user_id=$3
              ) END
            FOR UPDATE OF e");
        let row = sqlx::query(&sql)
            .bind(scope.workspace_id)
            .bind(event_id)
            .bind(scope.user_id)
            .bind(scope.role == WorkspaceRole::Admin)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?
            .ok_or(ApplicationError::ResourceNotFound)?;
        decode_snapshot(&row)
    }

    /// Lấy server clock sau khi giữ khóa Event trước khi ghi actor và thời điểm transition.
    async fn event_transition_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /**
     * Ghi đúng cạnh hợp lệ đã chọn, giữ thông tin ACK nếu đang resolve từ ACKNOWLEDGED.
     * Input: scope/actor, snapshot before dưới khóa, operation typed và giờ DB đã kiểm phiên.
     * Output: projection mới và side effects bền vững trong cùng transaction của caller.
     */
    async fn stage_event_transition(
        &mut self,
        scope: &WorkspaceAdmission,
        before: &EventMutationSnapshot,
        operation: &EventOperation,
        now: DateTime<Utc>,
    ) -> Result<EventMutationSnapshot, ApplicationError> {
        let next = before
            .state
            .next(operation)
            .ok_or(ApplicationError::Unavailable)?;
        let (occurrence_type, public_type, reason) = match operation {
            EventOperation::Acknowledge => ("ACKNOWLEDGED", None, None),
            EventOperation::Resolve(reason) => {
                ("RESOLVED", Some("event.resolved"), Some(reason.as_str()))
            }
        };
        // CAS giữ first-write sau lock, không cập nhật bảng rule/episode hay notification.
        let sql = format!("UPDATE public.events SET
            status=$4,revision=revision+1,wire_updated_at=GREATEST(wire_updated_at,$5),
            acknowledged_at=CASE WHEN $4='ACKNOWLEDGED' THEN $5 ELSE acknowledged_at END,
            acknowledged_by_user_id=CASE WHEN $4='ACKNOWLEDGED' THEN $6 ELSE acknowledged_by_user_id END,
            resolved_at=CASE WHEN $4='RESOLVED' THEN $5 ELSE resolved_at END,
            resolved_by_user_id=CASE WHEN $4='RESOLVED' THEN $6 ELSE resolved_by_user_id END,
            resolution_reason=CASE WHEN $4='RESOLVED' THEN $7 ELSE resolution_reason END
            WHERE workspace_id=$1 AND event_id=$2 AND revision=$3 RETURNING {COLUMNS}");
        let now = now.max(before.updated_at);
        let row = sqlx::query(&sql)
            .bind(scope.workspace_id)
            .bind(before.event_id)
            .bind(before.revision)
            .bind(next.as_str())
            .bind(now)
            .bind(scope.user_id)
            .bind(reason)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        let snapshot = decode_snapshot(&row)?;
        self.stage_event_occurrence(
            scope.workspace_id,
            before.event_id,
            occurrence_type,
            public_type,
            now,
        )
        .await?;
        Ok(snapshot)
    }
}

impl PgUnitOfWork {
    /**
     * Chụp occurrence theo revision Event và đích webhook hiện tại, rồi ghi wake outbox cùng commit.
     * Input: workspace_id/event_id trỏ Event đã khóa, kind/public_type từ state graph, now là giờ DB.
     * Output: ID occurrence dùng chung cho dedupe và realtime, hoặc lỗi rollback toàn transition.
     */
    pub(crate) async fn stage_event_occurrence(
        &mut self,
        workspace_id: Uuid,
        event_id: Uuid,
        kind: &str,
        public_type: Option<&str>,
        now: DateTime<Utc>,
    ) -> Result<Uuid, ApplicationError> {
        let occurrence = Uuid::new_v4();
        // Webhook chỉ chụp metadata allowlist, không lấy text, lý do resolve hoặc secret.
        let inserted = sqlx::query(r#"INSERT INTO public.event_occurrences
            (workspace_id,occurrence_id,source_kind,event_id,event_revision,occurrence_type,
             public_event_type,occurred_at,committed_at,immutable_payload)
            SELECT e.workspace_id,$3,'EVENT',e.event_id,e.revision,$4,$5,e.wire_updated_at,$6,
                jsonb_build_object('resourceEventId',e.event_id,'deviceId',e.source_device_id,
                    'ruleId',e.source_rule_id,'severity',e.severity,'state',e.status,'eventRevision',e.revision,
                    'createdAt',to_char(e.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                    'resolvedAt',to_char(e.resolved_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
            FROM public.events e WHERE e.workspace_id=$1 AND e.event_id=$2"#)
            .bind(workspace_id).bind(event_id).bind(occurrence).bind(kind).bind(public_type).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if inserted.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }

        if let Some(public_type) = public_type {
            // Chụp policy hiện hành trong cùng statement. Worker chỉ tái kiểm để thu hẹp đích đã lưu.
            sqlx::query("INSERT INTO public.event_webhook_targets
                (workspace_id,occurrence_id,webhook_subscription_id,subscription_revision,endpoint_revision,
                 secret_version,owner_grant_generation,owner_authorization_version)
                SELECT e.workspace_id,$3,h.webhook_subscription_id,h.revision,h.endpoint_revision,
                    h.active_secret_version,m.current_grant_generation,m.authorization_version
                FROM public.events e JOIN public.webhook_subscriptions h USING(workspace_id)
                JOIN public.webhook_subscription_events filter USING(workspace_id,webhook_subscription_id)
                JOIN public.memberships m ON (m.workspace_id,m.user_id)=(h.workspace_id,h.owner_user_id)
                JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
                    =(m.workspace_id,m.user_id,m.current_grant_generation)
                JOIN public.users u ON u.user_id=m.user_id
                LEFT JOIN public.devices d ON (d.workspace_id,d.device_id)=(e.workspace_id,e.source_device_id)
                LEFT JOIN public.rules r ON (r.workspace_id,r.rule_id)=(e.workspace_id,e.source_rule_id)
                WHERE e.workspace_id=$1 AND e.event_id=$2 AND filter.event_type=$4
                  AND h.lifecycle_status='ACTIVE' AND h.endpoint_revision=h.verified_endpoint_revision
                  AND m.status='ACTIVE' AND g.revoked_at IS NULL AND u.account_status='ACTIVE'
                  AND CASE WHEN e.source_device_id IS NOT NULL THEN d.device_id IS NOT NULL
                      AND (m.role='ADMIN' OR d.owner_user_id=m.user_id)
                      ELSE r.owner_user_id=m.user_id END
                  AND (NOT EXISTS (SELECT 1 FROM public.webhook_subscription_devices f
                       WHERE (f.workspace_id,f.webhook_subscription_id)=(h.workspace_id,h.webhook_subscription_id))
                    OR EXISTS (SELECT 1 FROM public.webhook_subscription_devices f
                       WHERE (f.workspace_id,f.webhook_subscription_id,f.device_id)
                             =(h.workspace_id,h.webhook_subscription_id,e.source_device_id)))")
                .bind(workspace_id).bind(event_id).bind(occurrence).bind(public_type)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        }

        // Envelope realtime dùng ID occurrence; resourceId là Event không đổi qua revision.
        sqlx::query(r#"INSERT INTO public.outbox_events
            (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
            SELECT $3,e.workspace_id,'event:'||e.event_id||':'||e.revision,'event.updated',1,
                jsonb_build_object('eventId',$3::uuid,'type','event.updated','workspaceId',e.workspace_id,
                    'resourceId',e.event_id,'revision',e.revision,'occurredAt',
                    to_char(e.wire_updated_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                    'data',jsonb_build_object('state',e.status)), $4
            FROM public.events e WHERE e.workspace_id=$1 AND e.event_id=$2"#)
            .bind(workspace_id).bind(event_id).bind(occurrence).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query(
            "INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
            SELECT $1,code,$2 FROM unnest($3::text[]) AS consumers(code)",
        )
        .bind(occurrence)
        .bind(now)
        .bind(if public_type.is_some() {
            vec!["REALTIME_EVENT", "WEBHOOK_EVENT"]
        } else {
            vec!["REALTIME_EVENT"]
        })
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(occurrence)
    }
}

/// Giải snapshot v1 từ các cột scope đã lọc; status không thuộc state graph fail closed.
fn decode_snapshot(row: &PgRow) -> Result<EventMutationSnapshot, ApplicationError> {
    let state = row.try_get::<&str, _>("status").map_err(storage_error)?;
    Ok(EventMutationSnapshot {
        event_id: row.try_get("event_id").map_err(storage_error)?,
        state: EventState::from_storage(state).ok_or(ApplicationError::Unavailable)?,
        acknowledged_at: row.try_get("acknowledged_at").map_err(storage_error)?,
        acknowledged_by: row
            .try_get("acknowledged_by_user_id")
            .map_err(storage_error)?,
        resolved_at: row.try_get("resolved_at").map_err(storage_error)?,
        resolved_by: row.try_get("resolved_by_user_id").map_err(storage_error)?,
        resolution_reason: row.try_get("resolution_reason").map_err(storage_error)?,
        revision: row.try_get("revision").map_err(storage_error)?,
        updated_at: row.try_get("wire_updated_at").map_err(storage_error)?,
    })
}
