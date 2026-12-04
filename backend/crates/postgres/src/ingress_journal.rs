//! Adapter journal v1 dùng cùng unit of work với business effects.

use chrono::{DateTime, Utc};
use iot_application::{error::ApplicationError, telemetry_ingest::TelemetryIngress};
use uuid::Uuid;

use crate::{PgUnitOfWork, storage_error};

/// Fence của prefix mà consumer đang khôi phục.
pub struct JournalSlot<'a> {
    pub name: &'a str,
    pub term: i64,
    pub incarnation: Uuid,
}

/// Record và kết quả đối chiếu authority trong transaction đang giữ khóa.
pub struct JournalHead {
    pub record: String,
    pub eligible: bool,
}

/// Lý do v1 kết hợp với đúng loại ACK.
pub enum IngressDecision {
    Applied,
    Duplicate,
    AcceptedLifecycle,
    StaleAuthority,
    InvalidPayload,
    InvalidTopic,
    Ineligible,
}

impl PgUnitOfWork {
    /// Settle a result through the owned fixture routine, which rederives the journal scope.
    pub async fn stage_fixture_command_result(
        &mut self,
        sequence: i64,
    ) -> Result<String, ApplicationError> {
        sqlx::query_scalar("SELECT command_lab.accept_result($1)::text")
            .bind(sequence)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Param: slot, workspace, device, credential_generation — binding của head đã lock và eligible.
    /// Output: current OPEN generation và boot đã HELLO; clock của slice này không có positive proof.
    pub async fn journal_telemetry_source(
        &mut self,
        slot: &JournalSlot<'_>,
        workspace: Uuid,
        device: Uuid,
        credential_generation: i64,
        received_at: DateTime<Utc>,
    ) -> Result<Option<TelemetryIngress>, ApplicationError> {
        let row: Option<(i64, String)> = sqlx::query_as(
            "SELECT a.connection_generation,r.current_boot_id
             FROM public.ingress_device_authority a
             JOIN public.device_runtime r USING (workspace_id,device_id)
             JOIN public.device_boot_sessions b ON (b.workspace_id,b.device_id,b.boot_id)
                =(r.workspace_id,r.device_id,r.current_boot_id)
             WHERE (a.workspace_id,a.device_id,a.broker_slot,a.term,a.incarnation)=($1,$2,$3,$4,$5)
               AND r.connection_generation=a.connection_generation AND b.connection_generation=a.connection_generation
               AND b.credential_generation=$6 AND b.retired_at IS NULL AND r.maintenance='NONE'",
        )
        .bind(workspace).bind(device).bind(slot.name).bind(slot.term).bind(slot.incarnation)
        .bind(credential_generation)
        .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|(connection_generation, boot)| {
            Ok(TelemetryIngress {
                workspace,
                device,
                credential_generation,
                connection_generation,
                boot: Uuid::parse_str(&boot).map_err(|_| ApplicationError::Unavailable)?,
                clock_synced: false,
                received_at,
            })
        })
        .transpose()
    }

    /// Param: ingress — chỉ gọi sau telemetry insert mới, khi đã giữ fence runtime/boot.
    /// Chỉ refresh ONLINE bằng receivedAt đủ fresh; transition offline dùng writer riêng.
    pub async fn stage_journal_telemetry_activity(
        &mut self,
        ingress: &TelemetryIngress,
    ) -> Result<(), ApplicationError> {
        sqlx::query(
            "WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now_at)
             UPDATE public.device_runtime r SET last_seen_at=$4 FROM instant
             WHERE r.workspace_id=$1 AND r.device_id=$2 AND r.connection_generation=$3
               AND r.presence_state='ONLINE' AND r.maintenance='NONE'
               AND (r.last_seen_at IS NULL OR r.last_seen_at<$4)
               AND $4 BETWEEN instant.now_at-interval '30 seconds' AND instant.now_at",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(ingress.connection_generation)
        .bind(ingress.received_at)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(())
    }

    /// Param: slot, sequence — HELLO/heartbeat của journal head hiện hành.
    /// Output: ACK tạm sau khi stage presence, hoặc None nếu hồ sơ chưa đủ điều kiện.
    pub async fn stage_ingress_presence(
        &mut self,
        slot: &JournalSlot<'_>,
        sequence: i64,
    ) -> Result<Option<String>, ApplicationError> {
        sqlx::query_scalar("SELECT public.stage_ingress_presence_v1($1,$2,$3,$4)::text")
            .bind(slot.name)
            .bind(slot.term)
            .bind(slot.incarnation)
            .bind(sequence)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Param: slot, sequence — HELLO at the current journal head.
    /// Output: ACK tạm cho nhánh same-boot UNSYNCED; None khi không đủ bằng chứng để stage.
    pub async fn stage_same_boot_hello(
        &mut self,
        slot: &JournalSlot<'_>,
        sequence: i64,
    ) -> Result<Option<String>, ApplicationError> {
        sqlx::query_scalar("SELECT public.stage_ingress_same_boot_hello_v1($1,$2,$3,$4)::text")
            .bind(slot.name)
            .bind(slot.term)
            .bind(slot.incarnation)
            .bind(sequence)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Param: slot, sequence — record lifecycle đã append bằng role control trong prefix hiện hành.
    /// Output: ACK tạm lấy từ quyết định control đã lưu; chỉ được phát sau commit.
    pub async fn stage_ingress_lifecycle(
        &mut self,
        slot: &JournalSlot<'_>,
        sequence: i64,
    ) -> Result<String, ApplicationError> {
        sqlx::query_scalar("SELECT public.settle_ingress_lifecycle_v1($1,$2,$3,$4)::text")
            .bind(slot.name)
            .bind(slot.term)
            .bind(slot.incarnation)
            .bind(sequence)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Param: slot — prefix hiện hành. Trả lỗi khi mất authority hoặc có gap, trước business effects.
    pub async fn lock_next_ingress(
        &mut self,
        slot: &JournalSlot<'_>,
    ) -> Result<Option<JournalHead>, ApplicationError> {
        let row: Option<(String, bool)> = sqlx::query_as(
            "SELECT record::text,eligible FROM public.lock_next_ingress_v1($1,$2,$3)",
        )
        .bind(slot.name)
        .bind(slot.term)
        .bind(slot.incarnation)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(row.map(|(record, eligible)| JournalHead { record, eligible }))
    }

    /// Param: slot, sequence, decision — bản ghi đã khóa và kết quả stage trong cùng transaction.
    /// Output: ACK còn tạm, caller chỉ công bố sau khi commit thành công.
    pub async fn stage_ingress_decision(
        &mut self,
        slot: &JournalSlot<'_>,
        sequence: i64,
        decision: IngressDecision,
    ) -> Result<String, ApplicationError> {
        use IngressDecision::*;
        let (verdict, reason) = match decision {
            Applied => ("ADMITTED", "APPLIED"),
            Duplicate => ("ADMITTED", "DUPLICATE"),
            AcceptedLifecycle => ("ADMITTED", "ACCEPTED_LIFECYCLE"),
            StaleAuthority => ("REJECTED", "STALE_AUTHORITY"),
            InvalidPayload => ("REJECTED", "INVALID_PAYLOAD"),
            InvalidTopic => ("REJECTED", "INVALID_TOPIC"),
            Ineligible => ("REJECTED", "INELIGIBLE"),
        };
        sqlx::query_scalar("SELECT public.decide_ingress_v1($1,$2,$3,$4,$5,$6)::text")
            .bind(slot.name)
            .bind(slot.term)
            .bind(slot.incarnation)
            .bind(sequence)
            .bind(verdict)
            .bind(reason)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }
}
