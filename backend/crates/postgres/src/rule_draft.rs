//! Projection draft FEAT-TN-023 chỉ đọc các bảng rule theo owner/workspace.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    rule_draft::{RuleDraft, RuleDraftTransaction, RulePageKey, RuleSummary},
};
use iot_domain::workspace::WorkspaceAdmission;
use serde::{Deserialize, Serialize};
use sqlx::types::JsonValue as Value;
use sqlx::{Row, postgres::PgRow};
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

mod lifecycle;
mod publication;
pub(crate) mod validation;
mod write;
pub(crate) use write::append_rule_invalidation;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RuleDraftDefinition {
    pub(crate) schema_version: i32,
    pub(crate) trigger: RuleTrigger,
    pub(crate) conditions: RuleGroup,
    pub(crate) actions: Vec<RuleAction>,
    pub(crate) policy: RulePolicy,
}

#[derive(Deserialize, Serialize)]
#[serde(
    tag = "type",
    rename_all = "SCREAMING_SNAKE_CASE",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum RuleTrigger {
    Threshold {
        device_id: Uuid,
        stream: String,
        operator: String,
        value: Value,
        clear_operator: String,
        clear_value: Value,
        hold_seconds: u16,
    },
    Schedule {
        mode: String,
        timezone: String,
        local_time: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        date: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        weekdays: Option<Vec<u8>>,
    },
    Connectivity {
        device_id: Uuid,
        transition: String,
    },
    Manual {},
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RuleGroup {
    pub(crate) op: GroupOperator,
    pub(crate) children: Vec<RuleCondition>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub(crate) enum GroupOperator {
    And,
    Or,
}

#[derive(Deserialize, Serialize)]
#[serde(untagged)]
pub(crate) enum RuleCondition {
    Group(RuleGroup),
    Leaf(ConditionLeaf),
}

#[derive(Deserialize, Serialize)]
#[serde(
    tag = "type",
    rename_all = "SCREAMING_SNAKE_CASE",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum ConditionLeaf {
    Value {
        device_id: Uuid,
        stream: String,
        operator: String,
        value: Value,
    },
    DeviceState {
        device_id: Uuid,
        operator: String,
        value: String,
    },
    TimeWindow {
        timezone: String,
        start: String,
        end: String,
        weekdays: Vec<u8>,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(
    tag = "type",
    rename_all = "SCREAMING_SNAKE_CASE",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum RuleAction {
    SetValue {
        id: Uuid,
        device_id: Uuid,
        stream: String,
        value: Value,
    },
    Wait {
        id: Uuid,
        seconds: u16,
    },
    Notify {
        id: Uuid,
        message: String,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct RulePolicy {
    pub(crate) priority: String,
    pub(crate) cooldown_seconds: u16,
    pub(crate) on_failure: String,
    pub(crate) execution_deadline_seconds: u16,
}

// Chỉ lấy lịch của version active cùng tenant; draft và version publish chờ kích hoạt không có lịch live.
const SUMMARY_COLUMNS: &str =
    "r.workspace_id,r.rule_id,r.owner_user_id,r.name,r.lifecycle_status,
     r.published_rule_version_id,r.active_rule_version_id,r.revision,r.draft_revision,r.created_at,r.updated_at,
     CASE WHEN r.lifecycle_status='ENABLED' THEN (
        SELECT min(o.scheduled_at)
        FROM schedule_occurrences o
        JOIN rule_versions v ON (v.workspace_id,v.rule_version_id)=(o.workspace_id,o.rule_version_id)
        WHERE (o.workspace_id,o.rule_version_id)=(r.workspace_id,r.active_rule_version_id)
          AND v.trigger_type='SCHEDULE' AND o.state='PENDING' AND o.scheduled_at >= $3
     ) END AS next_run_at";

// Một projection allowlist cho typed draft và exact text cùng cấu trúc phục vụ digest 030.
const DEFINITION_SQL: &str = "jsonb_build_object(
    'schemaVersion',d.schema_version,
    'trigger',d.trigger_config || jsonb_build_object('type',d.trigger_type),
    'conditions',d.condition_ast,
    'policy',jsonb_build_object('priority',d.priority,'cooldownSeconds',d.cooldown_seconds,
                              'onFailure',d.on_failure,'executionDeadlineSeconds',900),
    'actions',COALESCE((
        SELECT jsonb_agg(jsonb_build_object('id',a.action_definition_id,'type',a.action_type)
            || CASE a.action_type
                 WHEN 'WAIT' THEN jsonb_build_object('seconds',a.wait_seconds)
                 WHEN 'SET_VALUE' THEN jsonb_build_object('deviceId',a.target_device_id,
                      'stream',a.target_stream_key,'value',a.target_value)
                 WHEN 'NOTIFY' THEN jsonb_build_object('message',a.notification_config->'message')
               END ORDER BY a.action_position)
        FROM rule_draft_actions a
        WHERE (a.workspace_id,a.rule_id)=(r.workspace_id,r.rule_id)
    ),'[]'::jsonb))";

/// Ánh xạ allowlist metadata của rule từ stable projection dùng chung.
fn summary(row: &PgRow) -> Result<RuleSummary, ApplicationError> {
    Ok(RuleSummary {
        id: row.try_get("rule_id").map_err(storage_error)?,
        workspace_id: row.try_get("workspace_id").map_err(storage_error)?,
        owner_id: row.try_get("owner_user_id").map_err(storage_error)?,
        name: row.try_get("name").map_err(storage_error)?,
        status: row.try_get("lifecycle_status").map_err(storage_error)?,
        published_version_id: row
            .try_get("published_rule_version_id")
            .map_err(storage_error)?,
        active_version_id: row
            .try_get("active_rule_version_id")
            .map_err(storage_error)?,
        next_run_at: row.try_get("next_run_at").map_err(storage_error)?,
        revision: row.try_get("revision").map_err(storage_error)?,
        draft_revision: row.try_get("draft_revision").map_err(storage_error)?,
        created_at: row.try_get("created_at").map_err(storage_error)?,
        updated_at: row.try_get("updated_at").map_err(storage_error)?,
    })
}

impl RuleDraftTransaction for PgUnitOfWork {
    type Definition = RuleDraftDefinition;

    /// Lấy clock sau khóa IAM để session/cursor hết hạn không lọt qua lúc chờ.
    async fn rule_read_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Ghép draft và action cùng snapshot; các khóa truy vấn đều được bind từ scope và ID.
    async fn read_rule_draft(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
        now: DateTime<Utc>,
    ) -> Result<Option<RuleDraft<Self::Definition>>, ApplicationError> {
        // Dùng CASE allowlist từng action để bỏ metadata nội bộ, không join/hydrate Device từng bị mất quyền.
        let query = format!(
            "SELECT {SUMMARY_COLUMNS}, {DEFINITION_SQL} AS definition
             FROM rules r JOIN rule_drafts d ON (d.workspace_id,d.rule_id)=(r.workspace_id,r.rule_id)
             WHERE r.workspace_id=$1 AND r.owner_user_id=$2 AND r.rule_id=$4"
        );
        let row = sqlx::query(&query)
            .bind(scope.workspace_id)
            .bind(scope.user_id)
            .bind(now)
            .bind(id)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        row.map(|row| {
            // Hàng lịch sử thiếu definition ID không thể được đổi thành UUID giả khi đọc.
            let sqlx::types::Json(definition) = row.try_get("definition").map_err(storage_error)?;
            Ok(RuleDraft {
                summary: summary(&row)?,
                definition,
            })
        })
        .transpose()
    }

    /// Chọn tối đa limit metadata riêng của owner; thứ tự tuple ổn định khi created_at trùng.
    async fn list_rule_summaries(
        &mut self,
        scope: &WorkspaceAdmission,
        after: Option<RulePageKey>,
        limit: i64,
        now: DateTime<Utc>,
    ) -> Result<Vec<RuleSummary>, ApplicationError> {
        // JOIN theo khóa chính xác để không đưa rule chưa có draft vào trang khôi phục create.
        let query = format!(
            "SELECT {SUMMARY_COLUMNS}
             FROM rules r JOIN rule_drafts d ON (d.workspace_id,d.rule_id)=(r.workspace_id,r.rule_id)
             WHERE r.workspace_id=$1 AND r.owner_user_id=$2
               AND ($4::timestamptz IS NULL OR (r.created_at,r.rule_id)<($4,$5))
             ORDER BY r.created_at DESC,r.rule_id DESC LIMIT $6"
        );
        let (time, id) = after.map_or((None, None), |(time, id)| (Some(time), Some(id)));
        let rows = sqlx::query(&query)
            .bind(scope.workspace_id)
            .bind(scope.user_id)
            .bind(now)
            .bind(time)
            .bind(id)
            .bind(limit)
            .fetch_all(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        rows.iter().map(summary).collect()
    }
}
