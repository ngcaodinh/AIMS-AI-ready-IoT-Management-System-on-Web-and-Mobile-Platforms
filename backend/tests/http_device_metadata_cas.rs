#![cfg(feature = "integrated-lab")]

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode},
};
use chrono::{DateTime, Utc};
use iot_platform_backend::{
    adapters::security::{CryptoService, PasswordService},
    application::identity::IdentityService,
    domain::identity::ClientType,
    http::{HttpState, integrated_lab_router},
    postgres::PgIdentityStore,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{
    ConnectOptions, PgPool, Row,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use std::{io::BufRead, sync::Arc, time::Duration};
use tokio::sync::Barrier;
use tower::ServiceExt;
use uuid::Uuid;

const RUNTIME_ROLE: &str = "iot_device_metadata_runtime";
const OBSERVER_ROLE: &str = "iot_device_metadata_observer";
const MIGRATION_0027_SHA256: &str =
    "c7059e3f849d6ea8b447d1c1198f8918632b8e8675672239332c96236aece711";
const MIGRATION_0028_SHA256: &str =
    "32998bfcb82a126499e51fa3be5663d2b1bb10571ffd1b1d492b6ee268dcdcb4";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TestInput {
    runtime_database_port: u16,
    runtime_database_password: String,
    observer_database_port: u16,
    observer_database_password: String,
    signing_key: [u8; 32],
    run_id: Uuid,
    admin_email: String,
    fixture_password: String,
    workspace_id: Uuid,
    device_id: Uuid,
    archived_device_id: Uuid,
    rollback_device_id: Uuid,
    template_version_id: Uuid,
}

#[derive(Debug, PartialEq, Eq)]
struct DeviceSnapshot {
    name: String,
    room: Option<String>,
    tags: Vec<String>,
    revision: i64,
    updated_at: DateTime<Utc>,
    lifecycle: String,
    presence_state: Option<String>,
    last_seen_at: Option<DateTime<Utc>>,
}

#[derive(Debug, PartialEq)]
struct EventSnapshot {
    event_id: Uuid,
    event_key: String,
    event_type: String,
    schema_version: i32,
    payload: Value,
    created_at: DateTime<Utc>,
}

struct Reply {
    status: StatusCode,
    private_no_store: bool,
    body: Value,
}

/// Connecte au seul principal d'application non-owner, sans statement logging.
async fn runtime_pool(port: u16, password: &str) -> PgPool {
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(port)
        .username(RUNTIME_ROLE)
        .password(password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("device-metadata-cas-runtime-test")
        .disable_statement_logging();
    PgPoolOptions::new()
        .max_connections(8)
        .acquire_timeout(Duration::from_secs(5))
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_RUNTIME_CONNECT"))
}

/// Connecte le principal observer read-only tách khỏi pool gắn với router.
async fn observer_pool(port: u16, password: &str) -> PgPool {
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(port)
        .username(OBSERVER_ROLE)
        .password(password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("device-metadata-cas-observer")
        .disable_statement_logging();
    PgPoolOptions::new()
        .max_connections(2)
        .acquire_timeout(Duration::from_secs(5))
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_OBSERVER_CONNECT"))
}

/// Gửi request qua router tích hợp và trả status, cache policy cùng JSON allowlist.
async fn call(
    router: &Router,
    token: &str,
    workspace_id: Uuid,
    method: &str,
    path: &str,
    if_match: Option<&str>,
    body: Option<String>,
) -> Reply {
    call_with_context(
        router,
        Some(token),
        Some(workspace_id),
        method,
        path,
        if_match,
        body,
    )
    .await
}

/// Tạo request có context tùy chọn để kiểm tra precedence trước khi resolve path/body.
async fn call_with_context(
    router: &Router,
    token: Option<&str>,
    workspace_id: Option<Uuid>,
    method: &str,
    path: &str,
    if_match: Option<&str>,
    body: Option<String>,
) -> Reply {
    let mut request = Request::builder().method(method).uri(path);
    if let Some(token) = token {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    if let Some(workspace_id) = workspace_id {
        request = request.header("x-workspace-id", workspace_id.to_string());
    }
    if let Some(if_match) = if_match {
        request = request.header("if-match", if_match);
    }
    if body.is_some() {
        request = request.header("content-type", "application/json");
    }
    let body = body.map_or_else(Body::empty, Body::from);
    let response = router
        .clone()
        .oneshot(request.body(body).unwrap())
        .await
        .unwrap();
    let private_no_store = response
        .headers()
        .get("cache-control")
        .is_some_and(|value| value == "private, no-store");
    let status = response.status();
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    let body = serde_json::from_slice(&bytes).expect("JSON API envelope");
    Reply {
        status,
        private_no_store,
        body,
    }
}

/// Đọc metadata, pin và runtime trong một observer statement ở READ COMMITTED.
async fn device_snapshot(observer: &PgPool, workspace_id: Uuid, device_id: Uuid) -> DeviceSnapshot {
    let row = sqlx::query(
        "SELECT d.name,d.room,d.tags,d.revision,d.updated_at,d.lifecycle_status,
                r.presence_state,r.last_seen_at
         FROM devices d LEFT JOIN device_runtime r USING(workspace_id,device_id)
         WHERE d.workspace_id=$1 AND d.device_id=$2",
    )
    .bind(workspace_id)
    .bind(device_id)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_DEVICE_OBSERVER"));
    DeviceSnapshot {
        name: row.try_get("name").unwrap(),
        room: row.try_get("room").unwrap(),
        tags: row.try_get("tags").unwrap(),
        revision: row.try_get("revision").unwrap(),
        updated_at: row.try_get("updated_at").unwrap(),
        lifecycle: row.try_get("lifecycle_status").unwrap(),
        presence_state: row.try_get("presence_state").unwrap(),
        last_seen_at: row.try_get("last_seen_at").unwrap(),
    }
}

/// Lấy đúng redacted device audit rows, sắp xếp theo immutable event UUID.
async fn audit_rows(observer: &PgPool, workspace_id: Uuid, device_id: Uuid) -> Vec<(Uuid, Value)> {
    let rows = sqlx::query(
        "SELECT audit_event_id,redacted_diff FROM audit_events
         WHERE workspace_id=$1 AND resource_type='DEVICE' AND resource_id=$2
           AND event_type='DEVICE_METADATA_PATCHED'
         ORDER BY audit_event_id",
    )
    .bind(workspace_id)
    .bind(device_id.to_string())
    .fetch_all(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_AUDIT_OBSERVER"));
    rows.into_iter()
        .map(|row| {
            (
                row.try_get("audit_event_id").unwrap(),
                row.try_get("redacted_diff").unwrap(),
            )
        })
        .collect()
}

/// Lấy intent rows của device bằng projection đỏ nhạy cảm và thứ tự ổn định.
async fn event_rows(observer: &PgPool, workspace_id: Uuid, device_id: Uuid) -> Vec<EventSnapshot> {
    let rows = sqlx::query(
        "SELECT outbox_event_id,event_key,event_type,payload_schema_version,payload,created_at
         FROM outbox_events WHERE workspace_id=$1 AND payload->>'deviceId'=$2
         ORDER BY event_key,outbox_event_id",
    )
    .bind(workspace_id)
    .bind(device_id.to_string())
    .fetch_all(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_OUTBOX_OBSERVER"));
    rows.into_iter()
        .map(|row| EventSnapshot {
            event_id: row.try_get("outbox_event_id").unwrap(),
            event_key: row.try_get("event_key").unwrap(),
            event_type: row.try_get("event_type").unwrap(),
            schema_version: row.try_get("payload_schema_version").unwrap(),
            payload: row.try_get("payload").unwrap(),
            created_at: row.try_get("created_at").unwrap(),
        })
        .collect()
}

/// Đọc exact audit diff của revision vừa được commit.
async fn audit_revision(
    observer: &PgPool,
    workspace_id: Uuid,
    device_id: Uuid,
    revision: i64,
) -> Value {
    sqlx::query_scalar(
        "SELECT redacted_diff FROM audit_events
         WHERE workspace_id=$1 AND resource_type='DEVICE' AND resource_id=$2
           AND event_type='DEVICE_METADATA_PATCHED' AND redacted_diff->>'revision_after'=$3
         ORDER BY audit_event_id DESC LIMIT 1",
    )
    .bind(workspace_id)
    .bind(device_id.to_string())
    .bind(revision.to_string())
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_AUDIT_REVISION"))
}

/// Đọc exact event key; None chứng minh một rejection không tạo intent mới.
async fn event_key(observer: &PgPool, workspace_id: Uuid, key: &str) -> Option<EventSnapshot> {
    sqlx::query(
        "SELECT outbox_event_id,event_key,event_type,payload_schema_version,payload,created_at
         FROM outbox_events WHERE workspace_id=$1 AND event_key=$2",
    )
    .bind(workspace_id)
    .bind(key)
    .fetch_optional(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_EVENT_KEY_OBSERVER"))
    .map(|row| EventSnapshot {
        event_id: row.try_get("outbox_event_id").unwrap(),
        event_key: row.try_get("event_key").unwrap(),
        event_type: row.try_get("event_type").unwrap(),
        schema_version: row.try_get("payload_schema_version").unwrap(),
        payload: row.try_get("payload").unwrap(),
        created_at: row.try_get("created_at").unwrap(),
    })
}

/// Xác nhận intent chưa sinh trạng thái consumer do delivery thuộc gate 067 riêng.
async fn consumer_count(observer: &PgPool, event_id: Uuid) -> i64 {
    sqlx::query_scalar("SELECT count(*) FROM outbox_consumptions WHERE outbox_event_id=$1")
        .bind(event_id)
        .fetch_one(observer)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_CONSUMER_OBSERVER"))
}

/// Đọc cùng lúc metadata, runtime, audit, outbox và consumer để so sánh rollback độc lập.
async fn atomic_snapshot(observer: &PgPool, workspace_id: Uuid, device_id: Uuid) -> Value {
    sqlx::query_scalar(
        "SELECT jsonb_build_object(
           'device',(SELECT jsonb_build_object('name',d.name,'room',d.room,'tags',d.tags,
             'revision',d.revision,'updatedAt',d.updated_at,'lifecycle',d.lifecycle_status,
             'ownerId',d.owner_user_id,'templateVersionId',d.template_version_id,
             'presenceState',r.presence_state,'lastSeenAt',r.last_seen_at)
             FROM devices d LEFT JOIN device_runtime r USING(workspace_id,device_id)
             WHERE d.workspace_id=$1 AND d.device_id=$2),
           'audit',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.audit_event_id,
             'eventType',a.event_type,'resourceType',a.resource_type,'resourceId',a.resource_id,
             'reasonCode',a.reason_code,'redactedDiff',a.redacted_diff)
             ORDER BY a.audit_event_id),'[]'::jsonb) FROM audit_events a
             WHERE a.workspace_id=$1 AND a.resource_type='DEVICE' AND a.resource_id=$2::text
               AND a.event_type='DEVICE_METADATA_PATCHED'),
           'outbox',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.outbox_event_id,
             'eventKey',e.event_key,'eventType',e.event_type,'schemaVersion',e.payload_schema_version,
             'payload',e.payload,'createdAt',e.created_at)
             ORDER BY e.event_key,e.outbox_event_id),'[]'::jsonb) FROM outbox_events e
             WHERE e.workspace_id=$1 AND e.payload->>'deviceId'=$2::text),
           'consumers',(SELECT coalesce(jsonb_agg(jsonb_build_object('eventId',c.outbox_event_id,
             'consumerCode',c.consumer_code,'state',c.state,'attemptCount',c.attempt_count)
             ORDER BY c.outbox_event_id,c.consumer_code),'[]'::jsonb)
             FROM outbox_consumptions c JOIN outbox_events e USING(outbox_event_id)
             WHERE e.workspace_id=$1 AND e.payload->>'deviceId'=$2::text))",
    )
    .bind(workspace_id)
    .bind(device_id)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_ATOMIC_OBSERVER"))
}

/// Xác nhận runtime không phải owner, quyền ghi chỉ theo cột và observer không thể ghi.
async fn assert_scoped_acl(observer: &PgPool) {
    let runtime_safe: bool = sqlx::query_scalar(
        "SELECT NOT role.rolsuper AND NOT role.rolcreatedb AND NOT role.rolcreaterole
           AND NOT role.rolreplication AND NOT role.rolbypassrls
           AND device.relowner<>role.oid
           AND NOT pg_has_role(role.oid,device.relowner,'MEMBER')
         FROM pg_roles role CROSS JOIN pg_class device
         WHERE role.rolname=$1 AND device.oid='public.devices'::regclass",
    )
    .bind(RUNTIME_ROLE)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_RUNTIME_ROLE"));
    assert!(
        runtime_safe,
        "metadata runtime must be non-owner and non-superuser"
    );

    let device_columns: bool = sqlx::query_scalar(
        "SELECT has_column_privilege($1,'public.devices','name','SELECT')
           AND has_column_privilege($1,'public.devices','room','SELECT')
           AND has_column_privilege($1,'public.devices','tags','SELECT')
           AND has_column_privilege($1,'public.devices','revision','SELECT')
           AND has_column_privilege($1,'public.devices','device_id','SELECT')
           AND has_column_privilege($1,'public.devices','serial_number','SELECT')
           AND has_column_privilege($1,'public.devices','owner_user_id','SELECT')
           AND has_column_privilege($1,'public.devices','template_version_id','SELECT')
           AND has_column_privilege($1,'public.devices','model','SELECT')
           AND has_column_privilege($1,'public.devices','hardware_revision','SELECT')
           AND has_column_privilege($1,'public.devices','firmware_version','SELECT')
           AND has_column_privilege($1,'public.devices','firmware_digest','SELECT')
           AND has_column_privilege($1,'public.devices','lifecycle_status','SELECT')
           AND has_column_privilege($1,'public.devices','created_at','SELECT')
           AND has_column_privilege($1,'public.devices','updated_at','SELECT')
           AND has_column_privilege($1,'public.devices','name','UPDATE')
           AND has_column_privilege($1,'public.devices','room','UPDATE')
           AND has_column_privilege($1,'public.devices','tags','UPDATE')
           AND has_column_privilege($1,'public.devices','revision','UPDATE')
           AND has_column_privilege($1,'public.devices','updated_at','UPDATE')
           AND NOT has_column_privilege($1,'public.devices','serial_number','UPDATE')
           AND NOT has_column_privilege($1,'public.devices','workspace_id','UPDATE')
           AND NOT has_column_privilege($1,'public.devices','owner_user_id','UPDATE')
           AND NOT has_column_privilege($1,'public.devices','template_version_id','UPDATE')
           AND NOT has_column_privilege($1,'public.devices','lifecycle_status','UPDATE')
           AND NOT has_table_privilege($1,'public.devices','DELETE')
           AND NOT has_table_privilege($1,'public.devices','TRUNCATE')",
    )
    .bind(RUNTIME_ROLE)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_DEVICE_ACL"));
    assert!(
        device_columns,
        "metadata writer device ACL is not least-privileged"
    );

    let no_table_writer_grant: bool = sqlx::query_scalar(
        "SELECT NOT EXISTS(
           SELECT FROM pg_class relation
           CROSS JOIN LATERAL aclexplode(coalesce(relation.relacl,acldefault('r',relation.relowner))) acl
           WHERE relation.oid IN ('public.devices'::regclass,'public.audit_events'::regclass,
                                  'public.outbox_events'::regclass)
             AND acl.grantee IN ($1::regrole, 'iot_runtime'::regrole)
             AND acl.privilege_type IN ('SELECT','UPDATE','INSERT','DELETE','TRUNCATE'))",
    )
    .bind(RUNTIME_ROLE)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_TABLE_ACL"));
    assert!(
        no_table_writer_grant,
        "device/outbox writer has a broad table grant"
    );

    let intent_columns: bool = sqlx::query_scalar(
        "SELECT has_column_privilege($1,'public.outbox_events','outbox_event_id','INSERT')
           AND has_column_privilege($1,'public.outbox_events','workspace_id','INSERT')
           AND has_column_privilege($1,'public.outbox_events','event_key','INSERT')
           AND has_column_privilege($1,'public.outbox_events','event_type','INSERT')
           AND has_column_privilege($1,'public.outbox_events','payload_schema_version','INSERT')
           AND has_column_privilege($1,'public.outbox_events','payload','INSERT')
           AND has_column_privilege($1,'public.outbox_events','created_at','INSERT')
           AND NOT has_column_privilege($1,'public.outbox_events','payload','UPDATE')",
    )
    .bind(RUNTIME_ROLE)
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_OUTBOX_ACL"));
    assert!(
        intent_columns,
        "metadata writer intent ACL is not column-scoped"
    );

    let observer_read_only: bool = sqlx::query_scalar(
        "SELECT NOT has_table_privilege(current_user,'public.devices','INSERT')
           AND NOT has_table_privilege(current_user,'public.devices','UPDATE')
           AND NOT has_table_privilege(current_user,'public.devices','DELETE')
           AND NOT has_table_privilege(current_user,'public.devices','TRUNCATE')
           AND NOT has_table_privilege(current_user,'public.audit_events','INSERT')
           AND NOT has_table_privilege(current_user,'public.audit_events','UPDATE')
           AND NOT has_table_privilege(current_user,'public.audit_events','DELETE')
           AND NOT has_table_privilege(current_user,'public.audit_events','TRUNCATE')
           AND NOT has_table_privilege(current_user,'public.outbox_events','INSERT')
           AND NOT has_table_privilege(current_user,'public.outbox_events','UPDATE')
           AND NOT has_table_privilege(current_user,'public.outbox_events','DELETE')
           AND NOT has_table_privilege(current_user,'public.outbox_events','TRUNCATE')
           AND NOT has_table_privilege(current_user,'public.outbox_consumptions','INSERT')
           AND NOT has_table_privilege(current_user,'public.outbox_consumptions','UPDATE')
           AND NOT has_table_privilege(current_user,'public.outbox_consumptions','DELETE')
           AND NOT has_table_privilege(current_user,'public.outbox_consumptions','TRUNCATE')",
    )
    .fetch_one(observer)
    .await
    .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_OBSERVER_ROLE"));
    assert!(
        observer_read_only,
        "observer principal must remain read-only"
    );
}

/// Tính SHA-256 đúng bytes nguồn migration để đối chiếu pin ledger.
fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Đọc checksum migration đã pin qua observer chỉ đọc.
async fn ledger_checksum(observer: &PgPool, version: &str) -> String {
    sqlx::query_scalar("SELECT checksum FROM migration_control.applied_migrations WHERE version=$1")
        .bind(version)
        .fetch_one(observer)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_LEDGER_PIN"))
}

/// Chỉ xác minh checksum ledger của migration 0027 đã duyệt và 0028 đang chuẩn bị.
async fn assert_ledger(observer: &PgPool) {
    assert_eq!(
        sha256(include_bytes!(
            "../migrations/platform/0027_workspace_ota_quota.sql"
        )),
        MIGRATION_0027_SHA256,
    );
    assert_eq!(
        sha256(include_bytes!(
            "../migrations/platform/0028_device_metadata.sql"
        )),
        MIGRATION_0028_SHA256,
    );
    assert_eq!(
        ledger_checksum(observer, "platform-0027-workspace-ota-quota").await,
        MIGRATION_0027_SHA256,
    );
    assert_eq!(
        ledger_checksum(observer, "platform-0028-device-metadata").await,
        MIGRATION_0028_SHA256,
    );
}

/// Chạy CAS metadata qua router tích hợp và hồi quy GET PR27 trên database disposable đã chuẩn bị.
#[tokio::test]
#[ignore = "Requires custodian-seeded disposable PostgreSQL, exact-scope runtime/observer roles and stdin fixture. Invoke: cargo test --manifest-path backend/Cargo.toml --locked --offline -j 1 -p iot-platform-backend --features integrated-lab --test http_device_metadata_cas -- --ignored --exact device_metadata_cas_http_transaction_contract --test-threads=1 --nocapture"]
async fn device_metadata_cas_http_transaction_contract() {
    println!("DEVICE_METADATA_CAS_STAGE_TEST_STARTED");
    let mut input_line = String::new();
    std::io::stdin().read_line(&mut input_line).unwrap();
    let mut input: TestInput =
        serde_json::from_str(&input_line).expect("metadata test stdin fixture");
    println!("DEVICE_METADATA_CAS_STAGE_INPUT_READY");

    let runtime_password = std::mem::take(&mut input.runtime_database_password);
    let runtime = runtime_pool(input.runtime_database_port, &runtime_password).await;
    drop(runtime_password);
    println!("DEVICE_METADATA_CAS_STAGE_RUNTIME_CONNECTED");
    let observer_password = std::mem::take(&mut input.observer_database_password);
    let observer = observer_pool(input.observer_database_port, &observer_password).await;
    drop(observer_password);
    println!("DEVICE_METADATA_CAS_STAGE_OBSERVER_CONNECTED");
    assert_ledger(&observer).await;
    assert_scoped_acl(&observer).await;
    println!("DEVICE_METADATA_CAS_STAGE_SOURCE_LEDGER_ACL_PINNED");

    let actual_database: String = sqlx::query_scalar("SELECT current_database()")
        .fetch_one(&runtime)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_DATABASE_IDENTITY"));
    assert_eq!(actual_database, "iot_platform_lab");
    let store = PgIdentityStore::new(runtime.clone());
    let crypto = CryptoService::new(PasswordService::default(), input.signing_key)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_AUTH_INIT"));
    let identity = IdentityService::new(store, crypto);
    let fixture_password = std::mem::take(&mut input.fixture_password);
    let second_fixture_password = fixture_password.clone();
    let session = identity
        .login(
            &input.admin_email,
            fixture_password,
            ClientType::Android,
            input.run_id,
        )
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_ADMIN_SESSION"));
    let second_session = identity
        .login(
            &input.admin_email,
            second_fixture_password,
            ClientType::Android,
            Uuid::new_v4(),
        )
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_SECOND_ADMIN_SESSION"));
    let state = HttpState::new(runtime.clone(), input.signing_key, "http://localhost:5173")
        .await
        .unwrap_or_else(|_| panic!("DEVICE_METADATA_CAS_HTTP_STATE"));
    let router = integrated_lab_router(state);
    let token = session.token;
    let second_token = second_session.token;
    println!("DEVICE_METADATA_CAS_STAGE_ROUTER_READY");

    let initial = device_snapshot(&observer, input.workspace_id, input.device_id).await;
    assert_ne!(initial.lifecycle, "ARCHIVED");
    assert!(initial.presence_state.is_some() && initial.last_seen_at.is_some());
    let initial_audit_count = audit_rows(&observer, input.workspace_id, input.device_id)
        .await
        .len();
    let initial_event_count = event_rows(&observer, input.workspace_id, input.device_id)
        .await
        .len();
    let path = format!("/api/v1/devices/{}", input.device_id);
    let expected = format!("\"{}\"", initial.revision);
    let initial_atomic = atomic_snapshot(&observer, input.workspace_id, input.device_id).await;
    let anonymous_malformed_path = call_with_context(
        &router,
        None,
        None,
        "PATCH",
        "/api/v1/devices/%FF",
        None,
        Some("{".to_owned()),
    )
    .await;
    assert_eq!(anonymous_malformed_path.status, StatusCode::UNAUTHORIZED);
    assert!(anonymous_malformed_path.private_no_store);
    assert_eq!(
        anonymous_malformed_path.body["error"]["code"],
        "SESSION_EXPIRED"
    );
    let missing_workspace = call_with_context(
        &router,
        Some(token.expose()),
        None,
        "PATCH",
        "/api/v1/devices/%FF",
        None,
        Some("{".to_owned()),
    )
    .await;
    assert_eq!(missing_workspace.status, StatusCode::BAD_REQUEST);
    assert!(missing_workspace.private_no_store);
    assert_eq!(
        missing_workspace.body["error"]["code"],
        "WORKSPACE_REQUIRED"
    );
    let malformed_path = call_with_context(
        &router,
        Some(token.expose()),
        Some(input.workspace_id),
        "PATCH",
        "/api/v1/devices/%FF",
        None,
        Some("{".to_owned()),
    )
    .await;
    assert_eq!(malformed_path.status, StatusCode::BAD_REQUEST);
    assert!(malformed_path.private_no_store);
    assert_eq!(malformed_path.body["error"]["code"], "VALIDATION_ERROR");
    assert_eq!(
        malformed_path.body["error"]["details"]["fieldErrors"],
        json!([{"path":"/id","code":"FORMAT"}]),
    );
    let missing_if_match = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        None,
        Some("{".to_owned()),
    )
    .await;
    assert_eq!(missing_if_match.status, StatusCode::PRECONDITION_REQUIRED);
    assert!(missing_if_match.private_no_store);
    assert_eq!(
        missing_if_match.body["error"]["code"],
        "PRECONDITION_REQUIRED"
    );
    let malformed_if_match = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some("W/\"1\""),
        Some("{".to_owned()),
    )
    .await;
    assert_eq!(malformed_if_match.status, StatusCode::BAD_REQUEST);
    assert!(malformed_if_match.private_no_store);
    assert_eq!(malformed_if_match.body["error"]["code"], "INVALID_IF_MATCH");
    assert_eq!(
        atomic_snapshot(&observer, input.workspace_id, input.device_id).await,
        initial_atomic,
    );
    println!("DEVICE_METADATA_CAS_STAGE_AUTH_SCOPE_PRECONDITION_PRECEDENCE");
    let left_body = json!({"name":format!("CAS left {}", input.run_id)}).to_string();
    let right_body = json!({"name":format!("CAS right {}", input.run_id)}).to_string();
    let barrier = Arc::new(Barrier::new(2));
    let left_barrier = barrier.clone();
    let right_barrier = barrier.clone();
    let left = async {
        left_barrier.wait().await;
        call(
            &router,
            token.expose(),
            input.workspace_id,
            "PATCH",
            &path,
            Some(&expected),
            Some(left_body),
        )
        .await
    };
    let right = async {
        right_barrier.wait().await;
        call(
            &router,
            second_token.expose(),
            input.workspace_id,
            "PATCH",
            &path,
            Some(&expected),
            Some(right_body),
        )
        .await
    };
    let (left, right) = tokio::join!(left, right);
    assert!(left.private_no_store && right.private_no_store);
    let (winner, loser) = match (left.status, right.status) {
        (StatusCode::OK, StatusCode::PRECONDITION_FAILED) => (&left, &right),
        (StatusCode::PRECONDITION_FAILED, StatusCode::OK) => (&right, &left),
        _ => panic!("DEVICE_METADATA_CAS_RACE_VERDICT"),
    };
    assert_eq!(loser.body["error"]["code"], "VERSION_CONFLICT");
    assert!(winner.body.get("templateSnapshot").is_none());
    let after_race = device_snapshot(&observer, input.workspace_id, input.device_id).await;
    assert_eq!(after_race.revision, initial.revision + 1);
    assert_eq!(after_race.name, winner.body["name"].as_str().unwrap());
    assert_eq!(after_race.presence_state, initial.presence_state);
    assert_eq!(after_race.last_seen_at, initial.last_seen_at);
    let race_audit = audit_revision(
        &observer,
        input.workspace_id,
        input.device_id,
        after_race.revision,
    )
    .await;
    assert_eq!(race_audit["noOp"], false);
    assert_eq!(race_audit["diff"], json!(["name"]));
    assert!(race_audit.get("name").is_none());
    let race_event_key = format!("device.updated:{}:{}", input.device_id, after_race.revision);
    let race_event = event_key(&observer, input.workspace_id, &race_event_key)
        .await
        .expect("one committed metadata intent");
    assert_eq!(race_event.event_type, "device.updated");
    assert_eq!(race_event.schema_version, 1);
    assert_eq!(race_event.payload["deviceId"], input.device_id.to_string());
    assert_eq!(race_event.payload["revision"], after_race.revision);
    assert_eq!(race_event.payload["data"]["changedFields"], json!(["name"]));
    assert!(race_event.payload.get("name").is_none());
    assert_eq!(consumer_count(&observer, race_event.event_id).await, 0);
    assert_eq!(
        audit_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        initial_audit_count + 1,
    );
    assert_eq!(
        event_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        initial_event_count + 1,
    );
    println!("DEVICE_METADATA_CAS_STAGE_CONCURRENT_CAS_AUDIT_INTENT");

    let get = call(
        &router,
        token.expose(),
        input.workspace_id,
        "GET",
        &path,
        None,
        None,
    )
    .await;
    assert_eq!(get.status, StatusCode::OK);
    assert!(get.private_no_store);
    assert_eq!(get.body["name"], after_race.name);
    assert_eq!(get.body["room"], json!(after_race.room));
    assert_eq!(get.body["tags"], json!(after_race.tags));
    assert_eq!(
        get.body["templateVersionId"],
        input.template_version_id.to_string()
    );
    assert_eq!(
        get.body["templateSnapshot"]["id"],
        input.template_version_id.to_string()
    );
    assert!(get.body.get("presenceVersion").is_none());
    assert!(get.body.get("clockStatus").is_none());
    println!("DEVICE_METADATA_CAS_STAGE_GET_PINNED_REGRESSION");

    let suffix = input.run_id.simple().to_string()[..8].to_owned();
    let normalized_name = format!("Café {suffix}");
    let normalized_room = format!("Lab {suffix}");
    let normalized_tags = vec![
        format!("west-{suffix}"),
        format!("north-{suffix}"),
        format!("east-{suffix}"),
    ];
    let before_normalization =
        device_snapshot(&observer, input.workspace_id, input.device_id).await;
    let audit_count_before_normalization =
        audit_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len();
    let event_count_before_normalization =
        event_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len();
    let normalized_if_match = format!("\"{}\"", before_normalization.revision);
    let normalized = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some(&normalized_if_match),
        Some(
            json!({
                "name":format!(" Cafe\u{301} {suffix} "),
                "room":format!(" {normalized_room} "),
                "tags":[
                    format!(" {} ", normalized_tags[0]),
                    format!(" {} ", normalized_tags[1]),
                    format!(" {} ", normalized_tags[2]),
                ],
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(normalized.status, StatusCode::OK);
    assert!(normalized.private_no_store);
    assert_eq!(normalized.body["name"], normalized_name);
    assert_eq!(normalized.body["room"], normalized_room);
    assert_eq!(normalized.body["tags"], json!(normalized_tags));
    assert_eq!(
        normalized.body["revision"],
        before_normalization.revision + 1
    );
    let normalized_audit = audit_revision(
        &observer,
        input.workspace_id,
        input.device_id,
        before_normalization.revision + 1,
    )
    .await;
    assert_eq!(normalized_audit["noOp"], false);
    assert_eq!(normalized_audit["diff"], json!(["name", "room", "tags"]));
    let normalized_event_key = format!(
        "device.updated:{}:{}",
        input.device_id,
        before_normalization.revision + 1
    );
    let normalized_event = event_key(&observer, input.workspace_id, &normalized_event_key)
        .await
        .expect("normalized metadata must create intent");
    assert_eq!(
        normalized_event.payload["data"]["changedFields"],
        json!(["name", "room", "tags"]),
    );
    assert_eq!(
        consumer_count(&observer, normalized_event.event_id).await,
        0
    );
    assert_eq!(
        audit_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        audit_count_before_normalization + 1,
    );
    assert_eq!(
        event_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        event_count_before_normalization + 1,
    );
    let after_normalization = device_snapshot(&observer, input.workspace_id, input.device_id).await;
    assert_eq!(after_normalization.name, normalized_name);
    assert_eq!(
        after_normalization.room.as_deref(),
        Some(normalized_room.as_str())
    );
    assert_eq!(after_normalization.tags, normalized_tags);
    assert_eq!(
        after_normalization.presence_state,
        before_normalization.presence_state
    );
    assert_eq!(
        after_normalization.last_seen_at,
        before_normalization.last_seen_at
    );
    println!("DEVICE_METADATA_CAS_STAGE_NORMALIZE_AND_ORDERED_TAGS");

    let clear_if_match = format!("\"{}\"", after_normalization.revision);
    let cleared = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some(&clear_if_match),
        Some(json!({"room":null,"tags":[]}).to_string()),
    )
    .await;
    assert_eq!(cleared.status, StatusCode::OK);
    assert!(cleared.private_no_store);
    assert_eq!(cleared.body["room"], Value::Null);
    assert_eq!(cleared.body["tags"], json!([]));
    assert_eq!(cleared.body["revision"], after_normalization.revision + 1);
    let cleared_audit = audit_revision(
        &observer,
        input.workspace_id,
        input.device_id,
        after_normalization.revision + 1,
    )
    .await;
    assert_eq!(cleared_audit["diff"], json!(["room", "tags"]));
    let cleared_event_key = format!(
        "device.updated:{}:{}",
        input.device_id,
        after_normalization.revision + 1
    );
    let cleared_event = event_key(&observer, input.workspace_id, &cleared_event_key)
        .await
        .expect("explicit clear must create intent");
    assert_eq!(
        cleared_event.payload["data"]["changedFields"],
        json!(["room", "tags"]),
    );
    assert_eq!(consumer_count(&observer, cleared_event.event_id).await, 0);
    let clear_get = call(
        &router,
        token.expose(),
        input.workspace_id,
        "GET",
        &path,
        None,
        None,
    )
    .await;
    assert_eq!(clear_get.status, StatusCode::OK);
    assert!(clear_get.private_no_store);
    assert_eq!(clear_get.body["name"], normalized_name);
    assert_eq!(clear_get.body["room"], Value::Null);
    assert_eq!(clear_get.body["tags"], json!([]));
    println!("DEVICE_METADATA_CAS_STAGE_ROOM_TAG_CLEAR_GET_READBACK");

    let no_op_before = device_snapshot(&observer, input.workspace_id, input.device_id).await;
    let audit_count_before_no_op = audit_rows(&observer, input.workspace_id, input.device_id)
        .await
        .len();
    let event_count_before_no_op = event_rows(&observer, input.workspace_id, input.device_id)
        .await
        .len();
    let no_op_body = json!({
        "name":no_op_before.name,
        "room":null,
        "tags":[],
    })
    .to_string();
    let no_op_if_match = format!("\"{}\"", no_op_before.revision);
    let no_op = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some(&no_op_if_match),
        Some(no_op_body),
    )
    .await;
    assert_eq!(no_op.status, StatusCode::OK);
    assert!(no_op.private_no_store);
    assert_eq!(no_op.body["revision"], no_op_before.revision + 1);
    assert_ne!(
        no_op.body["updatedAt"],
        no_op_before.updated_at.to_rfc3339()
    );
    let no_op_audit = audit_revision(
        &observer,
        input.workspace_id,
        input.device_id,
        no_op_before.revision + 1,
    )
    .await;
    assert_eq!(no_op_audit["noOp"], true);
    assert_eq!(no_op_audit["diff"], json!([]));
    let no_op_event_key = format!(
        "device.updated:{}:{}",
        input.device_id,
        no_op_before.revision + 1
    );
    let no_op_event = event_key(&observer, input.workspace_id, &no_op_event_key)
        .await
        .expect("normalized no-op still writes durable intent");
    assert_eq!(no_op_event.event_type, "device.updated");
    assert_eq!(no_op_event.payload["data"]["changedFields"], json!([]));
    assert_eq!(consumer_count(&observer, no_op_event.event_id).await, 0);
    assert_eq!(
        audit_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        audit_count_before_no_op + 1,
    );
    assert_eq!(
        event_rows(&observer, input.workspace_id, input.device_id)
            .await
            .len(),
        event_count_before_no_op + 1,
    );
    let after_no_op = device_snapshot(&observer, input.workspace_id, input.device_id).await;
    assert_eq!(after_no_op.revision, no_op_before.revision + 1);
    assert_ne!(after_no_op.updated_at, no_op_before.updated_at);
    assert_eq!(after_no_op.presence_state, no_op_before.presence_state);
    assert_eq!(after_no_op.last_seen_at, no_op_before.last_seen_at);
    println!("DEVICE_METADATA_CAS_STAGE_NOOP_AND_PRESENCE_PRESERVED");

    let before_rejection = atomic_snapshot(&observer, input.workspace_id, input.device_id).await;
    let duplicate_tags = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some(&format!("\"{}\"", after_no_op.revision)),
        Some(json!({"tags":["fan"," fan "]}).to_string()),
    )
    .await;
    assert_eq!(duplicate_tags.status, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(duplicate_tags.private_no_store);
    assert_eq!(
        duplicate_tags.body["error"]["details"]["fieldErrors"],
        json!([{"path":"/tags/1","code":"DUPLICATE"}]),
    );
    assert_eq!(
        atomic_snapshot(&observer, input.workspace_id, input.device_id).await,
        before_rejection,
    );

    let stale = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &path,
        Some(&expected),
        Some(json!({"name":"stale"}).to_string()),
    )
    .await;
    assert_eq!(stale.status, StatusCode::PRECONDITION_FAILED);
    assert!(stale.private_no_store);
    assert_eq!(stale.body["error"]["code"], "VERSION_CONFLICT");
    assert_eq!(
        atomic_snapshot(&observer, input.workspace_id, input.device_id).await,
        before_rejection,
    );
    println!("DEVICE_METADATA_CAS_STAGE_STALE_AND_422_ZERO_DELTA");

    let archived = device_snapshot(&observer, input.workspace_id, input.archived_device_id).await;
    assert_eq!(archived.lifecycle, "ARCHIVED");
    assert!(
        archived.revision > 1,
        "archived fixture must support a stale positive revision"
    );
    let archived_path = format!("/api/v1/devices/{}", input.archived_device_id);
    let archived_stale = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &archived_path,
        Some("\"1\""),
        Some(json!({"name":"archived stale"}).to_string()),
    )
    .await;
    assert_eq!(archived_stale.status, StatusCode::PRECONDITION_FAILED);
    assert!(archived_stale.private_no_store);
    assert_eq!(archived_stale.body["error"]["code"], "VERSION_CONFLICT");
    let archived_current = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &archived_path,
        Some(&format!("\"{}\"", archived.revision)),
        Some(json!({"name":"archived current"}).to_string()),
    )
    .await;
    assert_eq!(archived_current.status, StatusCode::CONFLICT);
    assert!(archived_current.private_no_store);
    assert_eq!(
        archived_current.body["error"]["code"],
        "DEVICE_STATE_CONFLICT"
    );
    println!("DEVICE_METADATA_CAS_STAGE_ARCHIVE_PRECEDENCE");

    let rollback_before =
        atomic_snapshot(&observer, input.workspace_id, input.rollback_device_id).await;
    let rollback_state =
        device_snapshot(&observer, input.workspace_id, input.rollback_device_id).await;
    let rollback_key = format!(
        "device.updated:{}:{}",
        input.rollback_device_id,
        rollback_state.revision + 1
    );
    let collision = event_key(&observer, input.workspace_id, &rollback_key)
        .await
        .expect("custodian must commit the unique outbox-key collision before the test");
    assert_eq!(collision.event_type, "device.updated");
    assert_eq!(
        collision.payload["deviceId"],
        input.rollback_device_id.to_string()
    );
    let rollback_path = format!("/api/v1/devices/{}", input.rollback_device_id);
    let failed = call(
        &router,
        token.expose(),
        input.workspace_id,
        "PATCH",
        &rollback_path,
        Some(&format!("\"{}\"", rollback_state.revision)),
        Some(json!({"name":"must roll back"}).to_string()),
    )
    .await;
    assert_eq!(failed.status, StatusCode::SERVICE_UNAVAILABLE);
    assert!(failed.private_no_store);
    assert_eq!(failed.body["error"]["code"], "SERVICE_UNAVAILABLE");
    assert_eq!(
        atomic_snapshot(&observer, input.workspace_id, input.rollback_device_id).await,
        rollback_before,
    );
    let rollback_get = call(
        &router,
        token.expose(),
        input.workspace_id,
        "GET",
        &rollback_path,
        None,
        None,
    )
    .await;
    assert_eq!(rollback_get.status, StatusCode::OK);
    assert!(rollback_get.private_no_store);
    assert_eq!(rollback_get.body["name"], rollback_state.name);
    assert_eq!(rollback_get.body["revision"], rollback_state.revision);
    println!("DEVICE_METADATA_CAS_STAGE_OUTBOX_COLLISION_ROLLBACK_ZERO_DELTA");

    // Dùng revision hiện hành để lỗi text/giới hạn phải thắng CAS và không được ghi xuống DB.
    let current = format!("\"{}\"", after_no_op.revision);
    for (body, error_path, code) in [
        (json!({"name": "a\0b"}), "/name", "FORMAT"),
        (json!({"room": "a\0b"}), "/room", "FORMAT"),
        (json!({"tags": ["valid", "a\0b"]}), "/tags/1", "FORMAT"),
        (
            json!({"tags": (0..11).map(|index| format!("tag-{index}")).collect::<Vec<_>>() }),
            "/tags",
            "MAX_ITEMS",
        ),
    ] {
        let rejected = call(
            &router,
            token.expose(),
            input.workspace_id,
            "PATCH",
            &path,
            Some(&current),
            Some(body.to_string()),
        )
        .await;
        assert_eq!(
            rejected.status,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{error_path}"
        );
        assert!(rejected.private_no_store);
        assert_eq!(rejected.body["error"]["code"], "VALIDATION_ERROR");
        assert_eq!(
            rejected.body["error"]["details"]["fieldErrors"],
            json!([{"path": error_path, "code": code}]),
        );
        assert_eq!(
            atomic_snapshot(&observer, input.workspace_id, input.device_id).await,
            before_rejection,
        );
    }
    println!("DEVICE_METADATA_CAS_STAGE_NUL_AND_MAX_ITEMS_ZERO_DELTA");
    for (body, status, error, field_path, field_code) in [
        (
            json!({"revision": after_no_op.revision}).to_string(),
            StatusCode::UNPROCESSABLE_ENTITY,
            "FIELD_IMMUTABLE",
            "/revision",
            "FIELD_IMMUTABLE",
        ),
        (
            json!({"firmwareVersion": null}).to_string(),
            StatusCode::UNPROCESSABLE_ENTITY,
            "FIELD_IMMUTABLE",
            "/firmwareVersion",
            "FIELD_IMMUTABLE",
        ),
        (
            r#"{"name":"First","name":"Second"}"#.to_owned(),
            StatusCode::BAD_REQUEST,
            "VALIDATION_ERROR",
            "/name",
            "DUPLICATE_FIELD",
        ),
        (
            r#"{"room":null,"room":"Room"}"#.to_owned(),
            StatusCode::BAD_REQUEST,
            "VALIDATION_ERROR",
            "/room",
            "DUPLICATE_FIELD",
        ),
        (
            r#"{"tags":[],"tags":["tag"]}"#.to_owned(),
            StatusCode::BAD_REQUEST,
            "VALIDATION_ERROR",
            "/tags",
            "DUPLICATE_FIELD",
        ),
    ] {
        let rejected = call(
            &router,
            token.expose(),
            input.workspace_id,
            "PATCH",
            &path,
            Some(&current),
            Some(body),
        )
        .await;
        assert_eq!(rejected.status, status, "{field_path}");
        assert!(rejected.private_no_store);
        assert_eq!(rejected.body["error"]["code"], error);
        assert_eq!(
            rejected.body["error"]["details"]["fieldErrors"],
            json!([{"path": field_path, "code": field_code}]),
        );
        assert_eq!(
            atomic_snapshot(&observer, input.workspace_id, input.device_id).await,
            before_rejection,
        );
    }
    println!("DEVICE_METADATA_CAS_STAGE_IMMUTABLE_AND_DUPLICATE_FIELDS_ZERO_DELTA");
    println!("DEVICE_METADATA_CAS_STAGE_COMPLETE");
}
