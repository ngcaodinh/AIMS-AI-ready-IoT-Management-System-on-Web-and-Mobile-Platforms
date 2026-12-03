//! Kiểm tra từ frame WebSocket thật đến quyền, commit outbox và reconnect trên DB sở hữu riêng.

use super::*;
use crate::http::{HttpState, auth_router};
use sha2::{Digest, Sha256};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

const MIGRATION: &str = include_str!("../../../../migrations/platform/0031_realtime_outbox.sql");
const PLATFORM_SCHEMA: &str = include_str!("../../../../migrations/platform/schema.sql");

/** Đối chiếu mapper với fixture presence dùng chung, giữ đúng phiên bản stream và occurrence. */
#[test]
fn realtime_subscription_presence_matches_shared_fixture() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../../contracts/fixtures/messaging/device-presence-changed.v1.json"
    ))
    .unwrap();
    let expected = &fixture["scenarios"][0]["wsFrame"];
    let workspace = expected["workspaceId"].as_str().unwrap().parse().unwrap();
    let observed = expected["occurredAt"].as_str().unwrap();
    let (resource, actual) = event_frame(
        workspace,
        RealtimeOutboxRow {
            event_id: expected["eventId"].as_str().unwrap().parse().unwrap(),
            event_type: "device.presence.changed".into(),
            resource_id: expected["resourceId"].as_str().map(str::to_owned),
            revision: Some(expected["revision"].to_string()),
            created_at: timestamp(observed).unwrap(),
            occurred_at: Some(observed.into()),
            data: expected["data"].to_string(),
        },
    )
    .unwrap();
    assert_eq!(resource.resource_type, ResourceType::Device);
    assert_eq!(&actual, expected);
}

/** Dựng các quan hệ đúng cột của truy vấn dưới fixture trống và nạp hàm consume thật. */
async fn fixture(port: u16) -> (PgPool, PgPool) {
    let options = PgConnectOptions::new()
        .host("127.0.0.1")
        .port(port)
        .username("postgres")
        .database("ws067_fixture");
    let owner = PgPoolOptions::new()
        .connect_with(options.clone())
        .await
        .unwrap();
    sqlx::raw_sql(
        "CREATE TABLE users (user_id uuid PRIMARY KEY, account_status text, must_change_password boolean);
         CREATE TABLE workspaces (workspace_id uuid PRIMARY KEY, status text, authorization_version bigint);
         CREATE TABLE sessions (session_id uuid PRIMARY KEY, user_id uuid, revoked_at timestamptz,
             expires_at timestamptz, limited boolean);
         CREATE TABLE memberships (workspace_id uuid, user_id uuid, status text, role text,
             current_grant_generation bigint, authorization_version bigint);
         CREATE TABLE membership_grants (workspace_id uuid, user_id uuid, grant_generation bigint, revoked_at timestamptz);
         CREATE TABLE devices (workspace_id uuid, device_id uuid, owner_user_id uuid, lifecycle_status text);
         CREATE TABLE dashboards (workspace_id uuid, dashboard_id uuid, owner_user_id uuid, lifecycle_status text);
         CREATE TABLE commands (workspace_id uuid, command_id uuid, device_id uuid);
         CREATE TABLE outbox_events (outbox_event_id uuid PRIMARY KEY, workspace_id uuid, event_type text,
             payload_schema_version int, payload jsonb, created_at timestamptz DEFAULT clock_timestamp());
         CREATE TABLE websocket_tickets (ticket_digest bytea PRIMARY KEY, workspace_id uuid, user_id uuid,
             session_id uuid, grant_generation bigint, workspace_authorization_version bigint,
             membership_authorization_version bigint, consumed_at timestamptz, revoked_at timestamptz,
             expires_at timestamptz);
         GRANT SELECT ON users,workspaces,sessions,memberships,membership_grants,devices,websocket_tickets TO iot_runtime;
         GRANT UPDATE (account_status) ON users TO iot_runtime;
         GRANT UPDATE (authorization_version) ON workspaces TO iot_runtime;
         GRANT UPDATE (revoked_at) ON sessions TO iot_runtime;
         GRANT UPDATE (consumed_at) ON websocket_tickets TO iot_runtime;",
    ).execute(&owner).await.unwrap();
    let consume_prefix = "CREATE FUNCTION public.consume_websocket_ticket(";
    let (_, consume) = PLATFORM_SCHEMA.split_once(consume_prefix).unwrap();
    let (consume, _) = consume.split_once("END $$;").unwrap();
    sqlx::raw_sql(&format!("{consume_prefix}{consume}END $$;"))
        .execute(&owner)
        .await
        .unwrap();
    sqlx::raw_sql(MIGRATION).execute(&owner).await.unwrap();
    let runtime = PgPoolOptions::new()
        .max_connections(6)
        .connect_with(options.username("iot_runtime"))
        .await
        .unwrap();
    (owner, runtime)
}

/** Gửi frame client có mask và hỗ trợ độ dài mở rộng dùng cho batch fixture. */
async fn send(socket: &mut TcpStream, text: &str) {
    let bytes = text.as_bytes();
    let mut frame = vec![0x81];
    if bytes.len() < 126 {
        frame.push(0x80 | u8::try_from(bytes.len()).unwrap());
    } else {
        frame.push(0x80 | 126);
        frame.extend(u16::try_from(bytes.len()).unwrap().to_be_bytes());
    }
    let mask: [u8; 4] = rand::random();
    frame.extend(mask);
    frame.extend(
        bytes
            .iter()
            .enumerate()
            .map(|(index, byte)| byte ^ mask[index % mask.len()]),
    );
    socket.write_all(&frame).await.unwrap();
}

/** Đọc frame hoàn chỉnh; timeout do từng assertion quyết định. */
async fn receive(socket: &mut TcpStream) -> (u8, Vec<u8>) {
    let opcode = socket.read_u8().await.unwrap() & 0x0f;
    let size = socket.read_u8().await.unwrap();
    let size = if size == 126 {
        socket.read_u16().await.unwrap().into()
    } else {
        usize::from(size)
    };
    let mut bytes = vec![0; size];
    socket.read_exact(&mut bytes).await.unwrap();
    (opcode, bytes)
}

/** Nâng cấp loopback bằng ticket fixture dùng một lần; xác nhận ACK auth cũ được giữ. */
async fn connect(address: std::net::SocketAddr, ticket: &str) -> TcpStream {
    let mut socket = TcpStream::connect(address).await.unwrap();
    socket.write_all(b"GET /api/v1/realtime HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost:5173\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").await.unwrap();
    let mut header = Vec::new();
    while !header.ends_with(b"\r\n\r\n") {
        header.push(socket.read_u8().await.unwrap());
    }
    assert!(header.starts_with(b"HTTP/1.1 101"));
    send(&mut socket, ticket).await;
    assert_eq!(receive(&mut socket).await, (1, b"AUTHENTICATED".to_vec()));
    socket
}

/** Ghi ticket fixture dưới UUID binding đã xác thực, chỉ lưu digest như producer. */
async fn issue(owner: &PgPool, ticket: &str, workspace: Uuid, user: Uuid, session: Uuid) {
    sqlx::query("INSERT INTO websocket_tickets VALUES ($1,$2,$3,$4,1,1,1,NULL,NULL,clock_timestamp()+interval '30 seconds')")
        .bind(Sha256::digest(ticket.as_bytes()).as_slice()).bind(workspace).bind(user).bind(session)
        .execute(owner).await.unwrap();
}

/** Trả JSON frame trong ngân sách fixture; payload chưa parse không được in khi lỗi. */
async fn json_frame(socket: &mut TcpStream) -> Value {
    let (opcode, bytes) = time::timeout(Duration::from_secs(3), receive(socket))
        .await
        .unwrap();
    assert_eq!(opcode, 1);
    serde_json::from_slice(&bytes).unwrap()
}

/** Kiểm batch nguyên tử, workspace và owner, delivery sau commit, unsubscribe, reconnect và revoke. */
#[tokio::test]
#[ignore = "requires a fresh owned PostgreSQL container and WS067_FIXTURE_PORT"]
async fn realtime_subscription_socket_round_trip() {
    time::timeout(Duration::from_secs(25), async {
        let port = std::env::var("WS067_FIXTURE_PORT").unwrap().parse().unwrap();
        let (owner, runtime) = fixture(port).await;
        let [user, other, workspace, foreign, session, device, unassigned, foreign_device, dashboard, command] =
            std::array::from_fn(|_| Uuid::new_v4());
        sqlx::query("INSERT INTO users VALUES ($1,'ACTIVE',false), ($2,'ACTIVE',false)")
            .bind(user).bind(other).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO workspaces VALUES ($1,'ACTIVE',1), ($2,'ACTIVE',1)")
            .bind(workspace).bind(foreign).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO sessions VALUES ($1,$2,NULL,clock_timestamp()+interval '1 hour',false)")
            .bind(session).bind(user).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO memberships VALUES ($1,$2,'ACTIVE','USER',1,1),($3,$2,'ACTIVE','ADMIN',1,1)")
            .bind(workspace).bind(user).bind(foreign).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO membership_grants VALUES ($1,$2,1,NULL),($3,$2,1,NULL)")
            .bind(workspace).bind(user).bind(foreign).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO devices VALUES ($1,$2,$3,'ACTIVE'),($1,$4,$5,'ACTIVE'),($6,$7,$3,'ACTIVE')")
            .bind(workspace).bind(device).bind(user).bind(unassigned).bind(other).bind(foreign).bind(foreign_device)
            .execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO dashboards VALUES ($1,$2,$3,'ACTIVE')")
            .bind(workspace).bind(dashboard).bind(user).execute(&owner).await.unwrap();
        sqlx::query("INSERT INTO commands VALUES ($1,$2,$3)")
            .bind(workspace).bind(command).bind(device).execute(&owner).await.unwrap();
        let raw_outbox_allowed: bool = sqlx::query_scalar("SELECT has_column_privilege('public.outbox_events','payload','SELECT')")
            .fetch_one(&runtime).await.unwrap();
        assert!(!raw_outbox_allowed);

        let listener = TcpListener::bind(("127.0.0.1",0)).await.unwrap();
        let address = listener.local_addr().unwrap();
        let state = HttpState::new(runtime, [7;32], "http://localhost:5173").await.unwrap();
        let server = tokio::spawn(async move { axum::serve(listener, auth_router(state)).await.unwrap() });
        let first = format!("{:064x}", Uuid::new_v4().as_u128());
        issue(&owner,&first,workspace,user,session).await;
        let mut socket = connect(address,&first).await;
        let device_resource = json!({"resourceType":"DEVICE","resourceId":device});
        let dashboard_resource = json!({"resourceType":"DASHBOARD","resourceId":dashboard});
        let command_resource = json!({"resourceType":"COMMAND","resourceId":command});

        for denied in [unassigned, foreign_device, Uuid::new_v4()] {
            let request = json!({"type":"subscribe","requestId":"mixed","resources":[device_resource,
                {"resourceType":"DEVICE","resourceId":denied}]});
            send(&mut socket,&request.to_string()).await;
            assert_eq!(json_frame(&mut socket).await,error(Some("mixed"),"RESOURCE_NOT_FOUND"));
        }
        send(&mut socket,&json!({"type":"subscribe","requestId":"duplicate",
            "resources":[device_resource,device_resource]}).to_string()).await;
        assert_eq!(json_frame(&mut socket).await,error(Some("duplicate"),"INVALID_SUBSCRIPTION"));

        let resources = json!([device_resource,dashboard_resource]);
        send(&mut socket,&json!({"type":"subscribe","requestId":"visible-1","resources":resources}).to_string()).await;
        assert_eq!(json_frame(&mut socket).await,json!({"type":"subscribe.ack","requestId":"visible-1","resources":resources}));
        let event = Uuid::new_v4();
        let observed = "2026-11-28T09:00:00Z";
        let payload = json!({"deviceId":device,"receivedAt":observed,"bootId":"fixture","pointIds":[Uuid::new_v4()]});
        let mut transaction = owner.begin().await.unwrap();
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'telemetry.stored',1,$3,clock_timestamp())")
            .bind(event).bind(workspace).bind(&payload).execute(&mut *transaction).await.unwrap();
        assert!(time::timeout(Duration::from_millis(100), receive(&mut socket)).await.is_err());
        transaction.rollback().await.unwrap();
        assert!(time::timeout(Duration::from_millis(100), receive(&mut socket)).await.is_err());
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'telemetry.stored',1,$3,clock_timestamp()),($4,$5,'telemetry.stored',1,$3,clock_timestamp())")
            .bind(event).bind(workspace).bind(&payload).bind(Uuid::new_v4()).bind(foreign)
            .execute(&owner).await.unwrap();
        assert_eq!(json_frame(&mut socket).await,json!({"eventId":event,"type":"telemetry.stored",
            "workspaceId":workspace,"resourceId":device,"revision":null,"occurredAt":observed,"data":{}}));
        assert!(time::timeout(Duration::from_millis(100), receive(&mut socket)).await.is_err());

        let command_event = json!({"resourceId":command,"revision":2,"occurredAt":observed,"data":{"deviceId":device}});
        send(&mut socket,&json!({"type":"subscribe","requestId":"mixed-command",
            "resources":[command_resource,{"resourceType":"DEVICE","resourceId":foreign_device}]}).to_string()).await;
        assert_eq!(json_frame(&mut socket).await,error(Some("mixed-command"),"RESOURCE_NOT_FOUND"));
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'command.updated',1,$3,clock_timestamp())")
            .bind(Uuid::new_v4()).bind(workspace).bind(&command_event).execute(&owner).await.unwrap();
        assert!(time::timeout(Duration::from_millis(100), receive(&mut socket)).await.is_err());
        send(&mut socket,&json!({"type":"subscribe","requestId":"command","resources":[command_resource]}).to_string()).await;
        assert_eq!(json_frame(&mut socket).await["type"],"subscribe.ack");
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'command.updated',1,$3,clock_timestamp())")
            .bind(Uuid::new_v4()).bind(workspace).bind(&command_event).execute(&owner).await.unwrap();
        assert_eq!(json_frame(&mut socket).await["data"],json!({"deviceId":device}));

        let mut transaction = owner.begin().await.unwrap();
        sqlx::query("UPDATE dashboards SET lifecycle_status='ARCHIVED' WHERE dashboard_id=$1")
            .bind(dashboard).execute(&mut *transaction).await.unwrap();
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'config.updated',1,$3,clock_timestamp())")
            .bind(Uuid::new_v4()).bind(workspace).bind(json!({"resourceId":dashboard,"revision":3,
                "occurredAt":observed,"data":{"resourceType":"DASHBOARD","changeKind":"DELETED"}}))
            .execute(&mut *transaction).await.unwrap();
        transaction.commit().await.unwrap();
        let deletion = json_frame(&mut socket).await;
        assert_eq!(deletion["revision"],3);
        assert_eq!(deletion["data"],json!({"resourceType":"DASHBOARD","changeKind":"DELETED"}));

        send(&mut socket,&json!({"type":"unsubscribe","requestId":"hide","resources":[device_resource]}).to_string()).await;
        assert_eq!(json_frame(&mut socket).await,json!({"type":"unsubscribe.ack","requestId":"hide","resources":[device_resource]}));
        let second = format!("{:064x}", Uuid::new_v4().as_u128());
        issue(&owner,&second,workspace,user,session).await;
        let mut reconnect = connect(address,&second).await;
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'telemetry.stored',1,$3,clock_timestamp())")
            .bind(Uuid::new_v4()).bind(workspace).bind(&payload).execute(&owner).await.unwrap();
        assert!(time::timeout(Duration::from_millis(100), receive(&mut socket)).await.is_err());
        assert!(time::timeout(Duration::from_millis(100), receive(&mut reconnect)).await.is_err());
        send(&mut reconnect,&json!({"type":"subscribe","requestId":"resync","resources":[device_resource]}).to_string()).await;
        assert_eq!(json_frame(&mut reconnect).await["type"], "subscribe.ack");
        // Commit đồng thời revoke và outbox để verifier phát hiện frame lọt qua fence.
        let mut transaction = owner.begin().await.unwrap();
        sqlx::query("UPDATE memberships SET authorization_version=2 WHERE workspace_id=$1 AND user_id=$2")
            .bind(workspace).bind(user).execute(&mut *transaction).await.unwrap();
        sqlx::query("INSERT INTO outbox_events VALUES ($1,$2,'telemetry.stored',1,$3,clock_timestamp())")
            .bind(Uuid::new_v4()).bind(workspace).bind(payload).execute(&mut *transaction).await.unwrap();
        transaction.commit().await.unwrap();
        let (opcode, close) = time::timeout(Duration::from_secs(4), receive(&mut reconnect)).await.unwrap();
        assert_eq!(opcode,8);
        assert_eq!(&close[..2], &1008_u16.to_be_bytes());
        server.abort();
    }).await.unwrap();
}
