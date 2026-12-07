//! FEAT-TN-037: Event, Inbox, đích đóng băng và wake trong transaction nguồn.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::error::ApplicationError;
use iot_domain::event::{EventSourcePolicy, render_rule_event_message};
use sqlx::Row;
use uuid::Uuid;

/// Identity từ source đã xác thực, do action worker hoặc rate admission giữ cùng lock transaction.
pub(crate) enum RuleEventIntent<'a> {
    Notify {
        rule_version: Uuid,
        trigger_episode: &'a str,
        execution: Uuid,
        action: Uuid,
        rule_name: &'a str,
        template: &'a str,
    },
    RateLimited {
        kind: iot_domain::rule_execution::ExecutionRateKind,
        generation: i64,
    },
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum EventProductionError {
    MessageInvalid,
    EpisodeConflict,
    Dependency(ApplicationError),
}

impl From<ApplicationError> for EventProductionError {
    /// Giữ lỗi dependency/rollback đã lọc, phân biệt với lỗi message hoặc conflict của episode.
    fn from(error: ApplicationError) -> Self {
        Self::Dependency(error)
    }
}

pub(crate) struct EventCommitReceipt {
    pub event_id: Uuid,
    pub notification_id: Option<Uuid>,
}

impl PgUnitOfWork {
    /**
     * Ghi source clear theo episode đã xác minh; chạy dưới fence producer của threshold/connectivity.
     * Input: workspace/rule/version và stable trigger episode từ nguồn, cleared_at là clock nguồn đã commit.
     * Output: giữ first clear, resolve Event còn mở nếu đã materialize, không mở thêm Inbox hoặc rearm.
     */
    pub(crate) async fn stage_rule_episode_clear(
        &mut self,
        workspace: Uuid,
        rule: Uuid,
        version: Uuid,
        trigger_episode: &str,
        cleared_at: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        if trigger_episode.is_empty() || trigger_episode.contains('\0') {
            return Err(ApplicationError::InvalidInput);
        }
        let key = format!("RULE:{workspace}:{version}:{trigger_episode}");
        self.lock_event_episode(workspace, &key).await?;
        // Durable clear giữ lần đầu; FK version-rule được đối chiếu trong cùng tenant trước khi stage.
        let clear: Option<DateTime<Utc>> = sqlx::query_scalar("INSERT INTO public.event_episode_clears
            (workspace_id,episode_key,cleared_at) SELECT workspace_id,$4,$5 FROM public.rule_versions
            WHERE workspace_id=$1 AND rule_id=$2 AND rule_version_id=$3
            ON CONFLICT(workspace_id,episode_key) DO NOTHING RETURNING cleared_at")
            .bind(workspace).bind(rule).bind(version).bind(&key).bind(cleared_at)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(clear) = clear else {
            return Ok(());
        };
        // Cùng khóa Event/CAS với manual resolve; không ghi đè người thắng hoặc thay đổi RuleRuntime.
        let event: Option<(Uuid, DateTime<Utc>)> = sqlx::query_as("UPDATE public.events SET status='RESOLVED',
            resolved_at=$4,wire_updated_at=GREATEST(wire_updated_at,$4,clock_timestamp()),revision=revision+1
            WHERE workspace_id=$1 AND source_rule_id=$2 AND episode_key=$3 AND wire_payload_digest IS NOT NULL
              AND status IN ('OPEN','ACKNOWLEDGED') RETURNING event_id,wire_updated_at")
            .bind(workspace).bind(rule).bind(&key).bind(clear)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        if let Some((event, committed_at)) = event {
            self.stage_event_occurrence(
                workspace,
                event,
                "RESOLVED",
                Some("event.resolved"),
                committed_at,
            )
            .await?;
        }
        Ok(())
    }

    /**
     * Stage một Rule Event dưới fence của source và khóa episode, cả duplicate và clear dùng cùng key.
     * Input: workspace_id/rule_id và intent đã xác minh từ transaction runtime; now là clock server.
     * Output: ID Event/Inbox cũ hoặc mới. Caller commit cùng kết quả action; lỗi phải rollback cả hai.
     */
    pub(crate) async fn stage_rule_event(
        &mut self,
        workspace_id: Uuid,
        rule_id: Uuid,
        intent: RuleEventIntent<'_>,
        now: DateTime<Utc>,
    ) -> Result<EventCommitReceipt, EventProductionError> {
        let (key, policy, message, execution, action, version) = match intent {
            RuleEventIntent::Notify {
                rule_version,
                trigger_episode,
                execution,
                action,
                rule_name,
                template,
            } => {
                if trigger_episode.is_empty() || trigger_episode.contains('\0') {
                    return Err(ApplicationError::InvalidInput.into());
                }
                (
                    format!("RULE:{workspace_id}:{rule_version}:{trigger_episode}"),
                    EventSourcePolicy::RuleNotify,
                    render_rule_event_message(template, rule_name, execution)
                        .map_err(|_| EventProductionError::MessageInvalid)?,
                    Some(execution),
                    Some(action),
                    Some(rule_version),
                )
            }
            RuleEventIntent::RateLimited { kind, generation } => {
                if generation <= 0 {
                    return Err(ApplicationError::InvalidInput.into());
                }
                let kind = match kind {
                    iot_domain::rule_execution::ExecutionRateKind::Execution => "EXECUTION",
                    iot_domain::rule_execution::ExecutionRateKind::Command => "COMMAND",
                };
                (
                    format!(
                        "DIAGNOSTIC:{workspace_id}:{rule_id}:RULE_RATE_LIMITED:{kind}:{generation}"
                    ),
                    EventSourcePolicy::RuleRateLimited,
                    "Rule disabled after reaching its execution or command frequency limit."
                        .to_owned(),
                    None,
                    None,
                    None,
                )
            }
        };
        let (event_type, severity) = policy.projection();
        let severity = severity.as_str();
        self.lock_event_episode(workspace_id, &key).await?;
        // Chỉ hash dữ liệu tạo bất biến đã bind; JSONB canonical tại storage v1 giữ digest qua retry.
        let digest: Vec<u8> = sqlx::query_scalar(
            "SELECT sha256(convert_to(jsonb_build_object(
              'sourceType','RULE','sourceId',$1::uuid,'eventType',$2::text,
              'severity',$3::text,'text',$4::text)::text,'UTF8'))",
        )
        .bind(rule_id)
        .bind(event_type)
        .bind(severity)
        .bind(&message)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;

        // Hàng legacy trùng key không có digest thì không nhận là replay hợp lệ.
        let previous = sqlx::query(
            "SELECT e.event_id,e.wire_payload_digest,e.notify_action_id,e.notify_execution_id,
              n.notification_id FROM public.events e LEFT JOIN public.notifications n
                ON (n.workspace_id,n.event_id)=(e.workspace_id,e.event_id) AND n.kind='EVENT'
              WHERE e.workspace_id=$1 AND e.source_rule_id=$2 AND e.episode_key=$3",
        )
        .bind(workspace_id)
        .bind(rule_id)
        .bind(&key)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if let Some(previous) = previous {
            if previous
                .try_get::<Option<Vec<u8>>, _>("wire_payload_digest")
                .map_err(storage_error)?
                .as_ref()
                != Some(&digest)
                || previous
                    .try_get::<Option<Uuid>, _>("notify_execution_id")
                    .map_err(storage_error)?
                    != execution
                || previous
                    .try_get::<Option<Uuid>, _>("notify_action_id")
                    .map_err(storage_error)?
                    != action
            {
                return Err(EventProductionError::EpisodeConflict);
            }
            return Ok(EventCommitReceipt {
                event_id: previous.try_get("event_id").map_err(storage_error)?,
                notification_id: previous.try_get("notification_id").map_err(storage_error)?,
            });
        }

        // Kiểm execution/action/rule_version thật khi nguồn là NOTIFY; không tin identity từ JSON.
        let event_id = Uuid::new_v4();
        let (recipient, cleared_at): (Option<Uuid>, Option<DateTime<Utc>>) = sqlx::query_as(
            "WITH source AS (
                SELECT r.workspace_id,r.rule_id,CASE WHEN w.status='ACTIVE'
                   AND m.status='ACTIVE' AND g.revoked_at IS NULL AND u.account_status='ACTIVE'
                   AND NOT u.must_change_password THEN r.owner_user_id END AS recipient,
                   c.cleared_at
                FROM public.rules r JOIN public.workspaces w USING(workspace_id)
                JOIN public.memberships m ON (m.workspace_id,m.user_id)=(r.workspace_id,r.owner_user_id)
                JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
                    =(m.workspace_id,m.user_id,m.current_grant_generation)
                JOIN public.users u ON u.user_id=m.user_id
                LEFT JOIN public.event_episode_clears c ON (c.workspace_id,c.episode_key)=(r.workspace_id,$4)
                WHERE r.workspace_id=$1 AND r.rule_id=$2 AND ($9::uuid IS NULL OR EXISTS (
                    SELECT 1 FROM public.rule_executions e JOIN public.action_executions a
                        USING(workspace_id,rule_execution_id,rule_version_id)
                    JOIN public.rule_version_actions def USING(workspace_id,rule_version_id,action_position)
                    WHERE (e.workspace_id,e.rule_id,e.rule_version_id,e.rule_execution_id)
                        =(r.workspace_id,r.rule_id,$11,$9) AND a.action_execution_id=$10 AND def.action_type='NOTIFY'
                  ))
             ), stored AS (
                INSERT INTO public.events (workspace_id,event_id,source_kind,source_rule_id,episode_key,severity,
                    status,title,safe_message,created_at,resolved_at,wire_event_type,wire_payload_digest,wire_updated_at,
                    recipient_decision,notify_execution_id,notify_action_id)
                SELECT workspace_id,$3,'RULE',rule_id,$4,$5,
                    CASE WHEN cleared_at IS NULL THEN 'OPEN' ELSE 'RESOLVED' END,$6,$7,$8,cleared_at,$6,$12,$8,
                    CASE WHEN recipient IS NULL THEN 'SUPPRESSED_PERMISSION' ELSE 'INBOX_COMMITTED' END,$9,$10
                FROM source RETURNING workspace_id
             ) SELECT source.recipient,source.cleared_at FROM source JOIN stored USING(workspace_id)"
        ).bind(workspace_id).bind(rule_id).bind(event_id).bind(&key).bind(severity).bind(event_type)
            .bind(&message).bind(now).bind(execution).bind(action).bind(version).bind(digest)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;

        let notification_id = if let Some(recipient) = recipient {
            Some(
                self.stage_event_inbox(workspace_id, event_id, recipient, now)
                    .await?,
            )
        } else {
            None
        };
        let (kind, public_type) = if cleared_at.is_some() {
            ("RESOLVED", "event.resolved")
        } else {
            ("CREATED", "event.opened")
        };
        self.stage_event_occurrence(workspace_id, event_id, kind, Some(public_type), now)
            .await?;
        Ok(EventCommitReceipt {
            event_id,
            notification_id,
        })
    }

    /// Serialize clear và materialization của đúng một episode; collision chỉ tăng chờ, không đổi identity.
    async fn lock_event_episode(
        &mut self,
        workspace_id: Uuid,
        key: &str,
    ) -> Result<(), ApplicationError> {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended('event-episode:'||$1::uuid::text||':'||$2::text,0))")
            .bind(workspace_id).bind(key).execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }

    /**
     * Ghi inbox recipient và đích push theo installation/session/binding được đóng băng cùng commit.
     * Input: Event và recipient đã xác minh cùng tenant, now là mốc tạo và expiry của delivery.
     * Output: ID mục Inbox; preference/permission push chỉ đổi delivery state.
     */
    async fn stage_event_inbox(
        &mut self,
        workspace_id: Uuid,
        event_id: Uuid,
        recipient: Uuid,
        now: DateTime<Utc>,
    ) -> Result<Uuid, ApplicationError> {
        let notification_id = Uuid::new_v4();
        let occurrence_id = Uuid::new_v4();
        // Inbox và wake recipient không phụ thuộc installation, preference hoặc provider.
        sqlx::query(r#"WITH inbox AS (
                INSERT INTO public.notifications(workspace_id,notification_id,recipient_user_id,kind,event_id,target_type,created_at)
                VALUES($1,$2,$3,'EVENT',$4,'EVENT',$5) RETURNING notification_id
            ), wake AS (
                INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
                SELECT $6,$1,'notification-created:'||notification_id,'notification.created',1,
                   jsonb_build_object('eventId',$6::uuid,'type','notification.created','workspaceId',$1::uuid,
                     'resourceId',notification_id,'revision',1,'occurredAt',
                     to_char($5::timestamptz AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                     'data',jsonb_build_object('schemaVersion',1,'notificationId',notification_id,'eventId',$4::uuid,
                       'recipientId',$3::uuid,'kind','EVENT')), $5
                FROM inbox RETURNING outbox_event_id
            ) INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
              SELECT outbox_event_id,'REALTIME_NOTIFICATION_RECIPIENT',$5 FROM wake"#)
            .bind(workspace_id).bind(notification_id).bind(recipient).bind(event_id).bind(now).bind(occurrence_id)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;

        // Cùng source commit tạo target thật hoặc suppression. Consumer kiểm lại quyền và binding trước gửi.
        sqlx::query("WITH target AS (
                SELECT i.installation_id,i.binding_generation,i.active_session_id,
                    CASE WHEN NOT coalesce(p.enabled,false) OR (p.minimum_severity='WARNING' AND e.severity='INFO')
                           OR (p.minimum_severity='CRITICAL' AND e.severity<>'CRITICAL') THEN 'SUPPRESSED_PREFERENCE'
                         WHEN i.permission_state<>'GRANTED' THEN 'SUPPRESSED_PERMISSION'
                         WHEN NOT i.enabled OR i.token_digest IS NULL OR i.token_invalidated_at IS NOT NULL THEN 'TOKEN_DISABLED'
                    END AS suppression
                FROM public.events e JOIN public.push_installations i ON i.active_user_id=$3
                JOIN public.sessions s ON (s.user_id,s.session_id)=(i.active_user_id,i.active_session_id)
                LEFT JOIN public.workspace_notification_preferences p ON (p.workspace_id,p.user_id)=(e.workspace_id,$3)
                WHERE e.workspace_id=$1 AND e.event_id=$4 AND i.binding_generation>0 AND s.client_type='ANDROID'
                  AND NOT s.limited AND s.revoked_at IS NULL AND s.expires_at>$5
             ), delivery AS (
                INSERT INTO public.push_deliveries(workspace_id,push_delivery_id,notification_id,installation_id,
                    recipient_user_id,binding_generation,active_session_id_snapshot,state,created_at,expires_at,
                    terminal_at,next_attempt_at,diagnostic_revision,diagnostic_updated_at,diagnostic_reason_code)
                SELECT $1,gen_random_uuid(),$2,installation_id,$3,binding_generation,active_session_id,
                    CASE WHEN suppression IS NULL THEN 'PENDING' ELSE 'SUPPRESSED' END,$5,$5::timestamptz+interval '1 hour',
                    CASE WHEN suppression IS NOT NULL THEN $5 END,CASE WHEN suppression IS NULL THEN $5 END,1,$5,suppression
                FROM target RETURNING push_delivery_id,state
             ), wake AS (
                INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
                SELECT gen_random_uuid(),$1,'push-delivery:'||push_delivery_id,'PUSH_DELIVERY_QUEUED',1,
                    jsonb_build_object('workspaceId',$1::uuid,'deliveryId',push_delivery_id),$5
                FROM delivery WHERE state='PENDING' RETURNING outbox_event_id
             ) INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
                SELECT outbox_event_id,'PUSH_DELIVERY',$5 FROM wake")
            .bind(workspace_id).bind(notification_id).bind(recipient).bind(event_id).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(notification_id)
    }
}
