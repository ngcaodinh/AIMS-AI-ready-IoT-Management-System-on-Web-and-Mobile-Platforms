//! Lưu một target PUSH_TEST và receipt; không dùng Event producer, không gọi network trong transaction.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    push_test::{PUSH_TEST_ROUTE, PushTestAdmission, PushTestReceipt, PushTestTransaction},
};
use iot_domain::workspace::WorkspaceAdmission;
use uuid::Uuid;

impl PushTestTransaction for PgUnitOfWork {
    /// Resolve receipt còn hiệu lực dưới User fence; namespace actor/workspace/route giữ độc lập.
    async fn push_test_receipt(
        &mut self,
        scope: &WorkspaceAdmission,
        key_digest: &[u8; 32],
        now: DateTime<Utc>,
    ) -> Result<Option<PushTestReceipt>, ApplicationError> {
        let row: Option<(Vec<u8>, Option<String>)> = sqlx::query_as(
            "SELECT request_digest,sanitized_result->>'notificationId' FROM workspace_idempotency_records
             WHERE workspace_id=$1 AND user_id=$2 AND route_key=$3 AND key_digest=$4
               AND state='COMPLETED' AND response_status=202 AND expires_at>$5",
        ).bind(scope.workspace_id).bind(scope.user_id).bind(PUSH_TEST_ROUTE)
         .bind(key_digest.as_slice()).bind(now).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|(digest, id)| {
            let notification_id = id
                .and_then(|id| id.parse().ok())
                .ok_or(ApplicationError::Unavailable)?;
            Ok(PushTestReceipt {
                notification_id,
                request_digest: digest
                    .try_into()
                    .map_err(|_| ApplicationError::Unavailable)?,
            })
        })
        .transpose()
    }

    /// Kiểm mốc admission gần nhất của user theo index riêng, áp cap rolling 60 giây qua nhiều workspace.
    async fn last_push_test(
        &mut self,
        user_id: Uuid,
        now: DateTime<Utc>,
    ) -> Result<Option<DateTime<Utc>>, ApplicationError> {
        sqlx::query_scalar("SELECT admitted_at FROM workspace_idempotency_records
            WHERE user_id=$1 AND route_key='PUSH_TEST_ADMIT_V1' AND state='COMPLETED'
              AND admitted_at>$2::timestamptz-interval '60 seconds' ORDER BY admitted_at DESC LIMIT 1")
            .bind(user_id).bind(now).fetch_optional(&mut *self.transaction).await.map_err(storage_error)
    }

    /// Ghi test Notification, đúng một delivery, receipt 24h và wake-up trong cùng unit of work.
    async fn insert_push_test(
        &mut self,
        admission: &PushTestAdmission<'_>,
    ) -> Result<(), ApplicationError> {
        let workspace = admission.scope.workspace_id;
        let user = admission.scope.user_id;
        let id = admission.receipt.notification_id;
        let now = admission.admitted_at;
        let delivery = Uuid::new_v4();
        let outbox = Uuid::new_v4();
        // Test target tự thân, không cần FK Event/Rule và không được đổi recipient khi worker retry.
        sqlx::query("INSERT INTO notifications(workspace_id,notification_id,recipient_user_id,kind,target_type,created_at)
            VALUES($1,$2,$3,'PUSH_TEST','NOTIFICATION',$4)")
            .bind(workspace).bind(id).bind(user).bind(now).execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query("INSERT INTO push_deliveries(workspace_id,push_delivery_id,notification_id,installation_id,
            recipient_user_id,binding_generation,created_at,expires_at,next_attempt_at,
            diagnostic_revision,diagnostic_updated_at,active_session_id_snapshot)
            VALUES($1,$2,$3,$4,$5,$6,$7,$7::timestamptz+interval '1 hour',$7,1,$7,$8)")
            .bind(workspace).bind(delivery).bind(id).bind(admission.installation.status.id).bind(user)
            .bind(admission.installation.binding_generation).bind(now).bind(admission.session_id)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        // Key digest dùng unique composite. Chỉ hàng hết 24h mới được thay receipt, không ghi raw key.
        let changed = sqlx::query("INSERT INTO workspace_idempotency_records(workspace_id,idempotency_record_id,user_id,route_key,
            key_digest,request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
            VALUES($1,$2,$3,$4,$5,$6,$7,$7::timestamptz+interval '24 hours','COMPLETED',202,jsonb_build_object('notificationId',$8::uuid))
            ON CONFLICT(workspace_id,user_id,route_key,key_digest) WHERE user_id IS NOT NULL DO UPDATE
            SET request_digest=EXCLUDED.request_digest,admitted_at=EXCLUDED.admitted_at,expires_at=EXCLUDED.expires_at,
                state=EXCLUDED.state,response_status=EXCLUDED.response_status,sanitized_result=EXCLUDED.sanitized_result
            WHERE workspace_idempotency_records.expires_at<=EXCLUDED.admitted_at")
            .bind(workspace).bind(Uuid::new_v4()).bind(user).bind(PUSH_TEST_ROUTE).bind(admission.key_digest.as_slice())
            .bind(admission.receipt.request_digest.as_slice()).bind(now).bind(id)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }
        // Payload wake chỉ tham chiếu delivery đã lưu, không chứa installation/token và không replay fanout.
        sqlx::query("INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
            VALUES($1,$2,$3,'PUSH_DELIVERY_QUEUED',1,jsonb_build_object('workspaceId',$2::uuid,'deliveryId',$4::uuid),$5)")
            .bind(outbox).bind(workspace).bind(format!("push-delivery:{delivery}")).bind(delivery).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query("INSERT INTO outbox_consumptions(outbox_event_id,consumer_code,available_at) VALUES($1,'PUSH_DELIVERY',$2)")
            .bind(outbox).bind(now).execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}
