//! Kiểm FEAT012–013 trên PostgreSQL dùng một lần với authority tổng hợp ở biên ingress.

#![cfg(feature = "integrated-lab")]

use std::num::NonZeroUsize;

use chrono::{DateTime, SecondsFormat, TimeDelta, Utc};
use iot_platform_backend::{
    adapters::ingress_record::{IngressRecord, IngressTopic},
    application::{
        device_ports::{DeviceStore, DeviceTransaction},
        telemetry_ingest::{IngestOutcome, TelemetryIngress},
        template_ports::TemplateDigest,
    },
    device_messages::TelemetryEnvelope,
    domain::{
        rule_condition::{NumericOperator, ValuePredicate},
        rule_threshold::{
            HoldReset, SampleReading, ThresholdDecision, ThresholdPhase, ThresholdPolicy,
            ThresholdState,
        },
        template_value::DecimalLiteral,
    },
    postgres::{IngressDecision, JournalSlot, PgIdentityStore},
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

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct JournalFixture {
    database_port: u16,
    consumer_password: String,
    incarnation: Uuid,
    boot: Uuid,
    message: Uuid,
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

/// Exercise normal ingest commit, scope and sidecar replay under the disposable role.
#[tokio::test]
#[ignore = "requires owned 025 provenance overlay"]
async fn threshold_provenance_keeps_original_marker_disposition() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture = serde_json::from_str(&line).unwrap();
    let pool = PgPoolOptions::new()
        .max_connections(2)
        .connect_with(
            PgConnectOptions::new_without_pgpass()
                .host("127.0.0.1")
                .port(fixture.database_port)
                .username("iot_repository_probe")
                .password(&fixture.database_password)
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap();
    let base = PgIdentityStore::new(pool.clone());
    let writer = base.clone().with_threshold_point_provenance();
    let place = |n| fixture.time + TimeDelta::seconds(n);
    let mut ingress = TelemetryIngress {
        workspace: fixture.workspace,
        device: fixture.device,
        boot: fixture.boot,
        received_at: fixture.time,
        credential_generation: 1,
        connection_generation: 1,
        clock_synced: true,
    };
    let mut events = Vec::new();
    for (seq, observed, received, value) in [
        (1, 0, 0, json!(30)),
        (2, 2, 2, json!(null)),
        (3, 1, 3, json!(null)),
        (4, 4, 4, json!(33)),
        (5, 5, 5, json!(34)),
    ] {
        let message = Uuid::new_v4();
        ingress.received_at = place(received);
        let payload = packet(fixture.boot, message, place(observed), seq, value);
        let store = if seq == 5 { &base } else { &writer };
        assert_eq!(
            store_telemetry(store, &FixtureDigest, &ingress, &payload)
                .await
                .unwrap(),
            IngestOutcome::Stored {
                message_id: message,
                replay: false
            }
        );
        assert_eq!(
            store_telemetry(&writer, &FixtureDigest, &ingress, &payload)
                .await
                .unwrap(),
            IngestOutcome::Stored {
                message_id: message,
                replay: true
            }
        );
        let event: Uuid = sqlx::query_scalar(
            "SELECT outbox_event_id FROM outbox_events WHERE workspace_id=$1 AND event_type='telemetry.stored'
             AND payload->>'messageId'=$2"
        ).bind(fixture.workspace).bind(message.to_string()).fetch_one(&pool).await.unwrap();
        events.push(event);
    }
    let classifications = [
        ("ELIGIBLE", 0),
        ("UNUSABLE_MARKER", 2),
        ("HISTORY_ONLY", 3),
        ("ELIGIBLE", 4),
    ];
    let policy = ThresholdPolicy {
        trigger: ValuePredicate::Number(NumericOperator::Gt, DecimalLiteral::new("28").unwrap()),
        clear: ValuePredicate::Number(NumericOperator::Lte, DecimalLiteral::new("28").unwrap()),
        hold_seconds: 20,
        cooldown_seconds: 60,
    };
    let mut hold = ThresholdState {
        phase: ThresholdPhase::Armed,
        last_seen_sample: None,
        cooldown_until: None,
    };
    for (event, (expected, received)) in events.iter().zip(classifications) {
        let sample = writer
            .read_committed_threshold_sample(
                fixture.workspace,
                *event,
                fixture.device,
                "temperature",
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(sample.order.received_at, place(received));
        match (expected, &sample.reading) {
            ("ELIGIBLE", SampleReading::Eligible { .. })
            | ("UNUSABLE_MARKER", SampleReading::UnusableMarker)
            | ("HISTORY_ONLY", SampleReading::HistoryOnly) => (),
            _ => panic!("original 025 classification was lost"),
        }
        match received {
            0 => {
                let (next, decision) = hold.consume(&policy, &sample, place(5)).unwrap();
                assert_eq!(decision, ThresholdDecision::HoldStarted);
                hold = next;
            }
            2 => {
                let (next, decision) = hold.consume(&policy, &sample, place(5)).unwrap();
                assert_eq!(decision, ThresholdDecision::HoldReset(HoldReset::Invalid));
                assert_eq!(next.phase, ThresholdPhase::Armed);
            }
            3 => assert_eq!(
                hold.consume(&policy, &sample, place(5)).unwrap(),
                (hold, ThresholdDecision::Ineligible)
            ),
            _ => (),
        }
    }
    assert!(
        writer
            .read_committed_threshold_sample(
                fixture.workspace,
                events[4],
                fixture.device,
                "temperature"
            )
            .await
            .is_err()
    );
    assert!(
        writer
            .read_committed_threshold_sample(Uuid::nil(), events[0], fixture.device, "temperature")
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        writer
            .read_committed_threshold_sample(
                fixture.workspace,
                events[0],
                Uuid::nil(),
                "temperature"
            )
            .await
            .unwrap()
            .is_none()
    );
    ingress.received_at = place(6);
    let rejected = packet(
        fixture.boot,
        fixture.rollback_message,
        place(6),
        6,
        json!(35),
    );
    assert!(
        store_telemetry(&writer, &FixtureDigest, &ingress, &rejected)
            .await
            .is_err()
    );
    let unchanged: bool = sqlx::query_scalar(
        "SELECT (SELECT count(*)=5 FROM telemetry_receipts)
          AND (SELECT count(*)=5 FROM telemetry_envelopes)
          AND (SELECT count(*)=5 FROM telemetry_points)
          AND (SELECT count(*)=4 FROM rule_threshold_point_provenance)
          AND (SELECT count(*)=5 FROM outbox_events WHERE event_type='telemetry.stored')
          AND (SELECT latest_marker_sequence=5 FROM device_latest_values)
          AND NOT has_column_privilege(current_user,'rule_threshold_point_provenance','classification','UPDATE')",
    ).fetch_one(&pool).await.unwrap();
    assert!(unchanged);
    pool.close().await;
    println!("PASS:025_committed_marker_provenance_replay_and_rollback");
}

/// Kiểm đúng consumer role và commit chung record, receipt, outbox và cursor.
#[tokio::test]
#[ignore = "requires disposable PostgreSQL with the scoped ingress consumer role"]
async fn journal_and_telemetry_share_commit() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: JournalFixture =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("JOURNAL_INGEST_FIXTURE"));
    drop(line);
    let pool = PgPoolOptions::new()
        .max_connections(3)
        .connect_with(
            PgConnectOptions::new_without_pgpass()
                .host("127.0.0.1")
                .port(fixture.database_port)
                .username("iot_ingress_consumer_fixture")
                .password(&fixture.consumer_password)
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap_or_else(|_| panic!("JOURNAL_INGEST_CONNECT"));
    let scoped: bool = sqlx::query_scalar(
        "SELECT session_user='iot_ingress_consumer_fixture'
         AND NOT has_table_privilege(session_user,'public.ingress_journal','SELECT,INSERT,UPDATE')
         AND NOT has_column_privilege(session_user,'public.outbox_events','payload','SELECT')
         AND NOT has_function_privilege(session_user,'public.append_ingress_v1(text,bigint,uuid,bytea)','EXECUTE')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(scoped);
    let store = PgIdentityStore::new(pool.clone());
    let slot = JournalSlot {
        name: "fixture-slot",
        term: 1,
        incarnation: fixture.incarnation,
    };
    for should_commit in [false, true] {
        let mut tx = store.begin_device().await.unwrap();
        let head = tx.lock_next_ingress(&slot).await.unwrap().unwrap();
        assert!(head.eligible);
        let record =
            IngressRecord::decode(head.record.as_bytes(), NonZeroUsize::new(4096).unwrap())
                .unwrap();
        assert!(record.topic == IngressTopic::Telemetry);
        assert_eq!(record.key.sequence.get(), 1);
        let envelope = TelemetryEnvelope::parse(&record.payload).unwrap();
        // Fixture injects the trusted current boot, DB session generation and clock fact.
        let ingress = TelemetryIngress {
            workspace: record.binding.workspace_id,
            device: record.binding.device_id,
            credential_generation: record.binding.credential_generation.get(),
            connection_generation: 1,
            boot: fixture.boot,
            clock_synced: true,
            received_at: record.received_at,
        };
        assert_eq!(
            stage_telemetry(&mut tx, &FixtureDigest, &ingress, &envelope)
                .await
                .unwrap(),
            StagedTelemetry::Inserted {
                message_id: fixture.message
            }
        );
        let ack = tx
            .stage_ingress_decision(&slot, 1, IngressDecision::Applied)
            .await
            .unwrap();
        let ack: serde_json::Value = serde_json::from_str(&ack).unwrap();
        assert_eq!(ack["cursor"], "1");
        assert_eq!(ack["reason"], "APPLIED");
        let persisted: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM telemetry_receipts WHERE message_id=$1)",
        )
        .bind(fixture.message.to_string())
        .fetch_one(&pool)
        .await
        .unwrap();
        assert!(!persisted);
        if should_commit {
            tx.commit_device().await.unwrap();
        } else {
            drop(tx);
        }
    }
    let mut tx = store.begin_device().await.unwrap();
    assert!(tx.lock_next_ingress(&slot).await.unwrap().is_none());
    let replay = tx
        .stage_ingress_decision(&slot, 1, IngressDecision::Applied)
        .await
        .unwrap();
    let replay: serde_json::Value = serde_json::from_str(&replay).unwrap();
    assert_eq!(replay["cursor"], "1");
    tx.commit_device().await.unwrap();
    let receipts: i64 =
        sqlx::query_scalar("SELECT count(*) FROM telemetry_receipts WHERE message_id=$1")
            .bind(fixture.message.to_string())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(receipts, 1);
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
