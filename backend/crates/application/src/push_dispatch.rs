//! Điều phối một send intent đã được ledger commit, dùng adapter provider được composition cấp.

use crate::{
    error::ApplicationError, notifications::NotificationTarget, push_installations::SealedPushToken,
};
use chrono::{DateTime, Utc};
use iot_domain::{identity::SecretString, push_delivery::PushObservation};
use std::future::Future;
use uuid::Uuid;

/// Dedupe và mutation fence dùng cặp tenant/delivery; public push hint dùng notification ID riêng.
#[derive(Clone, Copy)]
pub struct DeliveryKey {
    pub workspace_id: Uuid,
    pub delivery_id: Uuid,
}

/// Chỉ repository tạo intent này sau khi transaction final guard đã commit.
pub struct DispatchIntent {
    pub delivery: DeliveryKey,
    pub installation_id: Uuid,
    pub binding_generation: i64,
    pub token_generation: i64,
    pub lease_generation: i64,
    pub attempt: u8,
    pub expires_at: DateTime<Utc>,
    pub token: SealedPushToken,
    pub hint: PushHint,
}

/// Payload push tối thiểu, đích được derive từ Notification đã authorize trong DB.
pub struct PushHint {
    pub workspace_id: Uuid,
    pub notification_id: Uuid,
    pub target: NotificationTarget,
}

/// Một kết quả quan sát đã lọc, không mang raw error, bearer hoặc providerMessageId vào HTTP.
pub struct DispatchObservation {
    pub result: PushObservation,
    pub http_status: Option<u16>,
    pub retry_after: Option<DateTime<Utc>>,
    pub latency_ms: Option<u32>,
}

pub trait PushDispatchStore: Sync {
    /// Đọc một ứng viên đã có trong ledger, xác minh current policy và commit intent hoặc suppression.
    fn reserve_due(
        &self,
    ) -> impl Future<Output = Result<Option<DispatchIntent>, ApplicationError>> + Send;
    /// Ghi observation cùng lease/attempt fence; response stale chỉ có thể thêm evidence late accepted.
    fn settle(
        &self,
        intent: &DispatchIntent,
        observation: DispatchObservation,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

pub trait PushDispatchVault: Sync {
    /// Mở token đã seal sau khi ledger reserve commit; fail closed theo installation/token generation.
    fn open_dispatch_token(
        &self,
        intent: &DispatchIntent,
    ) -> Result<SecretString, ApplicationError>;
}

pub trait PushTransport: Sync {
    /// Gửi một request giới hạn deadline, dùng expires_at gốc để tính TTL sau khi lấy credential.
    fn send(
        &self,
        token: &SecretString,
        hint: &PushHint,
        expires_at: DateTime<Utc>,
    ) -> impl Future<Output = DispatchObservation> + Send;
}

/**
 * Xử lý đúng một lần send từ ledger, không tạo Event/inbox/fanout hay retry network bên ngoài intent.
 * Input: store cấp intent sau commit, vault chỉ mở token theo fence, transport do caller cấp.
 * Output: false khi không có send hợp lệ ở lượt này, true khi đã gọi transport và persist observation.
 * Errors: lỗi reserve, vault hoặc settle; lỗi settle giữ intent cho recovery, không phát lại trực tiếp.
 */
pub async fn dispatch_one(
    store: &impl PushDispatchStore,
    vault: &impl PushDispatchVault,
    transport: &impl PushTransport,
) -> Result<bool, ApplicationError> {
    let Some(intent) = store.reserve_due().await? else {
        return Ok(false);
    };
    if iot_domain::push_delivery::remaining_push_ttl(Utc::now(), intent.expires_at).is_none() {
        store
            .settle(
                &intent,
                DispatchObservation {
                    result: PushObservation::ExpiredBeforeSend,
                    http_status: None,
                    retry_after: None,
                    latency_ms: None,
                },
            )
            .await?;
        return Ok(false);
    }
    let token = vault.open_dispatch_token(&intent)?;
    let observation = transport
        .send(&token, &intent.hint, intent.expires_at)
        .await;
    store.settle(&intent, observation).await?;
    Ok(true)
}
