//! Token vault server-only. Composition truyền khóa, không tự dò credential hay bật provider.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use iot_application::{
    error::ApplicationError,
    push_dispatch::{DispatchIntent, PushDispatchVault},
    push_installations::{PushTokenVault, SealedPushToken},
};
use iot_domain::identity::SecretString;
use ring::{
    aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey},
    hmac,
    rand::{SecureRandom, SystemRandom},
};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use uuid::Uuid;

/// Khoá mã hóa, equality và receipt tách biệt. Không triển khai Debug hoặc serialize.
pub struct PushVault {
    encryption: LessSafeKey,
    equality: hmac::Key,
    receipt: hmac::Key,
    key_reference: String,
    realm: String,
}

impl PushDispatchVault for PushVault {
    /// Chỉ giải mã token của intent đã reserve, dùng installation ID và token generation từ ledger.
    fn open_dispatch_token(
        &self,
        intent: &DispatchIntent,
    ) -> Result<SecretString, ApplicationError> {
        self.open(
            intent.installation_id,
            intent.token_generation,
            &intent.token,
        )
    }
}

impl PushVault {
    /**
     * Tạo vault với key material do composition cung cấp và namespace provider ổn định.
     * Input: encryption/equality/receipt là ba khóa độc lập; key_reference định danh rotation; realm
     * là project/ứng dụng mà các token cùng được so sánh. Output: vault không có quyền gọi mạng.
     */
    pub fn new(
        encryption: &[u8; 32],
        equality: &[u8; 32],
        receipt: &[u8; 32],
        key_reference: String,
        realm: String,
    ) -> Result<Self, ApplicationError> {
        if key_reference.is_empty()
            || realm.is_empty()
            || encryption == equality
            || encryption == receipt
            || equality == receipt
        {
            return Err(ApplicationError::InvalidInput);
        }
        Ok(Self {
            encryption: LessSafeKey::new(
                UnboundKey::new(&AES_256_GCM, encryption)
                    .map_err(|_| ApplicationError::PushUnavailable)?,
            ),
            equality: hmac::Key::new(hmac::HMAC_SHA256, equality),
            receipt: hmac::Key::new(hmac::HMAC_SHA256, receipt),
            key_reference,
            realm,
        })
    }

    /**
     * Mở token cho bước gửi sau khi kiểm đúng installation/generation; caller giữ plaintext trong RAM.
     * Input: server_id, generation là fence hiện hành; token mang ciphertext, key version và digest.
     * Output: token đã xác thực AEAD và equality; dữ liệu sửa hoặc sai version trả lỗi chung.
     */
    pub fn open(
        &self,
        server_id: Uuid,
        generation: i64,
        token: &SealedPushToken,
    ) -> Result<SecretString, ApplicationError> {
        if token.key_reference != self.key_reference || token.ciphertext.first() != Some(&1) {
            return Err(ApplicationError::PushUnavailable);
        }
        let nonce = token
            .ciphertext
            .get(1..13)
            .ok_or(ApplicationError::PushUnavailable)?;
        let mut ciphertext = token.ciphertext[13..].to_vec();
        let plaintext = self
            .encryption
            .open_in_place(
                Nonce::try_assume_unique_for_key(nonce)
                    .map_err(|_| ApplicationError::PushUnavailable)?,
                Aad::from(self.aad(server_id, generation)),
                &mut ciphertext,
            )
            .map_err(|_| ApplicationError::PushUnavailable)?;
        let decoded =
            std::str::from_utf8(plaintext).map_err(|_| ApplicationError::PushUnavailable)?;
        let secret = SecretString::new(decoded.to_owned());
        if !bool::from(self.token_digest(&secret).ct_eq(&token.equality_digest)) {
            return Err(ApplicationError::PushUnavailable);
        }
        Ok(secret)
    }

    /// AAD gắn ciphertext với schema, platform, realm, ID server và token generation.
    fn aad(&self, server_id: Uuid, generation: i64) -> Vec<u8> {
        let mut bytes = b"aims-push-v1:ANDROID:".to_vec();
        bytes.extend(server_id.as_bytes());
        bytes.extend(generation.to_be_bytes());
        bytes.extend(self.realm.as_bytes());
        bytes
    }
}

impl PushTokenVault for PushVault {
    /// Phát proof canonical base64url từ 32 byte CSPRNG, lưu digest có domain riêng.
    fn issue_proof(&self) -> Result<(SecretString, [u8; 32]), ApplicationError> {
        let mut bytes = [0; 32];
        SystemRandom::new()
            .fill(&mut bytes)
            .map_err(|_| ApplicationError::PushUnavailable)?;
        Ok((
            SecretString::new(URL_SAFE_NO_PAD.encode(bytes)),
            proof_digest(&bytes),
        ))
    }

    /// Chỉ so digest thời gian cố định sau khi proof có biểu diễn canonical 32 byte.
    fn verify_proof(&self, supplied: &str, stored: &[u8; 32]) -> bool {
        if supplied.len() != 43 {
            return false;
        }
        let mut decoded = [0; 33];
        URL_SAFE_NO_PAD
            .decode_slice(supplied, &mut decoded)
            .is_ok_and(|count| {
                count == 32 && bool::from(proof_digest(&decoded[..count]).ct_eq(stored))
            })
    }

    /// Equality digest giữ ổn định khi đổi khóa AEAD, tách realm bằng prefix có độ dài.
    fn token_digest(&self, token: &SecretString) -> [u8; 32] {
        let mut context = hmac::Context::with_key(&self.equality);
        context.update(&(self.realm.len() as u64).to_be_bytes());
        context.update(self.realm.as_bytes());
        context.update(token.expose().as_bytes());
        digest_bytes(context.sign())
    }

    /// HMAC receipt từ bytes chuẩn hóa của application, không lưu token hoặc proof.
    fn request_digest(&self, bytes: &[u8]) -> [u8; 32] {
        digest_bytes(hmac::sign(&self.receipt, bytes))
    }

    /// Ghi ciphertext đã có authentication tag, phiên bản và nonce ngẫu nhiên từ hệ điều hành.
    fn seal(
        &self,
        server_id: Uuid,
        generation: i64,
        token: &SecretString,
    ) -> Result<SealedPushToken, ApplicationError> {
        // Fixture có key ngắn hạn; vận hành thật cần kiểm soát rotation/khối lượng theo profile AES-GCM.
        let mut nonce = [0; 12];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| ApplicationError::PushUnavailable)?;
        let mut buffer = token.expose().as_bytes().to_vec();
        self.encryption
            .seal_in_place_append_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(self.aad(server_id, generation)),
                &mut buffer,
            )
            .map_err(|_| ApplicationError::PushUnavailable)?;
        let mut ciphertext = vec![1];
        ciphertext.extend(nonce);
        ciphertext.extend(buffer);
        Ok(SealedPushToken {
            ciphertext,
            key_reference: self.key_reference.clone(),
            equality_digest: self.token_digest(token),
        })
    }
}

/// Tách digest proof entropy cao khỏi digest session và provider token.
fn proof_digest(proof: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(b"aims:push-installation-proof:v1:");
    hasher.update(proof);
    hasher.finalize().into()
}

/// HMAC-SHA256 luôn có 32 byte, chuyển thành kiểu cố định dùng ở DB.
fn digest_bytes(tag: hmac::Tag) -> [u8; 32] {
    let mut digest = [0; 32];
    digest.copy_from_slice(tag.as_ref());
    digest
}
