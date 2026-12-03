//! Adapter journal v1 dùng cùng unit of work với business effects.

use iot_application::error::ApplicationError;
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
