//! Query follow/deep link trên mục inbox đã lưu; recipient và workspace đứng trong mọi predicate.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    notifications::{NotificationSnapshot, NotificationTarget, NotificationTransaction},
    workspace_reads::{ProjectionQuery, ProjectionRow},
};
use iot_domain::workspace::{WorkspaceAdmission, WorkspaceRole};
use sqlx::Row;
use uuid::Uuid;

/// Liệt kê theo keyset sau khi đã lọc recipient và quyền nguồn/target, không lock toàn trang.
pub(crate) async fn list_notifications(
    transaction: &mut PgUnitOfWork,
    scope: &WorkspaceAdmission,
    query: &ProjectionQuery,
) -> Result<Vec<ProjectionRow>, ApplicationError> {
    // Phần SQL dùng chung là hằng nội bộ, mọi selector/keyset/range đều bind.
    let statement = format!(
        "{NOTIFICATION_VISIBILITY}
      AND n.created_at >= $4 AND n.created_at < $5
      AND ($6::timestamptz IS NULL OR (n.created_at,n.notification_id)<($6,$7))
      ORDER BY n.created_at DESC,n.notification_id DESC LIMIT $8"
    );
    let rows = sqlx::query(&statement)
        .bind(scope.workspace_id)
        .bind(scope.user_id)
        .bind(scope.role == WorkspaceRole::Admin)
        .bind(query.from)
        .bind(query.to)
        .bind(query.before.map(|tuple| tuple.0))
        .bind(query.before.map(|tuple| tuple.1))
        .bind(query.limit)
        .fetch_all(&mut *transaction.transaction)
        .await
        .map_err(storage_error)?;
    rows.iter()
        .map(|row| {
            let notification = decode_notification(row)?;
            Ok(ProjectionRow {
                id: notification.id,
                created_at: notification.created_at,
                body: notification.wire(scope.workspace_id, scope.user_id),
            })
        })
        .collect()
}

impl NotificationTransaction for PgUnitOfWork {
    /**
     * Đọc và khóa mục inbox của đúng recipient cùng quyền nguồn và quyền đích hiện hành.
     * Input: scope đã authorize trong transaction, id chỉ là locator không cấp quyền.
     * Output: projection tối thiểu hoặc 404 chung; không suy quyền từ Admin cho inbox khác.
     */
    async fn lock_notification(
        &mut self,
        scope: &WorkspaceAdmission,
        id: Uuid,
    ) -> Result<NotificationSnapshot, ApplicationError> {
        // Cùng một snapshot SQL kiểm nguồn Event và target riêng; rule không có device vẫn chỉ owner.
        let statement =
            format!("{NOTIFICATION_VISIBILITY} AND n.notification_id=$4 FOR UPDATE OF n");
        let row = sqlx::query(&statement)
            .bind(scope.workspace_id)
            .bind(scope.user_id)
            .bind(scope.role == WorkspaceRole::Admin)
            .bind(id)
            .fetch_optional(&mut *self.transaction)
            .await
            .map_err(storage_error)?
            .ok_or(ApplicationError::ResourceNotFound)?;
        decode_notification(&row)
    }

    /**
     * Ghi readAt lần đầu và occurrence riêng của recipient, cùng commit audit ở application.
     * Input: scope và notification đã khóa; now là DB clock sau lock wait.
     * Output: thành công chỉ khi cập nhật đúng một hàng; không ghi Event/provider state.
     */
    async fn record_notification_read(
        &mut self,
        scope: &WorkspaceAdmission,
        notification: &NotificationSnapshot,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        // CAS NULL giữ mốc đọc đầu. Các khóa tenant/recipient đều bind, không mở update theo UUID riêng.
        let updated = sqlx::query("UPDATE notifications SET read_at=$4
             WHERE workspace_id=$1 AND recipient_user_id=$2 AND notification_id=$3 AND read_at IS NULL")
            .bind(scope.workspace_id).bind(scope.user_id).bind(notification.id).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if updated.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }
        // Intent riêng recipient; không route qua workspace broadcast hay consumer fanout của 037.
        let outbox_id = Uuid::new_v4();
        sqlx::query("INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
             VALUES($1,$2,$3,'NOTIFICATION_READ',1,
                jsonb_build_object('workspaceId',$2::uuid,'recipientId',$4::uuid,'notificationId',$5::uuid,'revision',2),$6)")
            .bind(outbox_id).bind(scope.workspace_id).bind(format!("notification-read:{}", notification.id))
            .bind(scope.user_id).bind(notification.id).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query(
            "INSERT INTO outbox_consumptions(outbox_event_id,consumer_code,available_at)
             VALUES($1,'REALTIME_NOTIFICATION_RECIPIENT',$2)",
        )
        .bind(outbox_id)
        .bind(now)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(())
    }
}

// D?ng chung predicate recipient/source/target cho detail v? list.
const NOTIFICATION_VISIBILITY: &str = r#"SELECT n.notification_id,n.kind,n.event_id,n.target_type,n.target_device_id,n.target_rule_execution_id,
                    n.created_at,n.read_at,e.safe_message
             FROM notifications n
             LEFT JOIN events e ON (e.workspace_id,e.event_id)=(n.workspace_id,n.event_id)
             LEFT JOIN devices source_device ON (source_device.workspace_id,source_device.device_id)=(e.workspace_id,e.source_device_id)
             LEFT JOIN rules source_rule ON (source_rule.workspace_id,source_rule.rule_id)=(e.workspace_id,e.source_rule_id)
             LEFT JOIN devices target_device ON (target_device.workspace_id,target_device.device_id)=(n.workspace_id,n.target_device_id)
             LEFT JOIN rule_executions target_execution ON (target_execution.workspace_id,target_execution.rule_execution_id)=(n.workspace_id,n.target_rule_execution_id)
             WHERE n.workspace_id=$1 AND n.recipient_user_id=$2
               AND (n.kind='PUSH_TEST' AND n.event_id IS NULL AND n.target_type='NOTIFICATION'
                 OR n.kind='EVENT' AND (
                     e.source_kind='DEVICE' AND source_device.device_id IS NOT NULL
                       AND ($3 OR source_device.owner_user_id=$2)
                     OR e.source_kind='RULE' AND source_rule.owner_user_id=$2
                 ) AND (
                     n.target_type='EVENT' OR n.target_type='DEVICE' AND target_device.device_id IS NOT NULL
                       AND ($3 OR target_device.owner_user_id=$2)
                     OR n.target_type='EXECUTION' AND target_execution.owner_user_id_snapshot=$2
                 ))
"#;

/// Gi?i m? target theo discriminator v? d?ng text ?? ???c producer l?c.
fn decode_notification(
    row: &sqlx::postgres::PgRow,
) -> Result<NotificationSnapshot, ApplicationError> {
    let id = row.try_get("notification_id").map_err(storage_error)?;
    let event_id: Option<Uuid> = row.try_get("event_id").map_err(storage_error)?;
    let route: &str = row.try_get("target_type").map_err(storage_error)?;
    let target = match route {
        "EVENT" => NotificationTarget::Event(event_id.ok_or(ApplicationError::ResourceNotFound)?),
        "DEVICE" => {
            NotificationTarget::Device(row.try_get("target_device_id").map_err(storage_error)?)
        }
        "EXECUTION" => NotificationTarget::Execution(
            row.try_get("target_rule_execution_id")
                .map_err(storage_error)?,
        ),
        "NOTIFICATION" if event_id.is_none() => NotificationTarget::PushTest(id),
        _ => return Err(ApplicationError::ResourceNotFound),
    };
    let text = if matches!(target, NotificationTarget::PushTest(_)) {
        "Thông báo kiểm tra từ AIMS.".to_owned()
    } else {
        row.try_get("safe_message").map_err(storage_error)?
    };
    Ok(NotificationSnapshot {
        id,
        event_id,
        target,
        text,
        created_at: row.try_get("created_at").map_err(storage_error)?,
        read_at: row.try_get("read_at").map_err(storage_error)?,
    })
}
