//! Lưu registration dưới row lock và unique token, không đọc ciphertext cho API.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    push_installations::{
        InstallationSelector, InstallationStatus, PushInstallationTransaction, PushPermission,
        SealedPushToken, StoredInstallation,
    },
};
use sqlx::Row;
use uuid::Uuid;

impl PushInstallationTransaction for PgUnitOfWork {
    /// Đọc registration đúng namespace UUID và khóa hàng; client lock serialize create khi hàng còn vắng.
    async fn lock_installation(
        &mut self,
        selector: InstallationSelector,
    ) -> Result<Option<StoredInstallation>, ApplicationError> {
        let (client_id, server_id) = match selector {
            InstallationSelector::Client(id) => {
                // Hash bind UUID vào advisory lock riêng của registration, chỉ giữ trong cùng transaction.
                sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1::uuid::text, 451))")
                    .bind(id)
                    .execute(&mut *self.transaction)
                    .await
                    .map_err(storage_error)?;
                (Some(id), None)
            }
            InstallationSelector::Server(id) => (None, Some(id)),
        };
        // Không SELECT ciphertext hoặc key reference; đúng một namespace selector được bind.
        let row = sqlx::query("SELECT installation_id,client_installation_id,permission_state,enabled,app_version,
          client_sequence,last_registered_at,updated_at,installation_proof_digest,last_request_digest,
          token_digest,active_user_id,active_session_id,binding_generation,token_generation,
          token_invalidated_at IS NOT NULL AS token_invalidated,registration_disabled
          FROM push_installations WHERE client_installation_id IS NOT NULL AND
          (client_installation_id=$1 OR installation_id=$2) FOR UPDATE")
            .bind(client_id).bind(server_id).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|row| {
            let permission: &str = row.try_get("permission_state").map_err(storage_error)?;
            let binding = (
                row.try_get::<Option<Uuid>, _>("active_user_id")
                    .map_err(storage_error)?,
                row.try_get::<Option<Uuid>, _>("active_session_id")
                    .map_err(storage_error)?,
            );
            Ok(StoredInstallation {
                status: InstallationStatus {
                    id: row.try_get("installation_id").map_err(storage_error)?,
                    client_id: row
                        .try_get("client_installation_id")
                        .map_err(storage_error)?,
                    permission: PushPermission::parse(permission)
                        .ok_or(ApplicationError::Unavailable)?,
                    enabled: row.try_get("enabled").map_err(storage_error)?,
                    app_version: row.try_get("app_version").map_err(storage_error)?,
                    sequence: row.try_get("client_sequence").map_err(storage_error)?,
                    last_registered_at: row.try_get("last_registered_at").map_err(storage_error)?,
                    updated_at: row.try_get("updated_at").map_err(storage_error)?,
                },
                proof_digest: read_digest(&row, "installation_proof_digest")?
                    .ok_or(ApplicationError::Unavailable)?,
                request_digest: read_digest(&row, "last_request_digest")?
                    .ok_or(ApplicationError::Unavailable)?,
                token_digest: read_digest(&row, "token_digest")?,
                binding: binding.0.zip(binding.1),
                binding_generation: row.try_get("binding_generation").map_err(storage_error)?,
                token_generation: row.try_get("token_generation").map_err(storage_error)?,
                token_invalidated: row.try_get("token_invalidated").map_err(storage_error)?,
                disabled: row
                    .try_get("registration_disabled")
                    .map_err(storage_error)?,
            })
        })
        .transpose()
    }

    /// Ghi registration đã authorize trong transaction và ánh xạ collision bằng tên constraint hữu hạn.
    async fn save_installation(
        &mut self,
        row: &StoredInstallation,
        token: Option<&SealedPushToken>,
        create: bool,
    ) -> Result<(), ApplicationError> {
        let (user_id, session_id) = row.binding.ok_or(ApplicationError::Unavailable)?;
        let status = &row.status;
        // INSERT tạo identity/proof một lần. UPDATE chỉ thay bộ token nếu vault đã trả ciphertext mới.
        let sql = if create {
            "INSERT INTO push_installations(installation_id,client_installation_id,installation_proof_digest,platform,
             token_ciphertext,token_digest,encryption_key_reference,token_generation,binding_generation,client_sequence,
             permission_state,enabled,app_version,active_user_id,active_session_id,updated_at,last_registered_at,last_request_digest)
             VALUES($1,$2,$3,'ANDROID',$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$15,$16)"
        } else {
            "UPDATE push_installations SET token_ciphertext=coalesce($4,token_ciphertext),
             token_digest=coalesce($5,token_digest),encryption_key_reference=coalesce($6,encryption_key_reference),
             token_generation=$7,binding_generation=$8,client_sequence=$9,permission_state=$10,enabled=$11,
             app_version=$12,active_user_id=$13,active_session_id=$14,updated_at=$15,last_registered_at=$15,
             last_request_digest=$16,token_invalidated_at=CASE WHEN $4 IS NOT NULL THEN NULL ELSE token_invalidated_at END,
             registration_disabled=false
             WHERE installation_id=$1 AND client_installation_id=$2 AND installation_proof_digest=$3 AND client_sequence<$9"
        };
        let changed = sqlx::query(sql)
            .bind(status.id)
            .bind(status.client_id)
            .bind(row.proof_digest.as_slice())
            .bind(token.map(|value| value.ciphertext.as_slice()))
            .bind(token.map(|value| value.equality_digest.as_slice()))
            .bind(token.map(|value| value.key_reference.as_str()))
            .bind(row.token_generation)
            .bind(row.binding_generation)
            .bind(status.sequence)
            .bind(status.permission.as_str())
            .bind(status.enabled)
            .bind(&status.app_version)
            .bind(user_id)
            .bind(session_id)
            .bind(status.updated_at)
            .bind(row.request_digest.as_slice())
            .execute(&mut *self.transaction)
            .await
            .map_err(installation_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }
        Ok(())
    }

    /// Đóng admission của đúng binding và tăng thế hệ để job cũ không gửi sau DELETE.
    async fn disable_installation(
        &mut self,
        server_id: Uuid,
        binding: (Uuid, Uuid),
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        // Khóa server và binding tuple đều bind; không đổi owner/token/sequence hay receipt.
        let changed = sqlx::query("UPDATE push_installations SET enabled=false,registration_disabled=true,
          binding_generation=binding_generation+1,updated_at=$4
          WHERE installation_id=$1 AND active_user_id=$2 AND active_session_id=$3 AND NOT registration_disabled")
            .bind(server_id).bind(binding.0).bind(binding.1).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }
        Ok(())
    }
}

/// Đọc đúng 32 byte digest, dữ liệu lỗi không biến thành permission hợp lệ hoặc credential mặc định.
fn read_digest(
    row: &sqlx::postgres::PgRow,
    field: &str,
) -> Result<Option<[u8; 32]>, ApplicationError> {
    row.try_get::<Option<Vec<u8>>, _>(field)
        .map_err(storage_error)?
        .map(|bytes| bytes.try_into().map_err(|_| ApplicationError::Unavailable))
        .transpose()
}

/// Chỉ chiếu hai collision đã biết, không trả SQL, token, chủ sở hữu hay installation ID.
fn installation_error(error: sqlx::Error) -> ApplicationError {
    match error
        .as_database_error()
        .and_then(|database| database.constraint())
    {
        Some("uq_push_installations_token") => ApplicationError::PushTokenConflict,
        Some("uq_push_installations_client_id") => ApplicationError::ResourceNotFound,
        _ => storage_error(error),
    }
}
