//! Sinh danh tính MQTT v1 tại biên cấp credential của Provisioning.

use ring::rand::{SecureRandom, SystemRandom};
use uuid::{Builder, Uuid};

const CLIENT_ID_LENGTH: usize = 22;
const ALPHABET: &[u8; 62] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
// Bốn nhóm đủ 62 giá trị tránh thiên lệch khi đổi byte ngẫu nhiên thành chỉ số alphabet.
const ACCEPTED_BYTE_LIMIT: u8 = 248;

/// Danh tính mới chưa cấp; transaction issuer phải kiểm unique trong slot và chờ broker readback.
pub struct CredentialIdentity {
    pub credential_id: Uuid,
    pub client_id: String,
}

/// Không có đủ entropy để tạo credential mới, không dùng danh tính dự phòng.
#[derive(Debug, PartialEq, Eq)]
pub struct IdentityGenerationFailed;

impl CredentialIdentity {
    /**
     * Tạo credential UUID và MQTT client ID opaque từ OS CSPRNG.
     * Output: ID ngẫu nhiên để caller reserve dưới unique constraint của broker slot.
     * Errors: lỗi entropy hoặc hết budget mẫu dừng cấp credential.
     */
    pub fn generate() -> Result<Self, IdentityGenerationFailed> {
        let random = SystemRandom::new();
        let mut uuid_bytes = [0; 16];
        random
            .fill(&mut uuid_bytes)
            .map_err(|_| IdentityGenerationFailed)?;
        let credential_id = Builder::from_random_bytes(uuid_bytes).into_uuid();

        let mut client_id = String::with_capacity(CLIENT_ID_LENGTH);
        // Số block hữu hạn giữ lỗi nguồn entropy ngoài đường retry nghiệp vụ của issuer.
        for _ in 0..4 {
            let mut bytes = [0; 32];
            random
                .fill(&mut bytes)
                .map_err(|_| IdentityGenerationFailed)?;
            for byte in bytes {
                if byte < ACCEPTED_BYTE_LIMIT {
                    client_id.push(char::from(ALPHABET[usize::from(byte) % ALPHABET.len()]));
                    if client_id.len() == CLIENT_ID_LENGTH {
                        return Ok(Self {
                            credential_id,
                            client_id,
                        });
                    }
                }
            }
        }
        Err(IdentityGenerationFailed)
    }

    /// Dùng UUID credential viết thường làm username, không tái dùng device ID hay alias legacy.
    #[must_use]
    pub fn username(&self) -> String {
        self.credential_id.hyphenated().to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    /// Kiểm username SDK và client ID đúng canonical v1 qua các lần tạo credential độc lập.
    fn generates_v1_identity() {
        let first = CredentialIdentity::generate().unwrap();
        let replacement = CredentialIdentity::generate().unwrap();
        for identity in [&first, &replacement] {
            assert_eq!(identity.credential_id.get_version_num(), 4);
            assert_eq!(
                identity.username(),
                identity.credential_id.to_string().to_ascii_lowercase()
            );
            assert_eq!(identity.client_id.len(), CLIENT_ID_LENGTH);
            assert!(
                identity
                    .client_id
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric())
            );
        }
        assert!(first.credential_id != replacement.credential_id);
        assert!(first.client_id != replacement.client_id);
    }
}
