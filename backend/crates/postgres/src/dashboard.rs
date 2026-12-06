//! FEAT-TN-020-B: dashboard rỗng và owner metadata trên bảng platform hiện có.

use crate::{DashboardWidgetDocument, PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{dashboard::DashboardTransaction, device_ports::DeviceTransaction, error::ApplicationError};
use iot_domain::{
    dashboard::{DashboardDetail, DashboardKey, DashboardName, DashboardSummary, DashboardWidget},
    dashboard_candidate::{AuthorizedBinding, WidgetCandidate, validate_widget_binding},
    template_snapshot::TemplateVersionSnapshot,
    workspace::{WorkspaceAdmission, WorkspaceRole},
};
use sqlx::{Row, postgres::PgRow, types::Json};
use std::collections::BTreeMap;
use uuid::Uuid;

/** Giải mã metadata canonical dùng chung cho create/list/detail; không đọc cấu hình Device. */
fn summary(row: &PgRow) -> Result<DashboardSummary, ApplicationError> {
    Ok(DashboardSummary {
        id: row.try_get("dashboard_id").map_err(storage_error)?,
        workspace_id: row.try_get("workspace_id").map_err(storage_error)?,
        owner_id: row.try_get("owner_user_id").map_err(storage_error)?,
        name: row.try_get("title").map_err(storage_error)?,
        schema_version: row.try_get("schema_version").map_err(storage_error)?,
        revision: row.try_get("revision").map_err(storage_error)?,
        created_at: row.try_get("created_at").map_err(storage_error)?,
        updated_at: row.try_get("updated_at").map_err(storage_error)?,
    })
}

impl DashboardTransaction for PgUnitOfWork {
    /** Clock DB đo sau lần chờ khóa, không dùng transaction start time để kiểm TTL. */
    async fn dashboard_now(&mut self) -> Result<DateTime<Utc>, ApplicationError> {
        sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /** Ghi dashboard rỗng với owner/current tenant đã authorize; revision và schema đều bắt đầu ở 1. */
    async fn insert_empty_dashboard(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
        name: &DashboardName,
    ) -> Result<DashboardSummary, ApplicationError> {
        // Bind identity và title dưới workspace fence; cùng statement timestamp cho createdAt/updatedAt.
        let row = sqlx::query(
            "INSERT INTO dashboards(workspace_id,dashboard_id,owner_user_id,title,created_at,updated_at)
             VALUES ($1,$2,$3,$4,statement_timestamp(),statement_timestamp())
             RETURNING dashboard_id,workspace_id,owner_user_id,title,schema_version,revision,created_at,updated_at",
        ).bind(scope.workspace_id).bind(id).bind(scope.user_id).bind(name.as_str())
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        summary(&row)
    }

    /** Đọc cấu hình mới cùng cờ legacy để GET/PATCH không làm mất widget nguồn cũ. */
    async fn read_dashboard(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> Result<Option<(DashboardDetail, bool)>, ApplicationError> {
        // Bind scope/owner/id trước khi kiểm widget; projection không join sang metadata thiết bị.
        let row = sqlx::query(
            "SELECT d.dashboard_id,d.workspace_id,d.owner_user_id,d.title,d.schema_version,d.revision,d.created_at,d.updated_at,d.widget_config,
                    EXISTS (SELECT 1 FROM dashboard_widgets w
                            WHERE (w.workspace_id,w.dashboard_id)=(d.workspace_id,d.dashboard_id)) AS has_widgets
             FROM dashboards d
             WHERE d.workspace_id=$1 AND d.owner_user_id=$2 AND d.dashboard_id=$3 AND d.lifecycle_status='ACTIVE'",
        ).bind(scope.workspace_id).bind(scope.user_id).bind(id)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(row) = row else { return Ok(None) };
        let legacy = row.try_get("has_widgets").map_err(storage_error)?;
        let Json(widgets): Json<Vec<DashboardWidgetDocument>> =
            row.try_get("widget_config").map_err(storage_error)?;
        Ok(Some((
            DashboardDetail {
                summary: summary(&row)?,
                widgets: widgets.into_iter().map(DashboardWidget::from).collect(),
            },
            legacy,
        )))
    }

    /** Khóa Device theo thứ tự UUID và áp ma trận sáu loại trên version pin hiện tại. */
    async fn first_unavailable_binding(
        &mut self,
        scope: &WorkspaceAdmission,
        widgets: &[DashboardWidget],
    ) -> Result<Option<usize>, ApplicationError> {
        let mut pins = BTreeMap::new();
        for widget in widgets {
            pins.insert(widget.device_id, None::<Uuid>);
        }
        for (device_id, pin) in &mut pins {
            // Lọc owner hoặc Admin ngay trong scope và giữ trạng thái/pin đến commit.
            *pin = sqlx::query_scalar(
                "SELECT template_version_id FROM devices
                 WHERE workspace_id=$1 AND device_id=$2 AND lifecycle_status<>'ARCHIVED'
                   AND (owner_user_id=$3 OR $4) FOR SHARE",
            )
            .bind(scope.workspace_id)
            .bind(device_id)
            .bind(scope.user_id)
            .bind(scope.role == WorkspaceRole::Admin)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        }
        let mut schemas = BTreeMap::<Uuid, TemplateVersionSnapshot>::new();
        for (index, widget) in widgets.iter().enumerate() {
            let Some(pin) = pins[&widget.device_id] else {
                return Ok(Some(index));
            };
            let binding = if let Some(key) = &widget.stream {
                // Multiple widget cùng immutable pin dùng một snapshot đã validate từ repository.
                let schema = match schemas.entry(pin) {
                    std::collections::btree_map::Entry::Occupied(entry) => entry.into_mut(),
                    std::collections::btree_map::Entry::Vacant(entry) => {
                        entry.insert(self.pinned_schema(scope.workspace_id, pin).await?)
                    }
                };
                schema.content.draft().streams.iter().find(|stream| stream.key == *key)
                    .map_or(AuthorizedBinding::Unavailable, AuthorizedBinding::Stream)
            } else {
                AuthorizedBinding::Presence
            };
            if validate_widget_binding(&WidgetCandidate {
                id: &widget.id,
                mobile_order: widget.mobile_order,
                layout: widget.layout,
                kind: widget.kind.candidate(),
                binding,
            }).is_err() {
                return Ok(Some(index));
            }
        }
        Ok(None)
    }

    /** Ghi CAS và đúng một invalidation bền vững; lỗi SQL ở bước nào cũng hủy transaction. */
    async fn write_dashboard(
        &mut self,
        dashboard: &DashboardDetail,
        deleted: bool,
    ) -> Result<Option<DashboardSummary>, ApplicationError> {
        let old = &dashboard.summary;
        let widgets: Vec<_> = dashboard
            .widgets
            .iter()
            .cloned()
            .map(DashboardWidgetDocument::from)
            .collect();
        // UPDATE giữ điều kiện owner/scope/revision; tombstone không thay cấu hình widget.
        let row = sqlx::query(
            "UPDATE dashboards SET title=$5, revision=revision+1, updated_at=clock_timestamp(),
                 widget_config=CASE WHEN $7 THEN widget_config ELSE $6 END,
                 lifecycle_status=CASE WHEN $7 THEN 'ARCHIVED' ELSE lifecycle_status END
             WHERE workspace_id=$1 AND dashboard_id=$2 AND owner_user_id=$3
               AND revision=$4 AND lifecycle_status='ACTIVE'
             RETURNING dashboard_id,workspace_id,owner_user_id,title,schema_version,revision,created_at,updated_at",
        ).bind(old.workspace_id).bind(old.id).bind(old.owner_id).bind(old.revision)
            .bind(&old.name).bind(Json(widgets)).bind(deleted)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(row) = row else { return Ok(None) };
        let saved = summary(&row)?;
        let event_id = Uuid::new_v4();
        let change = if deleted { "DELETED" } else { "UPDATED" };
        // Event chỉ mang scope/revision để consumer đọc quyền hiện hành sau commit.
        sqlx::query(
            "INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
             VALUES ($1,$2,$3,'config.updated',1,jsonb_build_object(
                 'eventId',$1::uuid,'type','config.updated','workspaceId',$2::uuid,
                 'resourceId',$4::uuid,'revision',$5::bigint,'occurredAt',$6::timestamptz,
                 'data',jsonb_build_object('resourceType','DASHBOARD','changeKind',$7::text)), $6)",
        ).bind(event_id).bind(saved.workspace_id).bind(format!("dashboard:{}:{}", saved.id, saved.revision))
            .bind(saved.id).bind(saved.revision).bind(saved.updated_at).bind(change)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(Some(saved))
    }

    /** Chuỗi trang owner ổn định: UUID được PostgreSQL so sánh theo giá trị khi created_at trùng. */
    async fn list_own_dashboards(
        &mut self,
        scope: &WorkspaceAdmission,
        after: Option<DashboardKey>,
        limit: i64,
    ) -> Result<Vec<DashboardSummary>, ApplicationError> {
        // Bind cursor tuple và cap; khi chưa có cursor, timestamp NULL mở trang đầu trong cùng owner scope.
        let row_time = after.map(|key| key.created_at);
        let row_id = after.map(|key| key.id);
        let rows = sqlx::query(
            "SELECT dashboard_id,workspace_id,owner_user_id,title,schema_version,revision,created_at,updated_at
             FROM dashboards
             WHERE workspace_id=$1 AND owner_user_id=$2 AND lifecycle_status='ACTIVE'
               AND ($3::timestamptz IS NULL OR (created_at,dashboard_id)<($3,$4::uuid))
             ORDER BY created_at DESC,dashboard_id DESC LIMIT $5",
        ).bind(scope.workspace_id).bind(scope.user_id).bind(row_time).bind(row_id).bind(limit)
            .fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        rows.iter().map(summary).collect()
    }
}
