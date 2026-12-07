//! Round trip WebSocket qua listener loopback của fixture FEAT023/067.

use super::{FixtureInput, call, id, stage};
use axum::http::{Method, StatusCode};
use iot_platform_backend::http::{HttpState, integrated_lab_router};
use iot_platform_backend::{
    adapters::rule_version_digest::rule_version_digest, application::rule_draft::RuleDraftService,
    domain::identity::SessionProof, postgres::PgIdentityStore,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use std::{io::BufRead, net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use uuid::Uuid;

/// Gửi text frame client có mask theo RFC WebSocket, hữu hạn trong fixture.
async fn send(socket: &mut TcpStream, text: &str) {
    let bytes = text.as_bytes();
    let len = u16::try_from(bytes.len()).unwrap();
    let mut frame = vec![0x81];
    if len < 126 {
        frame.push(0x80 | len as u8);
    } else {
        frame.push(0x80 | 126);
        frame.extend(len.to_be_bytes());
    }
    let mask = [1, 2, 3, 4];
    frame.extend(mask);
    frame.extend(
        bytes
            .iter()
            .enumerate()
            .map(|(index, byte)| byte ^ mask[index % 4]),
    );
    socket.write_all(&frame).await.unwrap();
}

/// Lấy frame server dưới deadline và cận kích thước trước cấp phát.
async fn receive(socket: &mut TcpStream) -> (u8, Vec<u8>) {
    timeout(Duration::from_secs(5), async {
        let opcode = socket.read_u8().await.unwrap() & 0xf;
        let size = socket.read_u8().await.unwrap();
        let size = match size {
            126 => socket.read_u16().await.unwrap(),
            127 => panic!("RULE_WS_FIXTURE_FRAME_LIMIT"),
            n => u16::from(n),
        };
        let mut bytes = vec![0; usize::from(size)];
        socket.read_exact(&mut bytes).await.unwrap();
        (opcode, bytes)
    })
    .await
    .unwrap()
}

/// Dùng ticket thật từ normal route và consume qua first frame, không ghi secret ra log.
pub(super) async fn socket(
    router: &axum::Router,
    address: SocketAddr,
    token: &str,
    workspace: u16,
) -> TcpStream {
    let (status, _, ticket) = call(
        router,
        token,
        workspace,
        "/api/v1/realtime/tickets",
        Method::POST,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let mut stream = TcpStream::connect(address).await.unwrap();
    stream.write_all(b"GET /api/v1/realtime HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost:5173\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").await.unwrap();
    timeout(Duration::from_secs(5), async {
        let mut response = Vec::new();
        while !response.ends_with(b"\r\n\r\n") {
            assert!(response.len() < 4096);
            response.push(stream.read_u8().await.unwrap());
        }
        assert!(response.starts_with(b"HTTP/1.1 101"));
    })
    .await
    .unwrap();
    send(&mut stream, ticket["ticket"].as_str().unwrap()).await;
    assert_eq!(receive(&mut stream).await, (1, b"AUTHENTICATED".to_vec()));
    stream
}

/// Kiểm ACK/lỗi JSON từ normal socket, không in toàn frame nếu opcode sai.
pub(super) async fn response(stream: &mut TcpStream) -> Value {
    let (opcode, bytes) = receive(stream).await;
    assert_eq!(opcode, 1);
    serde_json::from_slice(&bytes).unwrap()
}

/// Gửi batch resource nguyên tử và giữ requestId cố định để kiểm mã lỗi.
pub(super) async fn subscribe(stream: &mut TcpStream, resources: Value) -> Value {
    send(
        stream,
        &json!({"type":"subscribe","requestId":"fixture","resources":resources}).to_string(),
    )
    .await;
    response(stream).await
}

/// Kiểm không có frame chờ, peek không tiêu mất byte nếu bị timeout.
async fn quiet(stream: &TcpStream) {
    assert!(
        timeout(Duration::from_millis(150), stream.peek(&mut [0; 1]))
            .await
            .is_err()
    );
}

/// Dựng một router loopback của test, trả handle để owner dừng sau assertions.
pub(super) async fn serve(router: &axum::Router) -> (SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let router = router.clone();
    (
        address,
        tokio::spawn(async move {
            axum::serve(listener, router).await.unwrap();
        }),
    )
}

/// Dùng writer HTTP thật, projection SQL hẹp, ticket thật và ingest notification cùng DB.
pub(super) async fn round_trip(fixture: &FixtureInput, pool: &PgPool, input: &mut impl BufRead) {
    let origin = "http://localhost:5173";
    let legacy = integrated_lab_router(
        HttpState::new(pool.clone(), [31; 32], origin)
            .await
            .unwrap(),
    );
    let state = HttpState::new(pool.clone(), [31; 32], origin)
        .await
        .unwrap();
    let enabled = integrated_lab_router(if fixture.publication_socket {
        state.with_rule_publication_projection().await.unwrap()
    } else {
        state.with_rule_realtime_projection().await.unwrap()
    });
    let (legacy_addr, legacy_task) = serve(&legacy).await;
    let (addr, task) = serve(&enabled).await;
    let rid = id(701);
    let rule = json!({"resourceType":"RULE","resourceId":rid});
    let dashboard = json!({"resourceType":"DASHBOARD","resourceId":rid});
    let wrong = json!({"resourceType":"RULE","resourceId":id(799)});
    let mut old = socket(&legacy, legacy_addr, &fixture.owner, 101).await;
    assert_eq!(
        subscribe(&mut old, json!([rule])).await["code"],
        "INVALID_SUBSCRIPTION"
    );
    let mut owner = socket(&enabled, addr, &fixture.owner, 101).await;
    let mut admin = socket(&enabled, addr, &fixture.admin, 101).await;
    let mut foreign = socket(&enabled, addr, &fixture.foreign, 102).await;
    for stream in [&mut admin, &mut foreign] {
        assert_eq!(
            subscribe(stream, json!([rule])).await,
            json!({"type":"error","requestId":"fixture","code":"RESOURCE_NOT_FOUND"})
        );
    }
    assert_eq!(
        subscribe(&mut owner, json!([rule, wrong])).await["code"],
        "RESOURCE_NOT_FOUND"
    );
    let mut dashboard_only = socket(&enabled, addr, &fixture.owner, 101).await;
    assert_eq!(
        subscribe(&mut dashboard_only, json!([dashboard])).await["type"],
        "subscribe.ack"
    );
    let path = format!("/api/v1/rules/{rid}/draft");
    let patch = Some(json!({"name":"Fixture RULE WS"}));
    let (status, _, _) = call(
        &enabled,
        &fixture.owner,
        101,
        &path,
        Method::PATCH,
        patch.clone(),
        Some("\"9\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    quiet(&owner).await;
    quiet(&dashboard_only).await;
    assert_eq!(
        subscribe(&mut owner, json!([rule])).await["type"],
        "subscribe.ack"
    );
    let (status, _, saved) = call(
        &enabled,
        &fixture.owner,
        101,
        &path,
        Method::PATCH,
        patch,
        Some("\"10\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let frame = response(&mut owner).await;
    assert_eq!(frame.as_object().unwrap().len(), 7);
    assert!(
        frame["eventId"]
            .as_str()
            .unwrap()
            .parse::<uuid::Uuid>()
            .is_ok()
    );
    assert_eq!(frame["type"], "config.updated");
    assert_eq!(frame["workspaceId"], id(101));
    assert_eq!(frame["resourceId"], rid);
    assert_eq!(frame["revision"], saved["revision"]);
    assert!(frame["occurredAt"].as_str().unwrap().ends_with('Z'));
    assert_eq!(
        frame["data"],
        json!({"resourceType":"RULE","changeKind":"UPDATED"})
    );
    quiet(&dashboard_only).await;
    stage(input, "RULE_WS_BAD_OCCURRENCE");
    assert_eq!(
        response(&mut dashboard_only).await["data"],
        json!({"resourceType":"DASHBOARD","changeKind":"UPDATED"})
    );
    quiet(&owner).await;
    if fixture.publication_socket {
        let legacy_rule = integrated_lab_router(
            HttpState::new(pool.clone(), [31; 32], origin)
                .await
                .unwrap()
                .with_rule_realtime_projection()
                .await
                .unwrap(),
        );
        let (old_addr, old_task) = serve(&legacy_rule).await;
        let mut v1 = socket(&legacy_rule, old_addr, &fixture.owner, 101).await;
        assert_eq!(
            subscribe(&mut v1, json!([rule])).await["type"],
            "subscribe.ack"
        );
        let proof = SessionProof {
            token_digest: Sha256::digest(&fixture.owner).into(),
            expected_context: None,
        };
        let service = RuleDraftService::new(PgIdentityStore::new(pool.clone()));
        let saved = service
            .publish_inactive(
                &proof,
                id(101).parse().unwrap(),
                rid.parse().unwrap(),
                Uuid::new_v4(),
                || Ok::<_, iot_platform_backend::application::rule_draft::RuleWriteError>(11),
                rule_version_digest,
            )
            .await
            .unwrap();
        let frame = response(&mut owner).await;
        assert_eq!(frame.as_object().unwrap().len(), 7);
        assert_eq!(frame["resourceId"], rid);
        assert_eq!(frame["workspaceId"], id(101));
        assert_eq!(frame["revision"], saved.revision);
        assert_eq!(
            frame["data"],
            json!({"resourceType":"RULE","changeKind":"UPDATED"})
        );
        quiet(&v1).await;
        quiet(&dashboard_only).await;
        quiet(&admin).await;
        quiet(&foreign).await;
        old_task.abort();
        let _ = old_task.await;
    }
    stage(input, "RULE_WS_REVOKE_OWNER");
    let (opcode, close) = receive(&mut owner).await;
    assert_eq!(opcode, 8);
    assert_eq!(&close[..2], &1008_u16.to_be_bytes());
    task.abort();
    legacy_task.abort();
    let _ = task.await;
    let _ = legacy_task.await;
}
