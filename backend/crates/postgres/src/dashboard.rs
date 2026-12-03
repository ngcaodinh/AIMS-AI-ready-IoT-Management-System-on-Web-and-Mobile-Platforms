//! FEAT-TN-020-B: dashboard rỗng và owner metadata trên bảng platform hiện có.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{dashboard::DashboardTransaction, error::ApplicationError};
use iot_domain::{
    dashboard::{DashboardKey, DashboardName, DashboardSummary},
    workspace::WorkspaceAdmission,
};
use sqlx::{Row, postgres::PgRow};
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

    /** Detail owner-only trả canonical empty config; cấu hình widget chưa có codec phải fail closed. */
    async fn read_empty_dashboard(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> Result<Option<DashboardSummary>, ApplicationError> {
        // Bind scope/owner/id trước khi kiểm widget; projection không join sang metadata thiết bị.
        let row = sqlx::query(
            "SELECT d.dashboard_id,d.workspace_id,d.owner_user_id,d.title,d.schema_version,d.revision,d.created_at,d.updated_at,
                    EXISTS (SELECT 1 FROM dashboard_widgets w
                            WHERE (w.workspace_id,w.dashboard_id)=(d.workspace_id,d.dashboard_id)) AS has_widgets
             FROM dashboards d
             WHERE d.workspace_id=$1 AND d.owner_user_id=$2 AND d.dashboard_id=$3 AND d.lifecycle_status='ACTIVE'",
        ).bind(scope.workspace_id).bind(scope.user_id).bind(id)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(row) = row else { return Ok(None) };
        if row
            .try_get::<bool, _>("has_widgets")
            .map_err(storage_error)?
        {
            return Err(ApplicationError::Unavailable);
        }
        summary(&row).map(Some)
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
