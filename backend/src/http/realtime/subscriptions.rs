//! Phạm vi subscribe theo socket và cầu nối từ outbox đã commit.

use super::{
    CommittedPresenceTransition, PresenceReason, PresenceState, PresenceTarget,
    map_committed_transition,
};
use chrono::{DateTime, Utc};
use iot_domain::realtime::RealtimeBinding;
use iot_postgres::{PgIdentityStore, RealtimeOutboxRow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::{PgPool, postgres::PgListener};
use std::{
    collections::HashSet,
    num::NonZeroU64,
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use tokio::{
    sync::{OnceCell, broadcast, watch},
    time,
};
use uuid::Uuid;

#[cfg(test)]
mod tests;

// Giữ kích thước message và tổng quyền trên mỗi socket hữu hạn.
pub(super) const MAX_SUBSCRIPTION_BYTES: usize = 8 * 1024;
const MAX_RESOURCES: usize = 64;
const MAX_REQUEST_ID_BYTES: usize = 64;
// Giới hạn notice chờ xử lý; chậm hơn bộ đệm phải reconnect và đọc lại snapshot.
const OUTBOX_BUFFER: usize = 128;
const OUTBOX_CHANNEL: &str = "iot_realtime_outbox_v1";
const PUBLICATION_CHANNEL: &str = "iot_rule_publication_outbox_v2";
const STORAGE_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
enum ResourceType {
    Dashboard,
    Device,
    Command,
    Rule,
    Event,
    Notification,
    NotificationFeed,
    Execution,
}

impl ResourceType {
    /// Trả tên allowlist cho truy vấn policy, tránh nhận tên bảng từ client.
    fn as_str(self) -> &'static str {
        match self {
            Self::Dashboard => "DASHBOARD",
            Self::Device => "DEVICE",
            Self::Command => "COMMAND",
            Self::Rule => "RULE",
            Self::Event => "EVENT",
            Self::Notification => "NOTIFICATION",
            Self::NotificationFeed => "NOTIFICATION_FEED",
            Self::Execution => "EXECUTION",
        }
    }

    /// Các resource của projection Batch 2B cần capability riêng khi subscribe.
    const fn is_batch2b(self) -> bool {
        matches!(
            self,
            Self::Event | Self::Notification | Self::NotificationFeed | Self::Execution
        )
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Resource {
    resource_type: ResourceType,
    resource_id: Uuid,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Operation {
    Subscribe,
    Unsubscribe,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Request {
    #[serde(rename = "type")]
    operation: Operation,
    request_id: String,
    resources: Vec<Resource>,
}

/// Trạng thái subscription chỉ thuộc socket hiện tại, không tái sử dụng khi reconnect.
#[derive(Default)]
pub(super) struct Subscriptions {
    resources: HashSet<Resource>,
    notices: Option<broadcast::Receiver<Option<Uuid>>>,
}

/// Dùng chung một LISTEN checkout cho mọi socket; mỗi notice chỉ gồm UUID occurrence.
pub(in crate::http) struct SubscriptionSource {
    pool: PgPool,
    store: PgIdentityStore,
    sender: broadcast::Sender<Option<Uuid>>,
    ready: Arc<AtomicBool>,
    started: OnceCell<watch::Sender<()>>,
    rule_projection_enabled: bool,
    rule_publication_enabled: bool,
    batch2b_projection_enabled: bool,
}

impl SubscriptionSource {
    /// Giữ writer pool hiện hành; chỉ tạo LISTEN khi có subscribe hợp lệ cần feed.
    pub(in crate::http) fn new(pool: PgPool) -> Self {
        let (sender, _) = broadcast::channel(OUTBOX_BUFFER);
        Self {
            store: PgIdentityStore::new(pool.clone()),
            pool,
            sender,
            ready: Arc::new(AtomicBool::new(false)),
            started: OnceCell::new(),
            rule_projection_enabled: false,
            rule_publication_enabled: false,
            batch2b_projection_enabled: false,
        }
    }

    /// Bật RULE tại composition local sau kiểm quyền đọc projection và cột owner.
    #[cfg(feature = "integrated-lab")]
    pub(in crate::http) async fn with_rule_projection(
        &self,
        publication: bool,
    ) -> Result<Self, sqlx::Error> {
        sqlx::query("SELECT event_id FROM public.read_rule_realtime_outbox_v1($1,$1)")
            .bind(Uuid::nil())
            .execute(&self.pool)
            .await?;
        sqlx::query("SELECT workspace_id,rule_id,owner_user_id FROM public.rules WHERE false")
            .execute(&self.pool)
            .await?;
        if publication {
            sqlx::query("SELECT event_id FROM public.read_rule_publication_outbox_v2($1,$1)")
                .bind(Uuid::nil())
                .execute(&self.pool)
                .await?;
        }
        let mut source = Self::new(self.pool.clone());
        source.rule_projection_enabled = true;
        source.rule_publication_enabled = publication;
        source.batch2b_projection_enabled = self.batch2b_projection_enabled;
        Ok(source)
    }

    /// Kiểm projection của composition mới mà không mở thêm quyền đối với socket legacy.
    #[cfg(feature = "integrated-lab")]
    pub(in crate::http) async fn with_batch2b_projection(&self) -> Result<Self, sqlx::Error> {
        sqlx::query("SELECT event_id FROM public.read_batch2b_realtime_outbox_v1($1,$1)")
            .bind(Uuid::nil())
            .execute(&self.pool)
            .await?;
        sqlx::query("SELECT public.can_read_batch2b_realtime_v1($1,$1,'USER','EXECUTION',$1)")
            .bind(Uuid::nil())
            .execute(&self.pool)
            .await?;
        let mut source = Self::new(self.pool.clone());
        source.rule_projection_enabled = self.rule_projection_enabled;
        source.rule_publication_enabled = self.rule_publication_enabled;
        source.batch2b_projection_enabled = true;
        Ok(source)
    }

    /// Đăng ký receiver trước ACK; nếu feed chưa sẵn sàng thì caller đóng để đồng bộ lại.
    async fn receiver(&self) -> Option<broadcast::Receiver<Option<Uuid>>> {
        // Pool đơn không thể dành một checkout LISTEN và truy vấn quyền đồng thời.
        if self.pool.options().get_max_connections() < 2 {
            return None;
        }
        time::timeout(
            STORAGE_TIMEOUT,
            self.started.get_or_try_init(|| async {
                let listener = open_listener(&self.pool, self.rule_publication_enabled).await?;
                let (stop, stopped) = watch::channel(());
                self.ready.store(true, Ordering::Release);
                tokio::spawn(run_listener(
                    listener,
                    self.pool.clone(),
                    self.sender.clone(),
                    self.ready.clone(),
                    stopped,
                    self.rule_publication_enabled,
                ));
                Ok::<_, sqlx::Error>(stop)
            }),
        )
        .await
        .ok()?
        .ok()?;
        let receiver = self.sender.subscribe();
        self.ready.load(Ordering::Acquire).then_some(receiver)
    }

    /**
     * So khớp nguồn quyền hiện hành cho batch trước khi thêm resource hoặc gửi frame.
     * Input
     * Param: binding — nguồn tenant và principal từ ticket.
     * Param: resources — danh sách đã kiểm kiểu và kích thước.
     * Param: deleted_dashboard — cho phép owner nhận đúng invalidation xóa.
     * Output: Some(true/false) cho binding còn hiệu lực hoặc None khi phải ngắt socket.
     */
    async fn authorize(
        &self,
        binding: &RealtimeBinding,
        resources: &[Resource],
        deleted_dashboard: bool,
    ) -> Option<bool> {
        let kinds: Vec<_> = resources
            .iter()
            .map(|resource| resource.resource_type.as_str())
            .collect();
        let ids: Vec<_> = resources
            .iter()
            .map(|resource| resource.resource_id)
            .collect();
        time::timeout(
            STORAGE_TIMEOUT,
            self.store.authorize_realtime_resources(
                binding,
                &kinds,
                &ids,
                deleted_dashboard,
                self.rule_projection_enabled,
            ),
        )
        .await
        .ok()?
        .ok()?
    }
}

/**
 * Xác minh projection migration tồn tại rồi LISTEN; tránh ACK khi thiếu feed ở deployment.
 * Param: pool — pool backend đang chạy với role runtime.
 * Output: listener nhận thông báo sau commit; Errors: thiếu schema/quyền/kết nối.
 */
async fn open_listener(pool: &PgPool, publication: bool) -> Result<PgListener, sqlx::Error> {
    let mut listener = PgListener::connect_with(pool).await?;
    // Dùng cùng checkout để xác nhận quyền đọc projection mà không mượn slot thứ hai.
    sqlx::query("SELECT event_id FROM public.read_realtime_outbox_v1($1,$1)")
        .bind(Uuid::nil())
        .execute(&mut listener)
        .await?;
    listener.eager_reconnect(false);
    listener.listen(OUTBOX_CHANNEL).await?;
    if publication {
        sqlx::query("SELECT event_id FROM public.read_rule_publication_outbox_v2($1,$1)")
            .bind(Uuid::nil())
            .execute(&mut listener)
            .await?;
        listener.listen(PUBLICATION_CHANNEL).await?;
    }
    Ok(listener)
}

/**
 * Phân phối ID sau commit, báo gap khi mất LISTEN và kết thúc cùng HTTP state.
 * Param: listener — checkout hiện đã LISTEN.
 * Param: pool — nguồn checkout sau lỗi.
 * Param: sender — kênh bounded chỉ mang ID, None báo gap.
 * Param: ready — chặn subscribe khi listener chưa phục hồi.
 * Param: stopped — đóng khi chủ sở hữu HTTP state được giải phóng.
 */
async fn run_listener(
    mut listener: PgListener,
    pool: PgPool,
    sender: broadcast::Sender<Option<Uuid>>,
    ready: Arc<AtomicBool>,
    mut stopped: watch::Receiver<()>,
    publication: bool,
) {
    loop {
        let notice = tokio::select! {
            _ = stopped.changed() => return,
            notice = listener.try_recv() => notice,
        };
        if let Ok(Some(notice)) = notice {
            if let Ok(id) = Uuid::parse_str(notice.payload()) {
                let _ = sender.send(Some(id));
            }
            continue;
        }

        // Gap khiến mọi receiver hiện hành reconnect; không im lặng bỏ mất invalidation.
        ready.store(false, Ordering::Release);
        let _ = sender.send(None);
        drop(listener);
        loop {
            tokio::select! {
                _ = stopped.changed() => return,
                _ = pool.close_event() => return,
                () = time::sleep(Duration::from_secs(1)) => {}
            }
            if let Ok(Ok(reconnected)) =
                time::timeout(STORAGE_TIMEOUT, open_listener(&pool, publication)).await
            {
                listener = reconnected;
                ready.store(true, Ordering::Release);
                break;
            }
        }
    }
}

impl Subscriptions {
    /**
     * Xử lý batch nguyên tử và tạo response trước khi vòng socket nhận notice kế tiếp.
     * Param: source — nguồn kiểm quyền và thông báo đã commit.
     * Param: binding — binding bất biến của socket.
     * Param: text — JSON từ client.
     * Output: frame ACK/lỗi hoặc None để đóng socket khi mất quyền hay feed.
     */
    pub(super) async fn apply(
        &mut self,
        source: &SubscriptionSource,
        binding: &RealtimeBinding,
        text: &str,
    ) -> Option<Value> {
        let Ok(request) = serde_json::from_str::<Request>(text) else {
            return Some(error(None, "INVALID_SUBSCRIPTION"));
        };
        if !source.rule_projection_enabled
            && request
                .resources
                .iter()
                .any(|resource| resource.resource_type == ResourceType::Rule)
        {
            return Some(error(None, "INVALID_SUBSCRIPTION"));
        }
        if !source.batch2b_projection_enabled
            && request
                .resources
                .iter()
                .any(|resource| resource.resource_type.is_batch2b())
        {
            return Some(error(None, "INVALID_SUBSCRIPTION"));
        }
        let request_id = request.request_id.as_str();
        let id_valid = !request_id.is_empty()
            && request_id.len() <= MAX_REQUEST_ID_BYTES
            && request_id.bytes().all(|byte| byte.is_ascii_graphic());
        let requested: HashSet<_> = request.resources.iter().copied().collect();
        if !id_valid
            || requested.is_empty()
            || requested.len() != request.resources.len()
            || requested.len() > MAX_RESOURCES
            || requested
                .iter()
                .any(|resource| resource.resource_id.is_nil())
        {
            return Some(error(
                id_valid.then_some(request_id),
                "INVALID_SUBSCRIPTION",
            ));
        }
        let ack = match request.operation {
            Operation::Subscribe => {
                if self.resources.union(&requested).count() > MAX_RESOURCES {
                    return Some(error(Some(request_id), "INVALID_SUBSCRIPTION"));
                }
                if !source.authorize(binding, &request.resources, false).await? {
                    return Some(error(Some(request_id), "RESOURCE_NOT_FOUND"));
                }
                if self.notices.is_none() {
                    self.notices = Some(source.receiver().await?);
                    // LISTEN có thể mất thời gian; kiểm quyền lần cuối trước ACK đầu tiên.
                    if !source.authorize(binding, &request.resources, false).await? {
                        self.notices = None;
                        return Some(error(Some(request_id), "RESOURCE_NOT_FOUND"));
                    }
                }
                self.resources.extend(requested);
                "subscribe.ack"
            }
            Operation::Unsubscribe => {
                source.authorize(binding, &[], false).await?;
                self.resources
                    .retain(|resource| !requested.contains(resource));
                if self.resources.is_empty() {
                    self.notices = None;
                }
                "unsubscribe.ack"
            }
        };
        Some(json!({"type": ack, "requestId": request_id, "resources": request.resources}))
    }

    /// Chờ notice chỉ khi đã subscribe; lag hoặc mất feed buộc resync toàn socket.
    pub(super) async fn next_notice(&mut self) -> Option<Uuid> {
        match &mut self.notices {
            Some(receiver) => receiver.recv().await.ok().flatten(),
            None => std::future::pending().await,
        }
    }

    /// Kiểm binding định kỳ ngay cả khi không có invalidation cho resource đang theo dõi.
    pub(super) async fn binding_active(
        &self,
        source: &SubscriptionSource,
        binding: &RealtimeBinding,
    ) -> bool {
        self.resources.is_empty() || source.authorize(binding, &[], false).await == Some(true)
    }

    /**
     * Đọc occurrence theo tenant, lọc đăng ký và kiểm lại quyền trước khi chuyển frame tới socket.
     * Param: source — projection outbox và truy vấn quyền hiện hành.
     * Param: binding — tenant/principal đã xác thực của socket.
     * Param: id — khóa occurrence, không phải payload tin cậy.
     * Output: frame hợp lệ, None khi không liên quan hoặc Err khi phải đóng socket.
     */
    pub(super) async fn event(
        &self,
        source: &SubscriptionSource,
        binding: &RealtimeBinding,
        id: Uuid,
    ) -> Result<Option<Value>, ()> {
        let row = time::timeout(
            STORAGE_TIMEOUT,
            source.store.realtime_outbox_event(binding.workspace_id, id),
        )
        .await
        .map_err(|_| ())?
        .map_err(|_| ())?;
        let mut frame = row.and_then(|row| event_frame(binding.workspace_id, row));
        if frame.is_none()
            && source.rule_projection_enabled
            && self
                .resources
                .iter()
                .any(|resource| resource.resource_type == ResourceType::Rule)
        {
            let mut row = time::timeout(
                STORAGE_TIMEOUT,
                source
                    .store
                    .rule_realtime_outbox_event(binding.workspace_id, id),
            )
            .await
            .map_err(|_| ())?
            .map_err(|_| ())?;
            if row.is_none() && source.rule_publication_enabled {
                row = time::timeout(
                    STORAGE_TIMEOUT,
                    source
                        .store
                        .rule_publication_outbox_event(binding.workspace_id, id),
                )
                .await
                .map_err(|_| ())?
                .map_err(|_| ())?;
            }
            frame = row.map(|row| (Resource{resource_type:ResourceType::Rule,resource_id:row.rule_id},
                json!({"eventId":row.event_id,"type":"config.updated","workspaceId":binding.workspace_id,
                    "resourceId":row.rule_id,"revision":row.revision,"occurredAt":row.occurred_at,
                    "data":{"resourceType":"RULE","changeKind":"UPDATED"}})));
        }
        if frame.is_none()
            && source.batch2b_projection_enabled
            && self
                .resources
                .iter()
                .any(|resource| resource.resource_type.is_batch2b())
        {
            frame = time::timeout(
                STORAGE_TIMEOUT,
                source
                    .store
                    .batch2b_realtime_outbox_event(binding.workspace_id, id),
            )
            .await
            .map_err(|_| ())?
            .map_err(|_| ())?
            .and_then(|row| event_frame(binding.workspace_id, row));
        }
        let Some((resource, event)) = frame else {
            return Ok(None);
        };
        let direct = self.resources.contains(&resource);
        // Feed chỉ dùng actor của ticket. Resource phát ra vẫn là Notification thật để client dedupe/refetch.
        let inbox = resource.resource_type == ResourceType::Notification
            && self.resources.contains(&Resource {
                resource_type: ResourceType::NotificationFeed,
                resource_id: binding.user_id,
            });
        if !direct && !inbox {
            return Ok(None);
        }
        let deleted_dashboard = resource.resource_type == ResourceType::Dashboard
            && event["data"]["changeKind"] == "DELETED";
        match source
            .authorize(binding, &[resource], deleted_dashboard)
            .await
        {
            Some(true) => Ok(Some(event)),
            // Một occurrence của recipient khác là bình thường trên channel nội bộ; không ngắt feed.
            Some(false) if inbox && !direct => Ok(None),
            Some(false) | None => Err(()),
        }
    }
}

/// Trả mã lỗi ổn định và chỉ phản chiếu requestId đã qua giới hạn, không phản chiếu resource.
fn error(request_id: Option<&str>, code: &str) -> Value {
    json!({"type": "error", "requestId": request_id, "code": code})
}

/** Parse timestamp có timezone để serializer luôn xuất UTC. */
fn timestamp(value: &str) -> Option<DateTime<Utc>> {
    value.parse().ok()
}

/**
 * Ánh xạ cột từ outbox v1 sang metadata allowlist; không chuyển tiếp JSON gốc.
 * Param: workspace_id — workspace đã được đối chiếu khi tải occurrence.
 * Param: row — projection đã commit thuộc workspace.
 * Output: resource để lọc đăng ký và frame hợp lệ, None với dữ liệu ngoài contract.
 */
fn event_frame(workspace_id: Uuid, row: RealtimeOutboxRow) -> Option<(Resource, Value)> {
    let resource_id = row.resource_id?.parse().ok()?;
    let revision: Option<NonZeroU64> = if row.event_type == "telemetry.stored" {
        None
    } else {
        row.revision.as_deref().and_then(|value| value.parse().ok())
    };
    let data: Value = serde_json::from_str(&row.data).ok()?;
    let (resource_type, metadata, occurred_at) = match row.event_type.as_str() {
        "telemetry.stored" => (
            ResourceType::Device,
            json!({}),
            timestamp(row.occurred_at.as_deref()?)?,
        ),
        "device.updated" => {
            revision?;
            let fields = data["changedFields"].as_array()?;
            if fields.is_empty()
                || fields.len() > 3
                || fields
                    .iter()
                    .any(|field| !matches!(field.as_str(), Some("name" | "room" | "tags")))
            {
                return None;
            }
            (
                ResourceType::Device,
                json!({"resourceType": "DEVICE", "changeKind": "UPDATED", "changedFields": fields}),
                row.created_at,
            )
        }
        "config.updated" => {
            revision?;
            let change = data["changeKind"].as_str()?;
            if !matches!(change, "UPDATED" | "DELETED") {
                return None;
            }
            (
                ResourceType::Dashboard,
                json!({"resourceType": "DASHBOARD", "changeKind": change}),
                timestamp(row.occurred_at.as_deref()?)?,
            )
        }
        "command.updated" => {
            revision?;
            let device_id: Uuid = data["deviceId"].as_str()?.parse().ok()?;
            (
                ResourceType::Command,
                json!({"deviceId": device_id}),
                timestamp(row.occurred_at.as_deref()?)?,
            )
        }
        "event.updated" => {
            revision?;
            let state = data["state"].as_str()?;
            if !matches!(state, "OPEN" | "ACKNOWLEDGED" | "RESOLVED") {
                return None;
            }
            (
                ResourceType::Event,
                json!({"state":state}),
                timestamp(row.occurred_at.as_deref()?)?,
            )
        }
        "execution.updated" => {
            revision?;
            let rule_id: Uuid = data["ruleId"].as_str()?.parse().ok()?;
            (
                ResourceType::Execution,
                json!({"ruleId":rule_id}),
                timestamp(row.occurred_at.as_deref()?)?,
            )
        }
        "notification.created" | "notification.updated" => {
            let occurred_at = timestamp(row.occurred_at.as_deref()?)?;
            let kind = data["kind"].as_str()?;
            let event: Option<Uuid> = serde_json::from_value(data["eventId"].clone()).ok()?;
            if data["schemaVersion"] != 1
                || data["notificationId"].as_str()?.parse::<Uuid>().ok()? != resource_id
                || !matches!((kind, event), ("EVENT", Some(_)) | ("PUSH_TEST", None))
            {
                return None;
            }
            let mut metadata =
                json!({"schemaVersion":1,"notificationId":resource_id,"eventId":event,"kind":kind});
            match row.event_type.as_str() {
                "notification.created" if revision?.get() == 1 && kind == "EVENT" => {}
                "notification.updated" if revision?.get() == 2 && data["revision"] == 2 => {
                    let read_at = timestamp(data["readAt"].as_str()?)?;
                    let updated_at = timestamp(data["updatedAt"].as_str()?)?;
                    if read_at != occurred_at || updated_at != read_at {
                        return None;
                    }
                    metadata["readAt"] = json!(read_at);
                    metadata["updatedAt"] = json!(updated_at);
                    metadata["revision"] = json!(2);
                }
                _ => return None,
            }
            (ResourceType::Notification, metadata, occurred_at)
        }
        "device.presence.changed" => {
            let transition = CommittedPresenceTransition {
                event_id: row.event_id,
                workspace_id,
                device_id: resource_id,
                transition_id: data["transitionId"].as_str()?.parse().ok()?,
                presence_version: revision?,
                from: serde_json::from_value::<PresenceState>(data["from"].clone()).ok()?,
                to: serde_json::from_value::<PresenceTarget>(data["to"].clone()).ok()?,
                reason: serde_json::from_value::<PresenceReason>(data["reason"].clone()).ok()?,
                occurred_at: timestamp(row.occurred_at.as_deref()?)?,
                last_seen: timestamp(data["lastSeen"].as_str()?)?,
                maintenance_job_id: serde_json::from_value(data["maintenanceJobId"].clone())
                    .ok()?,
            };
            let frame = serde_json::to_value(map_committed_transition(&transition).ok()?).ok()?;
            return Some((
                Resource {
                    resource_type: ResourceType::Device,
                    resource_id,
                },
                frame,
            ));
        }
        _ => return None,
    };
    Some((
        Resource {
            resource_type,
            resource_id,
        },
        json!({
            "eventId": row.event_id, "type": row.event_type, "workspaceId": workspace_id,
            "resourceId": resource_id, "revision": revision, "occurredAt": occurred_at, "data": metadata
        }),
    ))
}
