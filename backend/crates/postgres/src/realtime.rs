//! Ticket storage và CAS native PostgreSQL; không trả raw ticket hoặc authority sau khi transaction lỗi.

use crate::{PgIdentityStore, PgUnitOfWork, commit_error, storage_error};
use iot_application::{
    error::ApplicationError,
    ports::{RealtimeSessionStore, RealtimeTransaction},
};
use iot_domain::realtime::{NewWebSocketTicket, RealtimeBinding};
use sqlx::{PgConnection, Postgres, Row, pool::PoolConnection, query_scalar};
use std::collections::HashSet;
use std::time::Duration;
use uuid::Uuid;

// $1 luôn bind mảng UUID lấy từ registry; DB clock và trạng thái account là authority của session.
const ACTIVE_REALTIME_SESSIONS_QUERY: &str = "SELECT session.session_id FROM public.sessions AS session JOIN public.users AS account ON account.user_id=session.user_id WHERE session.session_id=ANY($1) AND session.revoked_at IS NULL AND session.expires_at>clock_timestamp() AND account.account_status='ACTIVE'";
// Hai giá trị theo mili giây được giới hạn riêng cho handshake, không thay cấu hình dùng chung của pool.
const REALTIME_HANDSHAKE_STATEMENT_TIMEOUT: &str = "2000ms";
const REALTIME_HANDSHAKE_LOCK_TIMEOUT: &str = "1000ms";
// Ngân sách transaction đồng bộ với handshake; close riêng vẫn được chờ trước khi worker trả quota.
const REALTIME_HANDSHAKE_TRANSACTION_TIMEOUT: Duration = Duration::from_secs(3);
const REALTIME_HANDSHAKE_CHECKOUT_CLOSE_TIMEOUT: Duration = Duration::from_secs(2);
// Tên setting là literal tĩnh; thời lượng vẫn bind để không ghép dữ liệu vào SQL.
const SET_REALTIME_HANDSHAKE_TIMEOUTS_QUERY: &str =
    "SELECT set_config('statement_timeout', $1, true), set_config('lock_timeout', $2, true)";

impl RealtimeSessionStore for PgIdentityStore {
    /**
     * Consume ticket trong transaction có timeout riêng và giữ checkout tới khi COMMIT/ROLLBACK cùng đóng xong.
     * Input
     * Param: digest — SHA-256 digest đã được application tính từ ticket có định dạng hợp lệ.
     * Output: binding nếu consume thắng và commit thành công; None nếu ticket hết hạn/đã dùng/không có.
     * Errors: lỗi query/rollback/commit/close được chuẩn hóa; lỗi commit không chắc chắn giữ `CommitUnknown`.
     * Side effects: dùng checkout riêng, đặt timeout transaction-local, rollback nhánh không thắng và đóng checkout.
     */
    async fn consume_realtime_ticket(
        &self,
        digest: [u8; 32],
    ) -> Result<Option<RealtimeBinding>, ApplicationError> {
        let mut connection = self.pool.acquire().await.map_err(storage_error)?;
        let transaction_result =
            tokio::time::timeout(REALTIME_HANDSHAKE_TRANSACTION_TIMEOUT, async {
                // Checkout nằm ngoài future có timeout để sau khi hủy query vẫn có thể close tường minh.
                sqlx::query("BEGIN")
                    .execute(&mut *connection)
                    .await
                    .map_err(storage_error)?;
                if let Err(operation_error) =
                    apply_realtime_handshake_timeouts(&mut connection).await
                {
                    let rollback_result = sqlx::query("ROLLBACK")
                        .execute(&mut *connection)
                        .await
                        .map_err(storage_error);
                    return match rollback_result {
                        Err(rollback_error) => Err(rollback_error),
                        Ok(_) => Err(operation_error),
                    };
                }

                let ticket_result = consume_ticket_on_connection(&mut *connection, digest).await;
                // Chỉ commit khi CAS thắng; nhánh không thắng/lỗi phải rollback trước khi close checkout.
                match ticket_result {
                    Ok(Some(binding)) => sqlx::query("COMMIT")
                        .execute(&mut *connection)
                        .await
                        .map(|_| Some(binding))
                        .map_err(commit_error),
                    Ok(None) => sqlx::query("ROLLBACK")
                        .execute(&mut *connection)
                        .await
                        .map(|_| None)
                        .map_err(storage_error),
                    Err(operation_error) => {
                        match sqlx::query("ROLLBACK").execute(&mut *connection).await {
                            Ok(_) => Err(operation_error),
                            Err(rollback_error) => Err(storage_error(rollback_error)),
                        }
                    }
                }
            })
            .await
            .unwrap_or(Err(ApplicationError::CommitUnknown));

        // Timeout chỉ hủy transaction borrow; checkout còn thuộc method và explicit close kết thúc trước khi trả.
        let close_result = close_realtime_handshake_checkout(connection).await;
        match transaction_result {
            Err(operation_error) => Err(operation_error),
            Ok(binding) => close_result.map(|()| binding),
        }
    }

    /**
     * Lọc session registry theo DB clock và trạng thái account; không dùng positive cache cho quyền.
     * Input
     * Param: session_ids — ID của các socket trên instance gọi, bind bằng array UUID.
     * Output: subset còn session/account active; phiên hết hạn hoặc bị revoke bị loại ngay.
     * Errors: lỗi SQL được chuẩn hóa thành unavailable, không trả SQL hoặc connection detail.
     */
    async fn active_realtime_sessions(
        &self,
        session_ids: Vec<Uuid>,
    ) -> Result<HashSet<Uuid>, ApplicationError> {
        if session_ids.is_empty() {
            return Ok(HashSet::new());
        }
        // DB clock là nguồn expiry; query chỉ xét ID từ registry instance này, không quét hoặc xuất session khác.
        let active = query_scalar::<_, Uuid>(ACTIVE_REALTIME_SESSIONS_QUERY)
            .bind(session_ids)
            .fetch_all(&self.pool)
            .await
            .map_err(storage_error)?;
        Ok(active.into_iter().collect())
    }

    /**
     * Kiểm session trước ACK với timeout transaction-local rồi đóng checkout trước khi route nhả quota.
     * Input
     * Param: session_id — session đã lấy từ binding ticket được consume trong cùng handshake.
     * Output: true nếu session/account còn active theo clock DB; false nếu query không trả session này.
     * Errors: lỗi query hoặc đóng connection được chuẩn hóa thành unavailable, không lộ SQL/detail.
     * Side effects: checkout một connection riêng, rollback nếu query lỗi và đợi close trước khi future trả về.
     */
    async fn active_realtime_session_for_handshake(
        &self,
        session_id: Uuid,
    ) -> Result<bool, ApplicationError> {
        let mut connection = self.pool.acquire().await.map_err(storage_error)?;
        let transaction_result =
            tokio::time::timeout(REALTIME_HANDSHAKE_TRANSACTION_TIMEOUT, async {
                sqlx::query("BEGIN")
                    .execute(&mut *connection)
                    .await
                    .map_err(storage_error)?;
                apply_realtime_handshake_timeouts(&mut connection).await?;
                let active_result = query_scalar::<_, Uuid>(ACTIVE_REALTIME_SESSIONS_QUERY)
                    .bind(vec![session_id])
                    .fetch_all(&mut *connection)
                    .await
                    .map(|active| active.contains(&session_id))
                    .map_err(storage_error);

                match active_result {
                    Ok(is_active) => sqlx::query("COMMIT")
                        .execute(&mut *connection)
                        .await
                        .map(|_| is_active)
                        .map_err(storage_error),
                    Err(operation_error) => {
                        match sqlx::query("ROLLBACK").execute(&mut *connection).await {
                            Ok(_) => Err(operation_error),
                            Err(rollback_error) => Err(storage_error(rollback_error)),
                        }
                    }
                }
            })
            .await
            .unwrap_or(Err(ApplicationError::Unavailable));

        // Timeout hủy thao tác transaction nhưng checkout còn sống ở đây cho đến explicit close hoặc discard.
        let close_result = close_realtime_handshake_checkout(connection).await;
        match (transaction_result, close_result) {
            (Err(query_error), _) => Err(query_error),
            (Ok(is_active), Ok(())) => Ok(is_active),
            (Ok(_), Err(close_error)) => Err(close_error),
        }
    }
}

/**
 * Đóng hoặc discard checkout theo deadline để route chỉ nhả DB quota sau khi pool slot đã được giải phóng.
 * Input
 * Param: connection — checkout riêng của handshake, không còn được mượn bởi transaction future.
 * Errors: lỗi hoặc timeout close thành `Unavailable`; SQLx close future bị drop sẽ loại raw connection khỏi pool.
 * Side effects: chờ explicit close tối đa hai giây, giữ pool permit trong thời gian close.
 */
async fn close_realtime_handshake_checkout(
    connection: PoolConnection<Postgres>,
) -> Result<(), ApplicationError> {
    // SQLx giữ pool permit trong `PoolConnection::close`; nếu hết giới hạn, drop future làm rơi floating checkout.
    match tokio::time::timeout(
        REALTIME_HANDSHAKE_CHECKOUT_CLOSE_TIMEOUT,
        connection.close(),
    )
    .await
    {
        Ok(Ok(())) => Ok(()),
        Ok(Err(_)) | Err(_) => Err(ApplicationError::Unavailable),
    }
}

/**
 * Giới hạn thời gian khóa và câu lệnh trong transaction của handshake để DB tự hủy chờ kéo dài.
 * Input
 * Param: connection — checkout riêng đang ở trong transaction trước khi đọc hoặc consume ticket.
 * Errors: lỗi đặt timeout được chuẩn hóa thành lỗi storage để caller rollback và đóng checkout.
 */
async fn apply_realtime_handshake_timeouts(
    connection: &mut PgConnection,
) -> Result<(), ApplicationError> {
    sqlx::query(SET_REALTIME_HANDSHAKE_TIMEOUTS_QUERY)
        .bind(REALTIME_HANDSHAKE_STATEMENT_TIMEOUT)
        .bind(REALTIME_HANDSHAKE_LOCK_TIMEOUT)
        .execute(&mut *connection)
        .await
        .map_err(storage_error)?;
    Ok(())
}

/**
 * Đọc binding chỉ sau CAS consume trong cùng checkout transaction để không phát authority cho ticket replay.
 * Input
 * Param: connection — checkout đang ở trạng thái transaction sau `BEGIN`.
 * Param: digest — digest ticket được truyền bằng bind, không ghép vào SQL.
 * Output: binding của ticket thắng hoặc None khi CAS không thắng.
 * Errors: lỗi query/row mapping được chuẩn hóa; caller chịu trách nhiệm rollback và đóng checkout khi lỗi.
 */
async fn consume_ticket_on_connection(
    connection: &mut PgConnection,
    digest: [u8; 32],
) -> Result<Option<RealtimeBinding>, ApplicationError> {
    // Function PostgreSQL kiểm current versions và expiry; giữ CAS, quyền và binding trong cùng transaction.
    // Digest chỉ đi qua bind; không lắp raw ticket vào SQL hoặc lỗi.
    let consumed: bool = sqlx::query_scalar("SELECT public.consume_websocket_ticket($1)")
        .bind(digest.as_slice())
        .fetch_one(&mut *connection)
        .await
        .map_err(storage_error)?;
    if !consumed {
        return Ok(None);
    }
    let row=sqlx::query("SELECT workspace_id,user_id,session_id,grant_generation,workspace_authorization_version,membership_authorization_version FROM websocket_tickets WHERE ticket_digest=$1")
        .bind(digest.as_slice()).fetch_one(&mut *connection).await.map_err(storage_error)?;
    Ok(Some(RealtimeBinding {
        workspace_id: row.try_get("workspace_id").map_err(storage_error)?,
        user_id: row.try_get("user_id").map_err(storage_error)?,
        session_id: row.try_get("session_id").map_err(storage_error)?,
        grant_generation: row.try_get("grant_generation").map_err(storage_error)?,
        workspace_authorization_version: row
            .try_get("workspace_authorization_version")
            .map_err(storage_error)?,
        membership_authorization_version: row
            .try_get("membership_authorization_version")
            .map_err(storage_error)?,
    }))
}

impl RealtimeTransaction for PgUnitOfWork {
    /// Bind đủ tenant/principal/current grant/auth-version; TTL được schema kiểm lại.
    async fn insert_ticket(&mut self, ticket: &NewWebSocketTicket) -> Result<(), ApplicationError> {
        sqlx::query("INSERT INTO websocket_tickets(ticket_id,ticket_digest,workspace_id,user_id,session_id,grant_generation,workspace_authorization_version,membership_authorization_version,issued_at,expires_at) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)")
            .bind(ticket.ticket_id).bind(ticket.digest.as_slice()).bind(ticket.workspace_id).bind(ticket.user_id).bind(ticket.session_id).bind(ticket.grant_generation)
            .bind(ticket.workspace_authorization_version).bind(ticket.membership_authorization_version).bind(ticket.issued_at).bind(ticket.expires_at)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}

/// Projection nội bộ đã giới hạn cột, còn phải kiểm tra kiểu trước khi tạo frame.
pub struct RealtimeOutboxRow {
    pub event_id: Uuid,
    pub event_type: String,
    pub resource_id: Option<String>,
    pub revision: Option<String>,
    pub created_at: chrono::DateTime<chrono::Utc>,
    pub occurred_at: Option<String>,
    pub data: String,
}

pub struct RuleRealtimeOutboxRow {
    pub event_id: Uuid,
    pub rule_id: Uuid,
    pub revision: i64,
    pub occurred_at: chrono::DateTime<chrono::Utc>,
}

impl PgIdentityStore {
    /**
     * Kiểm binding hiện hành và quyền đọc toàn bộ batch theo một snapshot SQL.
     * Input
     * Param: binding — phiên, workspace và phiên bản quyền từ ticket đã consume.
     * Param: kinds — loại resource đã qua allowlist giao thức.
     * Param: ids — UUID đối ứng theo thứ tự với kinds.
     * Param: allow_archived_dashboard — chỉ dùng trước khi báo xóa cho owner hiện hành.
     * Output: None nếu binding mất quyền, Some(false) nếu batch có resource không đọc được.
     * Errors: lỗi truy vấn buộc caller đóng socket hoặc từ chối ACK.
     */
    pub async fn authorize_realtime_resources(
        &self,
        binding: &RealtimeBinding,
        kinds: &[&str],
        ids: &[Uuid],
        allow_archived_dashboard: bool,
        rule_projection_enabled: bool,
    ) -> Result<Option<bool>, ApplicationError> {
        // Kiểm cùng fence như consume_websocket_ticket; UUID và phiên bản đều lấy từ binding server.
        // Resource được join cùng workspace, áp policy owner dashboard và Admin/owner Device.
        let query = "WITH authority AS (
                SELECT m.role FROM public.sessions s
                JOIN public.users u ON u.user_id=s.user_id
                JOIN public.workspaces w ON w.workspace_id=$3
                JOIN public.memberships m ON (m.workspace_id,m.user_id)=(w.workspace_id,u.user_id)
                JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)=
                     (m.workspace_id,m.user_id,m.current_grant_generation)
                WHERE s.session_id=$1 AND u.user_id=$2 AND s.revoked_at IS NULL
                    AND s.expires_at>clock_timestamp() AND NOT s.limited
                    AND u.account_status='ACTIVE' AND NOT u.must_change_password
                    AND w.status='ACTIVE' AND w.authorization_version=$4
                    AND m.status='ACTIVE' AND m.authorization_version=$5
                    AND m.current_grant_generation=$6 AND g.revoked_at IS NULL
             )
             SELECT NOT EXISTS (
                SELECT 1 FROM unnest($7::text[], $8::uuid[]) AS requested(kind,id)
                WHERE NOT CASE requested.kind
                  WHEN 'DASHBOARD' THEN EXISTS (
                    SELECT 1 FROM public.dashboards dashboard
                    WHERE dashboard.workspace_id=$3 AND dashboard.dashboard_id=requested.id
                      AND dashboard.owner_user_id=$2
                      AND (dashboard.lifecycle_status='ACTIVE' OR $9))
                  WHEN 'DEVICE' THEN EXISTS (
                    SELECT 1 FROM public.devices device
                    WHERE device.workspace_id=$3 AND device.device_id=requested.id
                      AND device.lifecycle_status<>'ARCHIVED'
                      AND (authority.role='ADMIN' OR device.owner_user_id=$2))
                  WHEN 'COMMAND' THEN EXISTS (
                    SELECT 1 FROM public.commands command JOIN public.devices device
                      ON (device.workspace_id,device.device_id)=(command.workspace_id,command.device_id)
                    WHERE command.workspace_id=$3 AND command.command_id=requested.id
                      AND (authority.role='ADMIN' OR device.owner_user_id=$2))
                  ELSE FALSE END
             ) FROM authority";
        // Legacy không tham chiếu bảng rules, nên quyền của launcher cũ vẫn giữ nguyên.
        let query = if rule_projection_enabled && kinds.contains(&"RULE") {
            std::borrow::Cow::Owned(query.replace("ELSE FALSE END", "WHEN 'RULE' THEN EXISTS (
                    SELECT 1 FROM public.rules rule WHERE rule.workspace_id=$3 AND rule.rule_id=requested.id
                      AND rule.owner_user_id=$2) ELSE FALSE END"))
        } else {
            std::borrow::Cow::Borrowed(query)
        };
        // Composition cũ giữ nguyên query nếu socket chưa subscribe loại resource Batch 2B.
        let query = if kinds.iter().any(|kind| {
            matches!(
                *kind,
                "EXECUTION" | "EVENT" | "NOTIFICATION" | "NOTIFICATION_FEED"
            )
        }) {
            std::borrow::Cow::Owned(query.replace("ELSE FALSE END", "WHEN 'EXECUTION' THEN
                public.can_read_batch2b_realtime_v1($3,$2,authority.role,requested.kind,requested.id)
              WHEN 'EVENT' THEN public.can_read_batch2b_realtime_v1($3,$2,authority.role,requested.kind,requested.id)
              WHEN 'NOTIFICATION' THEN public.can_read_batch2b_realtime_v1($3,$2,authority.role,requested.kind,requested.id)
              WHEN 'NOTIFICATION_FEED' THEN requested.id=$2
              ELSE FALSE END"))
        } else {
            query
        };
        sqlx::query_scalar(&query)
            .bind(binding.session_id)
            .bind(binding.user_id)
            .bind(binding.workspace_id)
            .bind(binding.workspace_authorization_version)
            .bind(binding.membership_authorization_version)
            .bind(binding.grant_generation)
            .bind(kinds)
            .bind(ids)
            .bind(allow_archived_dashboard)
            .fetch_optional(&self.pool)
            .await
            .map_err(storage_error)
    }

    /// Đọc projection RULE riêng đã lọc metadata; caller vẫn phải kiểm current owner trước khi gửi.
    pub async fn rule_realtime_outbox_event(
        &self,
        workspace: Uuid,
        event: Uuid,
    ) -> Result<Option<RuleRealtimeOutboxRow>, ApplicationError> {
        self.read_rule_outbox_projection(workspace, event, false)
            .await
    }

    /// Đọc SQL v2 riêng cho publication fixture; caller giữ cùng quyền owner trước khi gửi.
    pub async fn rule_publication_outbox_event(
        &self,
        workspace: Uuid,
        event: Uuid,
    ) -> Result<Option<RuleRealtimeOutboxRow>, ApplicationError> {
        self.read_rule_outbox_projection(workspace, event, true)
            .await
    }

    /// Chọn một routine cố định theo phiên bản source; bind scope từ ticket và UUID của notice.
    async fn read_rule_outbox_projection(
        &self,
        workspace: Uuid,
        event: Uuid,
        publication: bool,
    ) -> Result<Option<RuleRealtimeOutboxRow>, ApplicationError> {
        let statement = if publication {
            "SELECT event_id,rule_id,revision,occurred_at FROM public.read_rule_publication_outbox_v2($1,$2)"
        } else {
            "SELECT event_id,rule_id,revision,occurred_at FROM public.read_rule_realtime_outbox_v1($1,$2)"
        };
        let row: Option<(Uuid, Uuid, i64, chrono::DateTime<chrono::Utc>)> =
            sqlx::query_as(statement)
                .bind(workspace)
                .bind(event)
                .fetch_optional(&self.pool)
                .await
                .map_err(storage_error)?;
        Ok(row.map(
            |(event_id, rule_id, revision, occurred_at)| RuleRealtimeOutboxRow {
                event_id,
                rule_id,
                revision,
                occurred_at,
            },
        ))
    }

    /**
     * Tìm occurrence đã commit trong đúng workspace; NOTIFY chỉ là gợi ý đọc.
     * Input
     * Param: workspace_id — tenant từ ticket đã consume.
     * Param: event_id — khóa outbox từ notice PostgreSQL.
     * Output: projection v1 hoặc None khi notice không thuộc workspace.
     * Errors: lỗi query dừng luồng để client đồng bộ lại.
     */
    pub async fn realtime_outbox_event(
        &self,
        workspace_id: Uuid,
        event_id: Uuid,
    ) -> Result<Option<RealtimeOutboxRow>, ApplicationError> {
        self.read_realtime_projection(workspace_id, event_id, false)
            .await
    }

    /// Đọc feed Batch 2B chỉ chứa metadata đã allowlist; caller kiểm object policy trước khi gửi.
    pub async fn batch2b_realtime_outbox_event(
        &self,
        workspace_id: Uuid,
        event_id: Uuid,
    ) -> Result<Option<RealtimeOutboxRow>, ApplicationError> {
        self.read_realtime_projection(workspace_id, event_id, true)
            .await
    }

    /// Chọn projection cố định của composition theo workspace và event ID đã bind.
    async fn read_realtime_projection(
        &self,
        workspace_id: Uuid,
        event_id: Uuid,
        batch2b: bool,
    ) -> Result<Option<RealtimeOutboxRow>, ApplicationError> {
        // Truy vấn theo PK và workspace bind; projection không đọc payload gốc.
        let statement = if batch2b {
            "SELECT event_id,event_type,resource_id,revision,created_at,occurred_at,data::text
             FROM public.read_batch2b_realtime_outbox_v1($1,$2)"
        } else {
            "SELECT event_id,event_type,resource_id,revision,created_at,occurred_at,data::text
             FROM public.read_realtime_outbox_v1($1,$2)"
        };
        let row = sqlx::query(statement)
            .bind(workspace_id)
            .bind(event_id)
            .fetch_optional(&self.pool)
            .await
            .map_err(storage_error)?;
        row.map(|row| {
            Ok(RealtimeOutboxRow {
                event_id: row.try_get("event_id")?,
                event_type: row.try_get("event_type")?,
                resource_id: row.try_get("resource_id")?,
                revision: row.try_get("revision")?,
                created_at: row.try_get("created_at")?,
                occurred_at: row.try_get("occurred_at")?,
                data: row.try_get("data")?,
            })
        })
        .transpose()
        .map_err(storage_error)
    }
}
