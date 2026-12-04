//! Consumer 012/013 trên PostgreSQL fixture có OPEN và HELLO đã kiểm.

#![cfg(feature = "integrated-lab")]

use std::num::NonZeroUsize;

use iot_platform_backend::{
    application::template_ports::TemplateDigest,
    postgres::{JournalSlot, PgIdentityStore},
    telemetry_ingest::{JournalProgress, StagedTelemetry, consume_journal_head},
};
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Fixture {
    database_port: u16,
    consumer_password: String,
    incarnation: Uuid,
    message: Uuid,
    invalid_message: Uuid,
    workspace: Uuid,
    device: Uuid,
    credential: Uuid,
    connection: Uuid,
    boot: Uuid,
    resumed: bool,
    #[serde(default)]
    replacement: bool,
    wire_tls: Option<WireTls>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireTls {
    ca: String,
    certificate: String,
    key: String,
}

#[derive(Clone)]
struct FixtureDigest;
impl TemplateDigest for FixtureDigest {
    /// Param: content — bytes template canonical, giữ kiểm digest không bypass.
    fn content_digest(&self, content: &[u8]) -> [u8; 32] {
        Sha256::digest(content).into()
    }
}

/// Param: receipt, fixture, sequence — đối chiếu lineage đã commit trước khi publisher kiểm lại.
fn assert_receipt_lineage(
    receipt: &iot_platform_backend::telemetry_ingest::ScopedTelemetryReceipt,
    fixture: &Fixture,
    sequence: i64,
) {
    assert_eq!(receipt.journal_key.broker_slot, "fixture-slot");
    assert_eq!(receipt.journal_key.term.get(), 1);
    assert_eq!(receipt.journal_key.incarnation, fixture.incarnation);
    assert_eq!(receipt.journal_key.sequence.get(), sequence);
    assert_eq!(receipt.binding.workspace_id, fixture.workspace);
    assert_eq!(receipt.binding.device_id, fixture.device);
    assert_eq!(receipt.binding.credential_id, fixture.credential);
    assert_eq!(receipt.binding.credential_generation.get(), 1);
    assert_eq!(receipt.binding.connection_id, fixture.connection);
    assert_eq!(receipt.boot, fixture.boot);
}

/// Đọc head từ journal thật: commit đúng một telemetry, duplicate không thêm và fence stale không ghi.
#[tokio::test]
#[ignore = "requires owned PostgreSQL journal and consumer credentials on stdin"]
async fn resolves_ready_generation_and_settles_telemetry() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("JOURNAL_READY_FIXTURE"));
    drop(line);
    let options = PgConnectOptions::new_without_pgpass()
        .port(fixture.database_port)
        .username("iot_ingress_consumer_fixture")
        .database("iot_platform_lab");
    let options = match &fixture.wire_tls {
        Some(tls) => options
            .host("localhost")
            .ssl_mode(PgSslMode::VerifyFull)
            .ssl_root_cert(&tls.ca)
            .ssl_client_cert(&tls.certificate)
            .ssl_client_key(&tls.key),
        None => options
            .host("127.0.0.1")
            .password(&fixture.consumer_password)
            .ssl_mode(PgSslMode::Disable),
    };
    let pool = PgPoolOptions::new()
        .max_connections(3)
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("JOURNAL_READY_CONNECT"));
    let restricted:bool=sqlx::query_scalar("SELECT NOT has_column_privilege(session_user,'public.ingress_device_authority','binding','SELECT')
        AND NOT has_column_privilege(session_user,'public.ingress_journal','record','SELECT')
        AND NOT has_column_privilege(session_user,'public.outbox_events','payload','SELECT')")
        .fetch_one(&pool).await.unwrap();
    assert!(restricted);
    let store = PgIdentityStore::new(pool);
    let slot = JournalSlot {
        name: "fixture-slot",
        term: 1,
        incarnation: fixture.incarnation,
    };
    let budget = NonZeroUsize::new(4096).unwrap();
    if fixture.wire_tls.is_some() {
        for _ in 0..4 {
            match consume_journal_head(&store, &FixtureDigest, &slot, budget)
                .await
                .unwrap()
            {
                JournalProgress::LifecycleCommitted { .. }
                | JournalProgress::PresenceCommitted { .. } => {}
                JournalProgress::TelemetryCommitted {
                    result,
                    receipt: Some(receipt),
                    ..
                } => {
                    assert_eq!(
                        result,
                        if fixture.replacement {
                            StagedTelemetry::Replayed {
                                message_id: fixture.message,
                            }
                        } else {
                            StagedTelemetry::Inserted {
                                message_id: fixture.message,
                            }
                        }
                    );
                    assert_receipt_lineage(
                        &receipt,
                        &fixture,
                        if fixture.replacement { 7 } else { 3 },
                    );
                    println!(
                        "FIXTURE_LINEAGE {} {} {} {} {}",
                        receipt.journal_key.sequence,
                        receipt.binding.connection_id,
                        receipt.binding.credential_id,
                        receipt.boot,
                        fixture.message
                    );
                    return;
                }
                _ => panic!("EXPECTED_LIVE_STORED_RECEIPT"),
            }
        }
        panic!("FIXTURE_PREFIX_WITHOUT_TELEMETRY");
    }
    if fixture.replacement {
        assert!(matches!(
            consume_journal_head(&store, &FixtureDigest, &slot, budget)
                .await
                .unwrap(),
            JournalProgress::LifecycleCommitted { .. }
        ));
        assert!(matches!(
            consume_journal_head(&store, &FixtureDigest, &slot, budget)
                .await
                .unwrap(),
            JournalProgress::PresenceCommitted { .. }
        ));
        let JournalProgress::TelemetryCommitted {
            result: StagedTelemetry::Replayed { message_id },
            receipt: Some(receipt),
            ..
        } = consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap()
        else {
            panic!("EXPECTED_REPLACEMENT_REPLAY");
        };
        assert_eq!(fixture.message, message_id);
        assert_receipt_lineage(&receipt, &fixture, 12);
        return;
    }
    if fixture.resumed {
        let JournalProgress::TelemetryCommitted {
            ack,
            result: StagedTelemetry::Blocked,
            receipt: None,
        } = consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap()
        else {
            panic!("EXPECTED_STALE_ACK");
        };
        let receipt: Value = serde_json::from_str(&ack).unwrap();
        assert_eq!(receipt["reason"], "STALE_AUTHORITY");
        assert_eq!(receipt["cursor"], "8");
        let JournalProgress::LifecycleCommitted { ack } =
            consume_journal_head(&store, &FixtureDigest, &slot, budget)
                .await
                .unwrap()
        else {
            panic!("EXPECTED_CLOSE_ACK");
        };
        let receipt: Value = serde_json::from_str(&ack).unwrap();
        assert_eq!(receipt["reason"], "ACCEPTED_LIFECYCLE");
        assert_eq!(receipt["cursor"], "9");
        assert!(matches!(
            consume_journal_head(&store, &FixtureDigest, &slot, budget)
                .await
                .unwrap(),
            JournalProgress::Empty
        ));
        return;
    }
    let JournalProgress::LifecycleCommitted { ack } =
        consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap()
    else {
        panic!("EXPECTED_OPEN_ACK");
    };
    let receipt: Value = serde_json::from_str(&ack).unwrap();
    assert_eq!(receipt["reason"], "ACCEPTED_LIFECYCLE");
    assert_eq!(receipt["cursor"], "1");
    let JournalProgress::PresenceCommitted { ack } =
        consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap()
    else {
        panic!("EXPECTED_HELLO_ACK");
    };
    let receipt: Value = serde_json::from_str(&ack).unwrap();
    assert_eq!(receipt["reason"], "APPLIED");
    assert_eq!(receipt["cursor"], "2");
    for (sequence, expected) in [(3, "APPLIED"), (4, "DUPLICATE"), (5, "INVALID_PAYLOAD")] {
        let JournalProgress::TelemetryCommitted {
            ack,
            result,
            receipt,
        } = consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap()
        else {
            panic!("EXPECTED_COMMITTED_TELEMETRY");
        };
        let decision: Value = serde_json::from_str(&ack).unwrap();
        assert_eq!(decision["cursor"], sequence.to_string());
        assert_eq!(decision["reason"], expected);
        let receipt = receipt.expect("committed authorized telemetry receipt");
        assert_receipt_lineage(&receipt, &fixture, sequence);
        let payload = serde_json::to_value(receipt.payload).unwrap();
        match (expected, result) {
            ("APPLIED", StagedTelemetry::Inserted { message_id })
            | ("DUPLICATE", StagedTelemetry::Replayed { message_id }) => {
                assert_eq!(message_id, fixture.message);
                assert_eq!(
                    payload,
                    serde_json::json!({"messageId": fixture.message, "status": "STORED"})
                );
            }
            ("INVALID_PAYLOAD", StagedTelemetry::Conflict) => assert_eq!(
                payload,
                serde_json::json!({"messageId": fixture.message, "status": "REJECTED", "errorCode": "MESSAGE_ID_CONFLICT"})
            ),
            _ => panic!("UNEXPECTED_TELEMETRY_RESULT"),
        }
    }
    let JournalProgress::TelemetryCommitted {
        ack,
        result: StagedTelemetry::Blocked,
        receipt: Some(receipt),
    } = consume_journal_head(&store, &FixtureDigest, &slot, budget)
        .await
        .unwrap()
    else {
        panic!("EXPECTED_MIXED_INVALID_RECEIPT");
    };
    let decision: Value = serde_json::from_str(&ack).unwrap();
    assert_eq!(decision["cursor"], "6");
    assert_eq!(decision["reason"], "INVALID_PAYLOAD");
    assert_receipt_lineage(&receipt, &fixture, 6);
    assert_eq!(
        serde_json::to_value(receipt.payload).unwrap(),
        serde_json::json!({
            "messageId": fixture.invalid_message,
            "status": "REJECTED",
            "errorCode": "TELEMETRY_INVALID",
            "pointIndex": 1,
        })
    );
    assert!(matches!(
        consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .unwrap(),
        JournalProgress::TelemetryCommitted {
            result: StagedTelemetry::Blocked,
            receipt: None,
            ..
        }
    ));
    assert!(
        consume_journal_head(&store, &FixtureDigest, &slot, budget)
            .await
            .is_err()
    );
}
