//! Admission đăng ký Android: khóa phiên trước installation, rồi ghi có fence.

use crate::{
    error::ApplicationError,
    identity::IdentityService,
    ports::{IdentitySecurity, IdentityStore, IdentityTransaction},
    preferences::PreferenceTransaction,
};
use chrono::{DateTime, Utc};
use iot_domain::identity::{ClientType, SecretString, SessionProof};
use std::future::Future;
use uuid::Uuid;

/// Selector từ POST dùng UUID client; PATCH/DELETE dùng UUID khóa server.
#[derive(Clone, Copy)]
pub enum InstallationSelector {
    Client(Uuid),
    Server(Uuid),
}

/// Cập nhật đã validate shape ở HTTP; token chỉ tồn tại trong memory.
pub struct InstallationUpdate {
    pub sequence: i64,
    pub token: Option<SecretString>,
    pub permission: Option<PushPermission>,
    pub app_version: Option<String>,
}

/// Trạng thái do OS báo, tách khỏi preference và khả năng token.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum PushPermission {
    Granted,
    Denied,
    NotDetermined,
}

impl PushPermission {
    /// Parse permission literal đã chốt cho Android; giá trị ngoài enum bị từ chối.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "GRANTED" => Some(Self::Granted),
            "DENIED" => Some(Self::Denied),
            "NOT_DETERMINED" => Some(Self::NotDetermined),
            _ => None,
        }
    }

    /// Chiếu permission ra wire/storage mà không biểu diễn trạng thái nhận push.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Granted => "GRANTED",
            Self::Denied => "DENIED",
            Self::NotDetermined => "NOT_DETERMINED",
        }
    }
}

/// Projection duy nhất được trả HTTP; credential, actor/session và generation ở nội bộ.
pub struct InstallationStatus {
    pub id: Uuid,
    pub client_id: Uuid,
    pub permission: PushPermission,
    pub enabled: bool,
    pub app_version: String,
    pub sequence: i64,
    pub last_registered_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Snapshot dưới installation row lock; ciphertext chỉ được lấy khi gửi, không cần cho admission.
pub struct StoredInstallation {
    pub status: InstallationStatus,
    pub proof_digest: [u8; 32],
    pub request_digest: [u8; 32],
    pub token_digest: Option<[u8; 32]>,
    pub binding: Option<(Uuid, Uuid)>,
    pub binding_generation: i64,
    pub token_generation: i64,
    pub token_invalidated: bool,
    pub disabled: bool,
}

/// Token được mã hóa trước khi tới repository, kèm key reference và blind equality digest.
pub struct SealedPushToken {
    pub ciphertext: Vec<u8>,
    pub key_reference: String,
    pub equality_digest: [u8; 32],
}

pub trait PushTokenVault: Send + Sync {
    /// Sinh proof một lần từ OS CSPRNG và digest độc lập với session secret.
    fn issue_proof(&self) -> Result<(SecretString, [u8; 32]), ApplicationError>;
    /// So sánh proof đã decode đúng 32 byte theo thời gian cố định với digest đã lưu.
    fn verify_proof(&self, supplied: &str, stored: &[u8; 32]) -> bool;
    /// HMAC ổn định trên token trong realm, độc lập khóa AEAD và request receipt.
    fn token_digest(&self, token: &SecretString) -> [u8; 32];
    /// HMAC intent chuẩn gồm selector, actor/session, sequence và các field được cung cấp.
    fn request_digest(&self, bytes: &[u8]) -> [u8; 32];
    /// Mã hóa token gắn server installation và token generation; lỗi phải dừng mutation.
    fn seal(
        &self,
        server_id: Uuid,
        generation: i64,
        token: &SecretString,
    ) -> Result<SealedPushToken, ApplicationError>;
}

pub trait PushInstallationTransaction: PreferenceTransaction {
    /// Khóa hàng hiện tại theo đúng namespace UUID; không decode hàng legacy như registration.
    fn lock_installation(
        &mut self,
        selector: InstallationSelector,
    ) -> impl Future<Output = Result<Option<StoredInstallation>, ApplicationError>> + Send;
    /// Insert hoặc update cùng transaction, xử lý unique token và xung đột first create.
    fn save_installation(
        &mut self,
        registration: &StoredInstallation,
        token: Option<&SealedPushToken>,
        create: bool,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
    /// Disable theo đúng binding hiện hành, giữ sequence và receipt để replay không hồi sinh.
    fn disable_installation(
        &mut self,
        server_id: Uuid,
        binding: (Uuid, Uuid),
        now: DateTime<Utc>,
    ) -> impl Future<Output = Result<(), ApplicationError>> + Send;
}

impl<S: IdentityStore, C: IdentitySecurity> IdentityService<S, C>
where
    S::Transaction: PushInstallationTransaction,
{
    /**
     * Tạo, rebind hoặc cập nhật installation sau khi xác minh phiên Android và possession.
     * Input: proof là phiên; vault bảo vệ token/proof; selector phân biệt route; possession từ header;
     * update là intent strict; output chỉ status và proof một lần nếu create đã commit.
     * Errors: phiên hết hạn, mất quyền, stale/conflicting sequence, token collision hoặc storage.
     */
    pub async fn update_push_installation(
        &self,
        proof: &SessionProof,
        vault: &impl PushTokenVault,
        selector: InstallationSelector,
        possession: Option<&str>,
        update: InstallationUpdate,
    ) -> Result<(InstallationStatus, Option<SecretString>), ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        if principal.client_type() != ClientType::Android {
            return Err(ApplicationError::Forbidden);
        }
        let current = transaction.lock_installation(selector).await?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let binding = (principal.user_id(), principal.session_id());
        let token_digest = update.token.as_ref().map(|token| vault.token_digest(token));
        let intent = registration_digest(vault, selector, binding, &update, token_digest);
        let (mut registration, first_proof) = match current {
            Some(row) => {
                // Kiểm possession và quyền PATCH trước khi tiết lộ sequence/install status.
                if !possession.is_some_and(|value| vault.verify_proof(value, &row.proof_digest))
                    || (matches!(selector, InstallationSelector::Server(_))
                        && row.binding != Some(binding))
                {
                    return Err(ApplicationError::ResourceNotFound);
                }
                match update.sequence.cmp(&row.status.sequence) {
                    std::cmp::Ordering::Less => {
                        return Err(ApplicationError::PushInstallationStale);
                    }
                    std::cmp::Ordering::Equal => {
                        if row.binding != Some(binding) || row.request_digest != intent {
                            return Err(ApplicationError::PushInstallationSequenceConflict);
                        }
                        transaction.commit().await?;
                        return Ok((row.status, None));
                    }
                    std::cmp::Ordering::Greater => {}
                }
                (row, None)
            }
            None => {
                let InstallationSelector::Client(client_id) = selector else {
                    return Err(ApplicationError::ResourceNotFound);
                };
                if possession.is_some() {
                    return Err(ApplicationError::ResourceNotFound);
                }
                let (one_time_proof, proof_digest) = vault.issue_proof()?;
                let row = StoredInstallation {
                    status: InstallationStatus {
                        id: Uuid::new_v4(),
                        client_id,
                        app_version: String::new(),
                        permission: PushPermission::Granted,
                        enabled: false,
                        sequence: 0,
                        last_registered_at: now,
                        updated_at: now,
                    },
                    proof_digest,
                    request_digest: intent,
                    token_digest: None,
                    binding: None,
                    binding_generation: 0,
                    token_generation: 0,
                    token_invalidated: false,
                    disabled: false,
                };
                (row, Some(one_time_proof))
            }
        };
        let sealed = if let (Some(digest), Some(token)) = (token_digest, &update.token) {
            if registration.token_digest == Some(digest) {
                None
            } else {
                registration.token_generation = next_generation(registration.token_generation)?;
                registration.token_digest = Some(digest);
                registration.token_invalidated = false;
                Some(vault.seal(registration.status.id, registration.token_generation, token)?)
            }
        } else {
            None
        };
        if registration.binding != Some(binding) {
            registration.binding_generation = next_generation(registration.binding_generation)?;
            registration.binding = Some(binding);
        }
        if let Some(permission) = update.permission {
            registration.status.permission = permission;
        }
        if let Some(version) = update.app_version {
            registration.status.app_version = version;
        }
        // Chỉ intent mới sau explicit DELETE có thể bật lại; token bị UNREGISTERED cần token mới.
        registration.disabled = false;
        registration.status.enabled = registration.status.permission == PushPermission::Granted
            && registration.token_digest.is_some()
            && !registration.token_invalidated;
        registration.request_digest = intent;
        registration.status.sequence = update.sequence;
        registration.status.last_registered_at = now;
        registration.status.updated_at = now;
        transaction
            .save_installation(&registration, sealed.as_ref(), first_proof.is_some())
            .await?;
        transaction.commit().await?;
        Ok((registration.status, first_proof))
    }

    /// DELETE tự thu hồi đúng Android binding hiện hành, giữ idempotent bằng row fence và không trả credential.
    pub async fn delete_push_installation(
        &self,
        proof: &SessionProof,
        id: Uuid,
    ) -> Result<(), ApplicationError> {
        let mut transaction = self.store.begin().await?;
        let locked = transaction.lock_session(proof).await?;
        let principal =
            locked
                .session
                .authorize(&locked.account, proof, locked.observed_at, false)?;
        if principal.client_type() != ClientType::Android {
            return Err(ApplicationError::Forbidden);
        }
        let row = transaction
            .lock_installation(InstallationSelector::Server(id))
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        let now = transaction.preferences_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)?;
        let binding = (principal.user_id(), principal.session_id());
        if row.binding != Some(binding) {
            return Err(ApplicationError::ResourceNotFound);
        }
        if !row.disabled {
            transaction.disable_installation(id, binding, now).await?;
        }
        transaction.commit().await
    }
}

/// Tăng fence bigint mà không wrap, để token hoặc binding cũ không thể lại khớp.
fn next_generation(generation: i64) -> Result<i64, ApplicationError> {
    generation
        .checked_add(1)
        .ok_or(ApplicationError::Unavailable)
}

/// Dựng fingerprint có thứ tự và đủ context, token chỉ đóng góp digest riêng đã HMAC.
fn registration_digest(
    vault: &impl PushTokenVault,
    selector: InstallationSelector,
    binding: (Uuid, Uuid),
    update: &InstallationUpdate,
    token: Option<[u8; 32]>,
) -> [u8; 32] {
    let mut bytes = Vec::new();
    let (verb, id) = match selector {
        InstallationSelector::Client(id) => (1, id),
        InstallationSelector::Server(id) => (2, id),
    };
    bytes.push(verb);
    bytes.extend(id.as_bytes());
    bytes.extend(binding.0.as_bytes());
    bytes.extend(binding.1.as_bytes());
    bytes.extend(update.sequence.to_be_bytes());
    bytes.push(match update.permission {
        None => 0,
        Some(PushPermission::Granted) => 1,
        Some(PushPermission::Denied) => 2,
        Some(PushPermission::NotDetermined) => 3,
    });
    bytes.push(u8::from(token.is_some()));
    if let Some(token) = token {
        bytes.extend(token);
    }
    bytes.push(u8::from(update.app_version.is_some()));
    if let Some(version) = &update.app_version {
        bytes.extend(version.as_bytes());
    }
    vault.request_digest(&bytes)
}
