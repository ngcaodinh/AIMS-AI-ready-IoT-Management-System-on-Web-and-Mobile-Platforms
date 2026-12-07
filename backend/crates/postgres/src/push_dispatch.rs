//! Worker 046 xử lý delivery đã tồn tại. Không tạo fanout, không mount scheduler production.

use crate::{PgIdentityStore, PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    notifications::NotificationTransaction,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
    preferences::{PreferenceTransaction, WorkspacePushPreferenceTransaction},
    push_dispatch::{
        DeliveryKey, DispatchIntent, DispatchObservation, PushDispatchStore, PushHint,
    },
    push_installations::SealedPushToken,
};
use iot_domain::{
    preferences::PushSeverity,
    push_delivery::{
        PUSH_ATTEMPT_LIMIT, PushObservation, PushSettlement, remaining_push_ttl,
        settle_push_attempt,
    },
    workspace::WorkspaceAdmission,
};
use sqlx::Row;
use uuid::Uuid;

struct Candidate {
    key: DeliveryKey,
    recipient: Uuid,
    installation: Uuid,
    session: Uuid,
}

struct Installation {
    token: Option<SealedPushToken>,
    token_generation: i64,
    binding_generation: i64,
    suppression: Option<&'static str>,
}

struct Parent {
    state: String,
    notification: Uuid,
    binding_generation: i64,
    lease_generation: i64,
    lease_until: Option<DateTime<Utc>>,
    expires_at: DateTime<Utc>,
    next_attempt_at: Option<DateTime<Utc>>,
}

impl PushDispatchStore for PgIdentityStore {
    /**
     * Chọn một delivery đến hạn, khóa current policy và reserve một intent trong transaction riêng.
     * Output: intent sau commit hoặc None khi không có send, không đủ quyền hoặc vừa xử lý recovery.
     */
    async fn reserve_due(&self) -> Result<Option<DispatchIntent>, ApplicationError> {
        // Chỉ nhận snapshot đã được writer lưu; không tìm target mới từ installation hiện tại.
        let next = sqlx::query_as::<_, (Uuid, Uuid, Uuid, Uuid, Uuid)>(
            "SELECT workspace_id,push_delivery_id,recipient_user_id,installation_id,active_session_id_snapshot
             FROM push_deliveries WHERE active_session_id_snapshot IS NOT NULL AND diagnostic_revision IS NOT NULL
               AND (state IN ('PENDING','RETRY_WAIT')
                   AND (coalesce(next_attempt_at,created_at)<=clock_timestamp() OR expires_at<=clock_timestamp())
                    OR state='SENDING' AND lease_until<=clock_timestamp())
             ORDER BY coalesce(next_attempt_at,lease_until,created_at),workspace_id,push_delivery_id LIMIT 1",
        ).fetch_optional(&self.pool).await.map_err(storage_error)?;
        let Some((workspace_id, delivery_id, recipient, installation, session)) = next else {
            return Ok(None);
        };
        let candidate = Candidate {
            key: DeliveryKey {
                workspace_id,
                delivery_id,
            },
            recipient,
            installation,
            session,
        };
        let mut transaction = self.begin().await?;
        let intent = transaction.reserve_push_intent(&candidate).await?;
        transaction.commit().await?;
        Ok(intent)
    }

    /**
     * Áp observation cho đúng lease+attempt. Callback token invalid còn phải khớp binding/token digest
     * và generation; response stale chỉ ghi late ACCEPTED nếu đúng intent từng commit.
     */
    async fn settle(
        &self,
        intent: &DispatchIntent,
        observation: DispatchObservation,
    ) -> Result<(), ApplicationError> {
        let mut tx = self.begin().await?;
        // Cùng lock order trước parent để revoke/rebind không đua với kiểm generation ở token invalidation.
        if observation.result == PushObservation::TokenUnregistered {
            sqlx::query("SELECT installation_id FROM push_installations WHERE installation_id=$1 FOR UPDATE")
                .bind(intent.installation_id).execute(&mut *tx.transaction).await.map_err(storage_error)?;
        }
        let parent = tx
            .lock_delivery(intent.delivery)
            .await?
            .ok_or(ApplicationError::ResourceNotFound)?;
        let now = tx.preferences_now().await?;
        if parent.state != "SENDING"
            || parent.lease_generation != intent.lease_generation
            || parent.lease_until.is_none_or(|until| until <= now)
        {
            if observation.result == PushObservation::Accepted {
                // Late result không sửa parent, token hoặc outcome observation trước đó.
                sqlx::query("UPDATE push_delivery_attempts SET late_accepted_at=coalesce(late_accepted_at,$6)
                    WHERE workspace_id=$1 AND push_delivery_id=$2 AND attempt_number=$3 AND dispatch_lease_generation=$4
                      AND token_generation=$5 AND dispatch_token_digest=$7")
                    .bind(intent.delivery.workspace_id).bind(intent.delivery.delivery_id).bind(i32::from(intent.attempt))
                    .bind(intent.lease_generation).bind(intent.token_generation).bind(now).bind(intent.token.equality_digest.as_slice())
                    .execute(&mut *tx.transaction).await.map_err(storage_error)?;
            }
            return tx.commit().await;
        }
        let summary = tx
            .complete_push_observation(intent, &observation, now)
            .await?;
        if observation.result == PushObservation::TokenUnregistered {
            // Hàng T1 không thể vô hiệu T2 hoặc binding B; tất cả fence identifier đều bind.
            sqlx::query("UPDATE push_installations SET enabled=false,token_invalidated_at=$5,updated_at=$5,
                token_generation=token_generation+1
                WHERE installation_id=$1 AND binding_generation=$2 AND token_generation=$3 AND token_digest=$4
                  AND token_invalidated_at IS NULL")
                .bind(intent.installation_id).bind(intent.binding_generation).bind(intent.token_generation)
                .bind(intent.token.equality_digest.as_slice()).bind(now)
                .execute(&mut *tx.transaction).await.map_err(storage_error)?;
        }
        tx.transition_delivery(intent.delivery, summary, now)
            .await?;
        tx.commit().await
    }
}

impl PgUnitOfWork {
    /// Khóa quyền/binding hiện hành trước parent rồi commit intent (hoặc suppression) theo một snapshot an toàn.
    async fn reserve_push_intent(
        &mut self,
        candidate: &Candidate,
    ) -> Result<Option<DispatchIntent>, ApplicationError> {
        // User fence cùng protocol logout/revoke. Session được đọc sau User, không dùng cache.
        let expires: Option<DateTime<Utc>> = sqlx::query_scalar(
            "SELECT s.expires_at FROM users u JOIN sessions s USING(user_id)
             WHERE u.user_id=$1 AND s.session_id=$2 AND u.account_status='ACTIVE' AND NOT u.must_change_password
               AND NOT s.limited AND s.revoked_at IS NULL AND s.client_type='ANDROID'
             FOR UPDATE OF u,s",
        ).bind(candidate.recipient).bind(candidate.session).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let snapshot = match self
            .lock_workspace(candidate.key.workspace_id, candidate.recipient)
            .await
        {
            Ok(row) if row.workspace_active && row.membership_active && row.grant_active => {
                Some(row)
            }
            Ok(_) | Err(ApplicationError::Forbidden) => None,
            Err(error) => return Err(error),
        };
        let scope = snapshot.map(|row| WorkspaceAdmission {
            workspace_id: row.workspace_id,
            user_id: row.user_id,
            role: row.role,
            grant_generation: row.grant_generation,
            workspace_authorization_version: row.workspace_authorization_version,
            membership_authorization_version: row.membership_authorization_version,
        });
        let installation = self.lock_dispatch_installation(candidate).await?;
        let Some(parent) = self.lock_delivery(candidate.key).await? else {
            return Ok(None);
        };
        let now = self.preferences_now().await?;
        if !matches!(parent.state.as_str(), "PENDING" | "RETRY_WAIT" | "SENDING")
            || (parent.state == "SENDING" && parent.lease_until.is_none_or(|until| until > now))
        {
            return Ok(None);
        }
        let (attempt, first, late) = self.push_attempt_summary(candidate.key).await?;
        if parent.state == "SENDING" {
            self.recover_expired_intent(candidate.key, &parent, attempt, first, late, now)
                .await?;
            return Ok(None);
        }
        if late {
            self.transition_delivery(candidate.key, ("ACCEPTED", None, None), now)
                .await?;
            return Ok(None);
        }
        if remaining_push_ttl(now, parent.expires_at).is_none() {
            self.transition_delivery(candidate.key, ("EXPIRED", Some("EXPIRED"), None), now)
                .await?;
            return Ok(None);
        }
        if parent.next_attempt_at.is_some_and(|at| at > now) {
            return Ok(None);
        }
        let Some(scope) = scope else {
            self.transition_delivery(
                candidate.key,
                ("SUPPRESSED", Some("WORKSPACE_UNAVAILABLE"), None),
                now,
            )
            .await?;
            return Ok(None);
        };
        if expires.is_none_or(|expiry| expiry <= now) {
            self.transition_delivery(
                candidate.key,
                ("SUPPRESSED", Some("SESSION_REVOKED"), None),
                now,
            )
            .await?;
            return Ok(None);
        }
        let Some(installation) =
            installation.filter(|row| row.binding_generation == parent.binding_generation)
        else {
            self.transition_delivery(
                candidate.key,
                ("SUPPRESSED", Some("INSTALLATION_REBOUND"), None),
                now,
            )
            .await?;
            return Ok(None);
        };
        if let Some(reason) = installation.suppression {
            self.transition_delivery(candidate.key, ("SUPPRESSED", Some(reason), None), now)
                .await?;
            return Ok(None);
        }
        let notification = match self.lock_notification(&scope, parent.notification).await {
            Ok(row) => row,
            Err(ApplicationError::ResourceNotFound) => {
                self.transition_delivery(
                    candidate.key,
                    ("SUPPRESSED", Some("NOTIFICATION_UNAVAILABLE"), None),
                    now,
                )
                .await?;
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        let preference = self
            .lock_workspace_push_preference(candidate.key.workspace_id, candidate.recipient)
            .await?;
        if !preference.push_enabled
            || !self
                .push_severity_allows(
                    candidate.key.workspace_id,
                    notification.event_id,
                    preference.min_severity,
                )
                .await?
        {
            self.transition_delivery(
                candidate.key,
                ("SUPPRESSED", Some("SUPPRESSED_PREFERENCE"), None),
                now,
            )
            .await?;
            return Ok(None);
        }
        // Clock mới sau notification/preferences lock: session hết hạn hoặc TTL quá ngắn thì không gửi.
        let now = self.preferences_now().await?;
        if expires.is_none_or(|expiry| expiry <= now) {
            self.transition_delivery(
                candidate.key,
                ("SUPPRESSED", Some("SESSION_REVOKED"), None),
                now,
            )
            .await?;
            return Ok(None);
        }
        if remaining_push_ttl(now, parent.expires_at).is_none() {
            self.transition_delivery(candidate.key, ("EXPIRED", Some("EXPIRED"), None), now)
                .await?;
            return Ok(None);
        }
        if attempt >= PUSH_ATTEMPT_LIMIT {
            self.transition_delivery(
                candidate.key,
                ("FAILED", Some("ATTEMPTS_EXHAUSTED"), None),
                now,
            )
            .await?;
            return Ok(None);
        }
        let token = installation
            .token
            .ok_or(ApplicationError::PushUnavailable)?;
        let attempt_no = attempt + 1;
        let lease = parent
            .lease_generation
            .checked_add(1)
            .ok_or(ApplicationError::Unavailable)?;
        // Đặt parent SENDING trước INSERT vì trigger bảo đảm budget theo sequence/lifecycle.
        sqlx::query("UPDATE push_deliveries SET state='SENDING',lease_generation=$3,lease_until=$4::timestamptz+interval '30 seconds',
            next_attempt_at=NULL,diagnostic_revision=diagnostic_revision+1,diagnostic_updated_at=$4,diagnostic_reason_code=NULL
            WHERE workspace_id=$1 AND push_delivery_id=$2")
            .bind(candidate.key.workspace_id).bind(candidate.key.delivery_id).bind(lease).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query("INSERT INTO push_delivery_attempts(workspace_id,push_delivery_id,attempt_number,intent_at,
            token_generation,outcome,dispatch_lease_generation,dispatch_token_digest)
            VALUES($1,$2,$3,$4,$5,'INTENT',$6,$7)")
            .bind(candidate.key.workspace_id).bind(candidate.key.delivery_id).bind(i32::from(attempt_no)).bind(now)
            .bind(installation.token_generation).bind(lease).bind(token.equality_digest.as_slice())
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(Some(DispatchIntent {
            delivery: candidate.key,
            installation_id: candidate.installation,
            binding_generation: installation.binding_generation,
            token_generation: installation.token_generation,
            lease_generation: lease,
            attempt: attempt_no,
            expires_at: parent.expires_at,
            hint: PushHint {
                workspace_id: candidate.key.workspace_id,
                notification_id: parent.notification,
                target: notification.target,
            },
            token,
        }))
    }

    /// Khóa installation và đọc token đã seal; phiên/binding hoặc permission sai tạo suppression riêng.
    async fn lock_dispatch_installation(
        &mut self,
        candidate: &Candidate,
    ) -> Result<Option<Installation>, ApplicationError> {
        let row = sqlx::query("SELECT binding_generation,token_generation,active_user_id,active_session_id,permission_state,
            token_ciphertext,token_digest,encryption_key_reference,enabled,token_invalidated_at IS NOT NULL AS invalidated
            FROM push_installations WHERE installation_id=$1 AND client_installation_id IS NOT NULL FOR UPDATE")
            .bind(candidate.installation).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|row| {
            let user: Option<Uuid> = row.try_get("active_user_id").map_err(storage_error)?;
            let session: Option<Uuid> = row.try_get("active_session_id").map_err(storage_error)?;
            let permission: &str = row.try_get("permission_state").map_err(storage_error)?;
            let enabled: bool = row.try_get("enabled").map_err(storage_error)?;
            let invalidated: bool = row.try_get("invalidated").map_err(storage_error)?;
            let ciphertext: Option<Vec<u8>> =
                row.try_get("token_ciphertext").map_err(storage_error)?;
            let suppression =
                if user != Some(candidate.recipient) || session != Some(candidate.session) {
                    Some("INSTALLATION_REBOUND")
                } else if permission != "GRANTED" {
                    Some("SUPPRESSED_PERMISSION")
                } else if !enabled || invalidated || ciphertext.is_none() {
                    Some("TOKEN_DISABLED")
                } else {
                    None
                };
            let token = if suppression.is_none() {
                let digest: Vec<u8> = row.try_get("token_digest").map_err(storage_error)?;
                Some(SealedPushToken {
                    ciphertext: ciphertext.ok_or(ApplicationError::Unavailable)?,
                    key_reference: row
                        .try_get("encryption_key_reference")
                        .map_err(storage_error)?,
                    equality_digest: digest
                        .try_into()
                        .map_err(|_| ApplicationError::Unavailable)?,
                })
            } else {
                None
            };
            Ok(Installation {
                token,
                token_generation: row.try_get("token_generation").map_err(storage_error)?,
                binding_generation: row.try_get("binding_generation").map_err(storage_error)?,
                suppression,
            })
        })
        .transpose()
    }

    /// Khóa parent bằng khóa kép workspace/delivery vì installation identity không cấp tenant scope.
    async fn lock_delivery(
        &mut self,
        key: DeliveryKey,
    ) -> Result<Option<Parent>, ApplicationError> {
        let row = sqlx::query("SELECT state,notification_id,binding_generation,lease_generation,lease_until,expires_at,next_attempt_at
            FROM push_deliveries WHERE workspace_id=$1 AND push_delivery_id=$2 FOR UPDATE")
            .bind(key.workspace_id).bind(key.delivery_id).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        row.map(|row| {
            Ok(Parent {
                state: row.try_get("state").map_err(storage_error)?,
                notification: row.try_get("notification_id").map_err(storage_error)?,
                binding_generation: row.try_get("binding_generation").map_err(storage_error)?,
                lease_generation: row.try_get("lease_generation").map_err(storage_error)?,
                lease_until: row.try_get("lease_until").map_err(storage_error)?,
                expires_at: row.try_get("expires_at").map_err(storage_error)?,
                next_attempt_at: row.try_get("next_attempt_at").map_err(storage_error)?,
            })
        })
        .transpose()
    }

    /// Thành lập attempt count và mốc t0 từ ledger, cùng cờ late accepted để không phát lại vô ích.
    async fn push_attempt_summary(
        &mut self,
        key: DeliveryKey,
    ) -> Result<(u8, Option<DateTime<Utc>>, bool), ApplicationError> {
        let (count, first, late): (i64, Option<DateTime<Utc>>, bool) = sqlx::query_as(
            "SELECT count(*),min(intent_at),coalesce(bool_or(late_accepted_at IS NOT NULL),false)
             FROM push_delivery_attempts WHERE workspace_id=$1 AND push_delivery_id=$2",
        )
        .bind(key.workspace_id)
        .bind(key.delivery_id)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok((
            u8::try_from(count).map_err(|_| ApplicationError::Unavailable)?,
            first,
            late,
        ))
    }

    /**
     * Khép intent hết lease thành UNKNOWN trước khi reconcile receipt muộn hoặc tính retry.
     * Input: key và parent thuộc delivery đang khóa, attempt và first lấy từ ledger,
     * late cho biết đã có bằng chứng ACCEPTED, now là clock DB sau khi khóa.
     * Output: trạng thái delivery mới trong transaction hoặc lỗi lưu trữ để caller rollback.
     */
    async fn recover_expired_intent(
        &mut self,
        key: DeliveryKey,
        parent: &Parent,
        attempt: u8,
        first: Option<DateTime<Utc>>,
        late: bool,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        let first = first.ok_or(ApplicationError::Unavailable)?;
        // Intent hết lease có thể đã gửi; giữ UNKNOWN ngay cả khi attempt khác đã được chấp nhận.
        sqlx::query("UPDATE push_delivery_attempts SET outcome='UNKNOWN',observed_at=$5,diagnostic_error_code='ATTEMPT_RESULT_UNKNOWN'
            WHERE workspace_id=$1 AND push_delivery_id=$2 AND attempt_number=$3 AND dispatch_lease_generation=$4 AND outcome='INTENT'")
            .bind(key.workspace_id).bind(key.delivery_id).bind(i32::from(attempt)).bind(parent.lease_generation).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if late {
            return self
                .transition_delivery(key, ("ACCEPTED", None, None), now)
                .await;
        }
        let settlement = settle_push_attempt(
            PushObservation::Unknown,
            attempt,
            first,
            now,
            parent.expires_at,
            None,
            0,
        );
        self.transition_delivery(
            key,
            settlement_columns(settlement, Some("ATTEMPT_RESULT_UNKNOWN")),
            now,
        )
        .await
    }

    /// Parse chính sách severity theo thứ tự INFO/WARNING/CRITICAL; chỉ PUSH_TEST đã qua reader được miễn ngưỡng.
    async fn push_severity_allows(
        &mut self,
        workspace: Uuid,
        event: Option<Uuid>,
        minimum: PushSeverity,
    ) -> Result<bool, ApplicationError> {
        let Some(event) = event else {
            return Ok(true);
        };
        let severity: String =
            sqlx::query_scalar("SELECT severity FROM events WHERE workspace_id=$1 AND event_id=$2")
                .bind(workspace)
                .bind(event)
                .fetch_one(&mut *self.transaction)
                .await
                .map_err(storage_error)?;
        Ok(match minimum {
            PushSeverity::Info => PushSeverity::parse(&severity).is_some(),
            PushSeverity::Warning => matches!(severity.as_str(), "WARNING" | "CRITICAL"),
            PushSeverity::Critical => severity == "CRITICAL",
        })
    }

    /// Ghi đúng observation cho intent hiện hành và dựa vào thời điểm đầu để tính retry.
    async fn complete_push_observation(
        &mut self,
        intent: &DispatchIntent,
        observation: &DispatchObservation,
        now: DateTime<Utc>,
    ) -> Result<(&'static str, Option<&'static str>, Option<DateTime<Utc>>), ApplicationError> {
        let (outcome, reason) = observation_columns(observation.result);
        let (count, first, late_accepted) = self.push_attempt_summary(intent.delivery).await?;
        if count != intent.attempt {
            return Err(ApplicationError::Unavailable);
        }
        // Jitter chọn một lần dưới lease và lưu mốc next_attempt_at, không chọn lại khi poll/restart.
        let jitter = u16::from_le_bytes(
            *Uuid::new_v4()
                .as_bytes()
                .first_chunk::<2>()
                .ok_or(ApplicationError::Unavailable)?,
        );
        let max_jitter = u16::from(intent.attempt)
            .checked_sub(1)
            .map_or(0, |attempt| {
                let base = if observation.result == PushObservation::Quota {
                    6_000
                } else {
                    3_000
                };
                base << attempt.min(2)
            });
        let jitter = jitter % (max_jitter + 1);
        // Lease hiện tại khép attempt của mình, đồng thời giữ bằng chứng FCM đã nhận attempt trước.
        let settlement = if late_accepted {
            PushSettlement::Accepted
        } else {
            settle_push_attempt(
                observation.result,
                intent.attempt,
                first.ok_or(ApplicationError::Unavailable)?,
                now,
                intent.expires_at,
                observation.retry_after,
                jitter,
            )
        };
        let next = settlement_columns(settlement, reason);
        let next_delay = next
            .2
            .map(|at| at.signed_duration_since(now).num_seconds())
            .and_then(|seconds| i32::try_from(seconds).ok());
        let changed = sqlx::query("UPDATE push_delivery_attempts SET outcome=$6,observed_at=$7,
            diagnostic_http_status=$8,diagnostic_error_code=$9,diagnostic_latency_ms=$10,next_delay_seconds=$11
            WHERE workspace_id=$1 AND push_delivery_id=$2 AND attempt_number=$3 AND dispatch_lease_generation=$4
              AND token_generation=$5 AND outcome='INTENT'")
            .bind(intent.delivery.workspace_id).bind(intent.delivery.delivery_id).bind(i32::from(intent.attempt))
            .bind(intent.lease_generation).bind(intent.token_generation).bind(outcome).bind(now)
            .bind(observation.http_status.map(i32::from)).bind(reason).bind(observation.latency_ms.map(i64::from))
            .bind(next_delay).execute(&mut *self.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Unavailable);
        }
        Ok(next)
    }

    /// Áp state/diagnostic revision dưới parent lock, giữ ledger terminal riêng trạng thái inbox.
    async fn transition_delivery(
        &mut self,
        key: DeliveryKey,
        next: (&str, Option<&str>, Option<DateTime<Utc>>),
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        sqlx::query("UPDATE push_deliveries SET state=$3,diagnostic_reason_code=$4,next_attempt_at=$5,
            diagnostic_updated_at=$6,diagnostic_revision=diagnostic_revision+1,lease_until=NULL,
            terminal_at=CASE WHEN $3 IN ('ACCEPTED','FAILED','EXPIRED','SUPPRESSED') THEN $6 ELSE NULL END
            WHERE workspace_id=$1 AND push_delivery_id=$2")
            .bind(key.workspace_id).bind(key.delivery_id).bind(next.0).bind(next.1).bind(next.2).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}

/// Chiếu trạng thái parent và reason code hữu hạn cho các kết quả policy.
fn settlement_columns(
    settlement: PushSettlement,
    reason: Option<&'static str>,
) -> (&'static str, Option<&'static str>, Option<DateTime<Utc>>) {
    match settlement {
        PushSettlement::Accepted => ("ACCEPTED", None, None),
        PushSettlement::Failed(reason) => ("FAILED", Some(reason), None),
        PushSettlement::RetryAt(time) => ("RETRY_WAIT", reason, Some(time)),
        PushSettlement::Expired => ("EXPIRED", Some("EXPIRED"), None),
    }
}

/// Chỉ ghi enum outcome với mã đã chuẩn hóa, không ghi raw provider payload hay token.
fn observation_columns(observation: PushObservation) -> (&'static str, Option<&'static str>) {
    match observation {
        PushObservation::Accepted => ("ACCEPTED", None),
        PushObservation::TokenUnregistered => ("PERMANENT_FAILURE", Some("TOKEN_INVALID")),
        PushObservation::InvalidPayload => ("PERMANENT_FAILURE", Some("PAYLOAD_INVALID")),
        PushObservation::ProviderConfiguration => {
            ("PERMANENT_FAILURE", Some("PROVIDER_CONFIGURATION"))
        }
        PushObservation::ProviderProtocol => ("PERMANENT_FAILURE", Some("PROVIDER_PROTOCOL_ERROR")),
        PushObservation::Transient => ("TRANSIENT_FAILURE", Some("PROVIDER_UNAVAILABLE")),
        PushObservation::Quota => ("TRANSIENT_FAILURE", Some("RATE_LIMITED")),
        PushObservation::Unknown => ("UNKNOWN", Some("ATTEMPT_RESULT_UNKNOWN")),
        // Ledger đã commit intent, nhưng TTL hết trước network nên không còn lần gửi hợp lệ.
        PushObservation::ExpiredBeforeSend => ("UNKNOWN", Some("EXPIRED")),
    }
}
