//! Biên mật mã của Provisioning theo credential-presence-owner-decision v1.

use std::{collections::BTreeMap, num::NonZeroU32};

use chrono::{DateTime, Datelike, SecondsFormat, Utc};
use iot_domain::provisioning::DeliveryMode;
use ring::{
    aead::{AES_256_GCM, Aad, LessSafeKey, NONCE_LEN, Nonce, UnboundKey},
    hkdf::{HKDF_SHA256, Salt},
    rand::{SecureRandom, SystemRandom},
};
use uuid::Uuid;
use zeroize::Zeroizing;

const PROFILE: &str = "aims/credential-escrow/v1";
const SALT_BYTES: usize = 32;
const MASTER_BYTES: usize = 32;

/// Ngữ cảnh lấy từ operation đã được phân quyền; caller giữ khóa và kiểm hạn trước consume.
#[derive(Clone)]
pub struct EscrowContext {
    pub workspace_id: Uuid,
    pub device_id: Uuid,
    pub operation_id: Uuid,
    pub credential_id: Uuid,
    pub generation: i64,
    pub delivery_mode: DeliveryMode,
    pub actor_id: Uuid,
    pub enrollment_id: Option<Uuid>,
    pub expires_at: DateTime<Utc>,
}

impl EscrowContext {
    /// Tạo AAD canonical từ ngữ cảnh đã khóa, từ chối dữ liệu mà encoding có thể làm mất thông tin.
    fn aad(&self) -> Result<Vec<u8>, EscrowError> {
        if self.generation <= 0
            || !(1..=9999).contains(&self.expires_at.year())
            || self.expires_at.timestamp_subsec_nanos() >= 1_000_000_000
            || self.expires_at.timestamp_subsec_nanos() % 1000 != 0
        {
            return Err(EscrowError::InvalidContext);
        }
        let mode = match (self.delivery_mode, self.enrollment_id) {
            (DeliveryMode::UsbOneTime, None) => "USB_ONE_TIME",
            (DeliveryMode::EnrollmentBle, Some(id)) if !id.is_nil() => "ENROLLMENT_BLE",
            _ => return Err(EscrowError::InvalidContext),
        };
        serde_json::to_vec(&(
            PROFILE,
            self.workspace_id.to_string(),
            self.device_id.to_string(),
            self.operation_id.to_string(),
            self.credential_id.to_string(),
            self.generation.to_string(),
            mode,
            self.actor_id.to_string(),
            self.enrollment_id.map(|id| id.to_string()),
            self.expires_at.to_rfc3339_opts(SecondsFormat::Micros, true),
        ))
        .map_err(|_| EscrowError::InvalidContext)
    }
}

/// Chỉ mang envelope đã seal để persist; không có plaintext, key hoặc triển khai Debug.
pub struct SealedEscrow {
    pub key_version: NonZeroU32,
    pub salt: [u8; SALT_BYTES],
    pub nonce: [u8; NONCE_LEN],
    pub ciphertext_and_tag: Vec<u8>,
}

/// Lỗi đóng biên; caller ánh xạ thành lỗi recovery an toàn và không tiết lộ dữ liệu gốc.
#[derive(Debug, PartialEq, Eq)]
pub enum EscrowError {
    InvalidContext,
    InvalidKeyVersions,
    KeyUnavailable,
    CryptoFailure,
}

/// Vault trong memory của Provisioning, giữ đúng một phiên bản seal và các phiên bản chỉ mở.
pub struct EscrowKeyring {
    active_version: NonZeroU32,
    active_master: Zeroizing<[u8; MASTER_BYTES]>,
    decrypt_only: BTreeMap<NonZeroU32, Zeroizing<[u8; MASTER_BYTES]>>,
}

impl EscrowKeyring {
    /**
     * Nhận khóa từ custody của workload, giữ tách phiên bản seal với phiên bản chỉ mở.
     * Input
     * Param: active_version — phiên bản duy nhất dùng để seal mới.
     * Param: active_master — khóa 256 bit đang hoạt động.
     * Param: decrypt_only — các phiên bản còn hợp lệ để mở escrow cũ.
     * Errors: phiên bản đang hoạt động xuất hiện hai lần thì từ chối cấu hình.
     */
    pub fn new(
        active_version: NonZeroU32,
        active_master: Zeroizing<[u8; MASTER_BYTES]>,
        decrypt_only: BTreeMap<NonZeroU32, Zeroizing<[u8; MASTER_BYTES]>>,
    ) -> Result<Self, EscrowError> {
        if decrypt_only.contains_key(&active_version) {
            return Err(EscrowError::InvalidKeyVersions);
        }
        Ok(Self {
            active_version,
            active_master,
            decrypt_only,
        })
    }

    /**
     * Seal dữ liệu credential trước khi ghi escrow, dùng salt và nonce mới kể cả khi retry.
     * Input
     * Param: context — identity và hạn gốc từ operation đã được phân quyền.
     * Param: plaintext — bộ đệm bí mật do Provisioning đang giữ.
     * Output: envelope bằng khóa active; mọi lỗi CSPRNG hoặc AEAD dừng kín.
     */
    pub fn seal(
        &self,
        context: &EscrowContext,
        plaintext: &[u8],
    ) -> Result<SealedEscrow, EscrowError> {
        let aad = context.aad()?;
        let random = SystemRandom::new();
        let mut salt = [0; SALT_BYTES];
        let mut nonce = [0; NONCE_LEN];
        random
            .fill(&mut salt)
            .map_err(|_| EscrowError::CryptoFailure)?;
        random
            .fill(&mut nonce)
            .map_err(|_| EscrowError::CryptoFailure)?;
        let key = envelope_key(&self.active_master, &salt)?;
        let mut buffer =
            Zeroizing::new(Vec::with_capacity(plaintext.len() + AES_256_GCM.tag_len()));
        buffer.extend_from_slice(plaintext);
        key.seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce),
            Aad::from(aad),
            &mut *buffer,
        )
        .map_err(|_| EscrowError::CryptoFailure)?;
        Ok(SealedEscrow {
            key_version: self.active_version,
            salt,
            nonce,
            ciphertext_and_tag: buffer.to_vec(),
        })
    }

    /**
     * Xác thực và mở escrow đúng phiên bản, chỉ trả bí mật cho caller trong Provisioning.
     * Input
     * Param: context — ngữ cảnh gốc của operation đã khóa và xác minh quyền/expiry.
     * Param: sealed — envelope đọc từ đúng row của operation.
     * Output: plaintext trong bộ đệm có xóa khi drop, giữ trong workload tới consume commit.
     * Errors: bản ghi sai context, sai tag hoặc mất khóa đóng recovery; không thử khóa khác.
     */
    pub fn open(
        &self,
        context: &EscrowContext,
        sealed: &SealedEscrow,
    ) -> Result<Zeroizing<Vec<u8>>, EscrowError> {
        let master = if sealed.key_version == self.active_version {
            &self.active_master
        } else {
            self.decrypt_only
                .get(&sealed.key_version)
                .ok_or(EscrowError::KeyUnavailable)?
        };
        let aad = context.aad()?;
        let key = envelope_key(master, &sealed.salt)?;
        let mut buffer = Zeroizing::new(sealed.ciphertext_and_tag.clone());
        let len = key
            .open_in_place(
                Nonce::assume_unique_for_key(sealed.nonce),
                Aad::from(aad),
                &mut buffer,
            )
            .map_err(|_| EscrowError::CryptoFailure)?
            .len();
        buffer.truncate(len);
        Ok(buffer)
    }
}

/// Dẫn xuất khóa AES-256-GCM từ master và salt riêng của envelope, phân miền bằng info v1.
fn envelope_key(
    master: &[u8; MASTER_BYTES],
    salt: &[u8; SALT_BYTES],
) -> Result<LessSafeKey, EscrowError> {
    let prk = Salt::new(HKDF_SHA256, salt).extract(master);
    let info = [PROFILE.as_bytes()];
    let okm = prk
        .expand(&info, &AES_256_GCM)
        .map_err(|_| EscrowError::CryptoFailure)?;
    Ok(LessSafeKey::new(UnboundKey::from(okm)))
}

#[cfg(test)]
mod tests;
