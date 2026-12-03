//! Kiểm FEAT012–013 trên PostgreSQL dùng một lần với authority tổng hợp ở biên ingress.

#![cfg(feature = "integrated-lab")]

use chrono::{DateTime, SecondsFormat, TimeDelta, Utc};
use iot_platform_backend::{
    application::{
        device_ports::DeviceStore,
        telemetry_ingest::{IngestOutcome, TelemetryIngress},
        template_ports::TemplateDigest,
    },
    device_messages::TelemetryEnvelope,
    postgres::PgIdentityStore,
    telemetry_ingest::{StagedTelemetry, stage_telemetry, store_telemetry},
};
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Fixture {
    database_port: u16,
    database_password: String,
    workspace: Uuid,
    device: Uuid,
    boot: Uuid,
    time: DateTime<Utc>,
    rollback_message: Uuid,
}

#[derive(Clone)]
struct FixtureDigest;

impl TemplateDigest for FixtureDigest {
    /// Dùng hash snapshot thật để kiểm pin thay vì bỏ qua provenance của fixture.
    fn content_digest(&self, content: &[u8]) -> [u8; 32] {
        Sha256::digest(content).into()
    }
}

/// Payload xác định cho pin NUMBER temperature, với observedAt UTC chính xác tới mili giây.
fn packet(
    boot: Uuid,
    id: Uuid,
    time: DateTime<Utc>,
    seq: i64,
    value: serde_json::Value,
) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "bootId":boot, "messageId":id, "seq":seq,
        "observedAt":time.to_rfc3339_opts(SecondsFormat::Millis, true),
        "values":[{"key":"temperature","value":value}]
    }))
    .unwrap()
}

/// Kiểm receipt bền vững, cạnh tranh cùng identity, stale conflict và latest/outbox trong DB thật.
#[tokio::test]
#[ignore = "requires disposable PostgreSQL with a current boot fixture and exact runtime ACL"]
async fn stores_replays_and_projects_under_device_fence() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture = serde_json::from_str(&line).unwrap_or_else(|_| panic!("INGEST_FIXTURE"));
    drop(line);
    let pool = PgPoolOptions::new()
        .max_connections(4)
        .connect_with(
            PgConnectOptions::new_without_pgpass()
                .host("127.0.0.1")
                .port(fixture.database_port)
                .username("iot_runtime")
                .password(&fixture.database_password)
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap_or_else(|_| panic!("INGEST_CONNECT"));
    let direct: bool = sqlx::query_scalar(
        "SELECT current_database()='iot_platform_lab' AND session_user='iot_runtime'
         AND current_user='iot_runtime' AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls)
         AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid)
         FROM pg_roles WHERE rolname=current_user",
    ).fetch_one(&pool).await.unwrap();
    assert!(direct);
    let store = PgIdentityStore::new(pool.clone());
    let mut ingress = TelemetryIngress {
        workspace: fixture.workspace,
        device: fixture.device,
        boot: fixture.boot,
        received_at: fixture.time,
        credential_generation: 1,
        connection_generation: 1,
        clock_synced: true,
    };
    let id = Uuid::new_v4();
    let payload = packet(fixture.boot, id, fixture.time, 1, json!(0));
    let (left, right) = tokio::join!(
        store_telemetry(&store, &FixtureDigest, &ingress, &payload),
        store_telemetry(&store, &FixtureDigest, &ingress, &payload)
    );
    let left = left.expect("INGEST_CONCURRENT_LEFT");
    let right = right.expect("INGEST_CONCURRENT_RIGHT");
    let fresh = IngestOutcome::Stored {
        message_id: id,
        replay: false,
    };
    let replay = IngestOutcome::Stored {
        message_id: id,
        replay: true,
    };
    assert!((left == fresh && right == replay) || (left == replay && right == fresh));
    println!("INGEST_POSITIVE_CONCURRENT_REPLAY");

    ingress.received_at += TimeDelta::minutes(10);
    assert_eq!(
        store_telemetry(&store, &FixtureDigest, &ingress, &payload)
            .await
            .unwrap(),
        replay
    );
    println!("INGEST_POSITIVE_LATE_REPLAY");
    let altered = packet(fixture.boot, id, fixture.time, 1, json!(1));
    assert_eq!(
        store_telemetry(&store, &FixtureDigest, &ingress, &altered)
            .await
            .unwrap(),
        IngestOutcome::Conflict
    );
    let next = packet(
        fixture.boot,
        Uuid::new_v4(),
        ingress.received_at,
        2,
        json!(null),
    );
    ingress.connection_generation = 2;
    assert_eq!(
        store_telemetry(&store, &FixtureDigest, &ingress, &payload)
            .await
            .unwrap(),
        IngestOutcome::Blocked
    );
    ingress.connection_generation = 1;
    let invalid = packet(
        fixture.boot,
        Uuid::new_v4(),
        ingress.received_at,
        2,
        json!(true),
    );
    assert!(
        store_telemetry(&store, &FixtureDigest, &ingress, &invalid)
            .await
            .is_err()
    );
    println!("INGEST_NEGATIVE_CONFLICT_GENERATION_TYPE");
    assert!(matches!(
        store_telemetry(&store, &FixtureDigest, &ingress, &next)
            .await
            .unwrap(),
        IngestOutcome::Stored { replay: false, .. }
    ));
    ingress.received_at += TimeDelta::seconds(1);
    let rollback = packet(
        fixture.boot,
        fixture.rollback_message,
        ingress.received_at,
        3,
        json!(4),
    );
    // Constraint riêng của DB dùng một lần chặn đúng outbox cuối giao dịch.
    assert!(matches!(
        store_telemetry(&store, &FixtureDigest, &ingress, &rollback).await,
        Err(iot_platform_backend::telemetry_ingest::IngestError::Storage(_))
    ));

    let staged_message = Uuid::new_v4();
    let staged = TelemetryEnvelope::parse(&packet(
        fixture.boot,
        staged_message,
        ingress.received_at,
        3,
        json!(4),
    ))
    .unwrap();
    let mut consumer_tx = store.begin_device().await.unwrap();
    assert_eq!(
        stage_telemetry(&mut consumer_tx, &FixtureDigest, &ingress, &staged)
            .await
            .unwrap(),
        StagedTelemetry::Inserted {
            message_id: staged_message
        }
    );
    // Reader thứ hai không thấy receipt trước commit của consumer, kể cả khi stage đã thành công.
    let visible: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT FROM telemetry_receipts
         WHERE workspace_id=$1 AND device_id=$2 AND message_id=$3)",
    )
    .bind(fixture.workspace)
    .bind(fixture.device)
    .bind(staged_message.to_string())
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(!visible, "STAGED_RECEIPT_MUST_WAIT_FOR_CONSUMER_COMMIT");
    drop(consumer_tx);

    // Đọc metadata của rows tổng hợp bằng chính role writer của fixture, không nâng quyền runtime.
    let invariants: bool = sqlx::query_scalar(
        "SELECT
          (SELECT count(*)=2 AND min(ingestion_sequence)=1 AND max(ingestion_sequence)=2
               FROM telemetry_receipts WHERE workspace_id=$1 AND device_id=$2)
          AND (SELECT count(*)=2 FROM telemetry_envelopes WHERE workspace_id=$1 AND device_id=$2)
          AND (SELECT count(*)=2 FROM telemetry_points WHERE workspace_id=$1 AND device_id=$2)
          AND (SELECT ingestion_sequence=2 FROM device_runtime WHERE workspace_id=$1 AND device_id=$2)
          AND (SELECT latest_marker_sequence=2 AND latest_value IS NULL
                   AND rule_value IS NULL AND rule_eligible_marker_sequence IS NULL
               FROM device_latest_values WHERE workspace_id=$1 AND device_id=$2 AND stream_key='temperature')
          AND (SELECT count(*)=2 AND sum(jsonb_array_length(payload->'pointIds'))=2
                   AND sum(jsonb_array_length(payload->'eligiblePointIds'))=1
               FROM outbox_events WHERE workspace_id=$1 AND event_type='telemetry.stored'
                 AND payload->>'deviceId'=$2::uuid::text)",
    ).bind(fixture.workspace).bind(fixture.device).fetch_one(&pool).await.unwrap();
    assert!(invariants, "INGEST_ATOMIC_RECEIPT_LATEST_OUTBOX");
    println!("INGEST_NEGATIVE_CONSUMER_TX_ROLLBACK");
    println!("INGEST_NEGATIVE_OUTBOX_ROLLBACK");
    println!("INGEST_POSITIVE_LATEST_OUTBOX");
    pool.close().await;
}
