//! Kiểm adapter FEAT027 trên outbox và transition cùng tenant trong fixture PostgreSQL sở hữu.
#![cfg(feature = "integrated-lab")]

use std::io::BufRead;

use chrono::TimeDelta;
use iot_domain::{
    rule_condition::Connectivity,
    rule_connectivity::{ConnectivityDecision, ConnectivityFence, Direction, evaluate_transition},
};
use iot_postgres::{ConnectivitySourceReason, PgIdentityStore};
use serde::Deserialize;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use uuid::Uuid;

#[derive(Deserialize)]
struct FixtureInput {
    port: u16,
    password: String,
    source_id: Uuid,
}

/// Dùng cùng mã UUID thập phân với seed PostgreSQL thay vì đoán ID occurrence từ ingress.
fn id(value: u16) -> Uuid {
    Uuid::parse_str(&format!("00000000-0000-0000-0000-{value:012}")).unwrap()
}

/// Xác nhận source thật, replay và guard dùng ID/thời gian gốc; caller không có quyền ghi.
#[tokio::test]
#[ignore = "requires the owned 0034/0035 source fixture"]
async fn reads_committed_connectivity_source() {
    let mut line = String::new();
    std::io::stdin()
        .lock()
        .read_line(&mut line)
        .expect("RULE_CONNECTIVITY_STDIN");
    let input: FixtureInput = serde_json::from_str(&line).expect("RULE_CONNECTIVITY_INPUT");
    let pool = PgPoolOptions::new()
        .max_connections(1)
        .connect_with(
            PgConnectOptions::new()
                .host("127.0.0.1")
                .port(input.port)
                .username("iot_repository_probe")
                .password(&input.password)
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .expect("RULE_CONNECTIVITY_DB");
    let read_only = sqlx::query_scalar::<_, bool>(
        "SELECT NOT has_table_privilege('connectivity_transitions','SELECT')
        AND NOT has_any_column_privilege('connectivity_transitions','INSERT,UPDATE')
        AND NOT has_any_column_privilege('outbox_consumptions','INSERT,UPDATE')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(read_only, "RULE_CONNECTIVITY_READ_ROLE");
    let store = PgIdentityStore::new(pool.clone());
    let ws = id(101);
    let hello = store
        .read_committed_connectivity_source(ws, input.source_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(hello.transition.device_id, id(301));
    assert_eq!(
        (hello.transition.from, hello.transition.to),
        (Connectivity::Unknown, Connectivity::Online)
    );
    assert_eq!(hello.transition.presence_version, 1);
    assert_eq!(hello.reason, ConnectivitySourceReason::Normal);
    assert!(hello.maintenance_job_id.is_none());
    assert_eq!(
        store
            .read_committed_connectivity_source(ws, input.source_id)
            .await
            .unwrap(),
        Some(hello)
    );

    let lost = store
        .read_committed_connectivity_source(ws, id(9312))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(lost.transition_id, id(9302));
    assert_eq!(lost.transition.presence_version, 2);
    let recovered = store
        .read_committed_connectivity_source(ws, id(9313))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(recovered.transition_id, id(9303));
    assert_eq!(recovered.reason, ConnectivitySourceReason::OtaMaintenance);
    assert_eq!(recovered.maintenance_job_id, Some(id(9500)));
    assert_eq!(
        evaluate_transition(
            Direction::OnlineToOffline,
            lost.transition,
            ConnectivityFence {
                workspace_id: ws,
                device_id: id(301),
                current: recovered.transition.to,
                presence_version: recovered.transition.presence_version,
                planned_maintenance: false,
            },
            lost.transition.occurred_at + TimeDelta::seconds(30)
        ),
        ConnectivityDecision::SkippedStateStale
    );
    assert!(
        store
            .read_committed_connectivity_source(id(102), input.source_id)
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        store
            .read_committed_connectivity_source(ws, id(9314))
            .await
            .is_err()
    );
    assert!(
        store
            .read_committed_connectivity_source(ws, id(9315))
            .await
            .unwrap()
            .is_none()
    );
    pool.close().await;
    println!("RULE_CONNECTIVITY_SOURCE_PASS");
}
