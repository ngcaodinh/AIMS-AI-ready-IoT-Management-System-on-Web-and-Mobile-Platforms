//! Đọc provenance FEAT027 từ occurrence outbox FEAT009 và journal transition đã commit.

use chrono::{DateTime, Utc};
use iot_application::error::ApplicationError;
use iot_domain::{rule_condition::Connectivity, rule_connectivity::ConnectivityTransition};
use serde::Deserialize;
use sqlx::{Row, types::Json};
use uuid::Uuid;

use crate::{PgIdentityStore, storage_error};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ConnectivitySourceReason {
    Normal,
    OtaMaintenance,
}

/// Input semantic từ source committed; maintenance job chỉ là provenance, chưa phải guard epoch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommittedConnectivitySource {
    pub transition_id: Uuid,
    pub transition: ConnectivityTransition,
    pub reason: ConnectivitySourceReason,
    pub maintenance_job_id: Option<Uuid>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
enum SourceState {
    Online,
    Offline,
    Unknown,
}

impl From<SourceState> for Connectivity {
    /// Dùng cùng enum domain cho IF và trigger; Unknown được giữ nguyên cho kiểm hướng.
    fn from(state: SourceState) -> Self {
        match state {
            SourceState::Online => Self::Online,
            SourceState::Offline => Self::Offline,
            SourceState::Unknown => Self::Unknown,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PresencePayload {
    workspace_id: Uuid,
    device_id: Uuid,
    transition_id: Uuid,
    presence_version: i64,
    from: SourceState,
    to: SourceState,
    occurred_at: DateTime<Utc>,
    last_seen: DateTime<Utc>,
    reason: ConnectivitySourceReason,
    maintenance_job_id: Option<Uuid>,
}

impl PgIdentityStore {
    /**
     * Đọc occurrence đã commit để giữ nguyên identity, thời gian và provenance khi retry.
     * Input
     * Param: workspace_id — tenant đã resolve từ pipeline nội bộ.
     * Param: event_id — ID occurrence nhận từ pipeline, không nhận WS/webhook payload.
     * Output: nguồn semantic nếu tồn tại và khớp ledger; không claim/ACK hoặc cấp quyền admission.
     * # Errors
     * Metadata không hợp lệ, journal không khớp hoặc lỗi lưu trữ làm adapter fail closed.
     */
    pub async fn read_committed_connectivity_source(
        &self,
        workspace_id: Uuid,
        event_id: Uuid,
    ) -> Result<Option<CommittedConnectivitySource>, ApplicationError> {
        read_source(&self.pool, workspace_id, event_id).await
    }
}

/// Đọc cùng projection journal/outbox qua pool hoặc transaction decision đã giữ khóa.
pub(crate) async fn read_source(
    executor: impl sqlx::PgExecutor<'_>,
    workspace_id: Uuid,
    event_id: Uuid,
) -> Result<Option<CommittedConnectivitySource>, ApplicationError> {
    // Cùng snapshot, PK outbox và unique transition ID giữ kết quả trong đúng tenant.
    let row = sqlx::query(
            "SELECT e.event_key,e.payload,e.payload ? 'maintenanceJobId' AS has_maintenance_key,
                    t.device_id,t.transition_sequence,t.from_state,t.to_state,t.observed_at
             FROM public.outbox_events e
             LEFT JOIN public.connectivity_transitions t ON t.workspace_id=e.workspace_id
                AND t.transition_id=CASE WHEN e.payload->>'transitionId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                                         THEN (e.payload->>'transitionId')::uuid END
             WHERE e.workspace_id=$1 AND e.outbox_event_id=$2
               AND e.event_type='device.presence.changed' AND e.payload_schema_version=1",
        )
        .bind(workspace_id)
        .bind(event_id)
        .fetch_optional(executor)
        .await
        .map_err(storage_error)?;
    row.map(|row| {
        let Json(event) = row
            .try_get::<Json<PresencePayload>, _>("payload")
            .map_err(storage_error)?;
        let journal = (
            row.try_get::<Option<Uuid>, _>("device_id")
                .map_err(storage_error)?,
            row.try_get::<Option<i64>, _>("transition_sequence")
                .map_err(storage_error)?,
            row.try_get::<Option<&str>, _>("from_state")
                .map_err(storage_error)?,
            row.try_get::<Option<&str>, _>("to_state")
                .map_err(storage_error)?,
            row.try_get::<Option<DateTime<Utc>>, _>("observed_at")
                .map_err(storage_error)?,
        );
        let direction = match (event.from, event.to) {
            (SourceState::Online, SourceState::Offline) => ("ONLINE", "OFFLINE"),
            (SourceState::Offline, SourceState::Online) => ("OFFLINE", "ONLINE"),
            (SourceState::Unknown, SourceState::Online) => ("UNKNOWN", "ONLINE"),
            _ => return Err(ApplicationError::Unavailable),
        };
        let event_key: &str = row.try_get("event_key").map_err(storage_error)?;
        let has_maintenance_key: bool =
            row.try_get("has_maintenance_key").map_err(storage_error)?;
        if event.workspace_id != workspace_id
            || event.device_id.is_nil()
            || event.transition_id.is_nil()
            || event.presence_version <= 0
            || !has_maintenance_key
            || event.maintenance_job_id.is_some_and(|id| id.is_nil())
            || event_key != format!("device.presence.changed:{}", event.transition_id)
            || journal
                != (
                    Some(event.device_id),
                    Some(event.presence_version),
                    Some(direction.0),
                    Some(direction.1),
                    Some(event.occurred_at),
                )
        {
            return Err(ApplicationError::Unavailable);
        }
        // lastSeen thuộc schema gốc nhưng không thay occurredAt của transition.
        let _last_seen = event.last_seen;
        Ok(CommittedConnectivitySource {
            transition_id: event.transition_id,
            transition: ConnectivityTransition {
                workspace_id,
                device_id: event.device_id,
                from: event.from.into(),
                to: event.to.into(),
                occurred_at: event.occurred_at,
                presence_version: event.presence_version,
            },
            reason: event.reason,
            maintenance_job_id: event.maintenance_job_id,
        })
    })
    .transpose()
}
