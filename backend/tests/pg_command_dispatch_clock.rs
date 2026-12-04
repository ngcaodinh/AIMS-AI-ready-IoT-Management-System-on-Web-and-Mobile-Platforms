//! Owned PostgreSQL final-claim and simulated command delivery.

#![cfg(feature = "integrated-lab")]

use iot_platform_backend::{
    application::{
        command_clock::{CommandClockSource, command_deadline_from_clock},
        error::ApplicationError,
    },
    device_messages::CommandDispatch,
    domain::command_clock::{ClockBinding, ClockEvidence, ClockPolicy},
};
use serde::Deserialize;
use sqlx::{
    ConnectOptions, PgPool, Postgres, Row, Transaction,
    postgres::{PgConnectOptions, PgPoolOptions, PgRow, PgSslMode},
};
use uuid::Uuid;

#[derive(Deserialize)]
struct Fixture {
    port: u16,
    issuer_password: String,
    claimant_password: String,
    crash_after_commit: bool,
    denial: Option<String>,
    result_consumer_password: Option<String>,
}

/// Execute the lab journal worker with a dedicated consumer connection.
#[tokio::test]
#[ignore = "requires an owned PostgreSQL results journal head"]
async fn worker_commits_result_before_returning_ack() {
    use iot_platform_backend::{
        postgres::{JournalSlot, PgIdentityStore},
        telemetry_ingest::consume_fixture_command_result,
    };
    use std::num::NonZeroUsize;

    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture =
        serde_json::from_str(&line).expect("COMMAND_RESULT_WORKER_FIXTURE_INPUT");
    drop(line);
    let password = fixture
        .result_consumer_password
        .expect("owned consumer login");
    let consumer = pool(fixture.port, "command_consumer", &password).await;
    drop(password);
    let store = PgIdentityStore::new(consumer);
    let slot = JournalSlot {
        name: "command-lab",
        term: 1,
        incarnation: id(9802),
    };
    let budget = NonZeroUsize::new(16_000).unwrap();
    let ack = consume_fixture_command_result(&store, &slot, budget)
        .await
        .unwrap()
        .unwrap();
    let wire: serde_json::Value = serde_json::from_str(&ack).unwrap();
    assert_eq!(wire["cursor"], "1");
    assert_eq!(wire["decision"], "ADMITTED");
    assert_eq!(wire["reason"], "APPLIED");
    assert!(
        consume_fixture_command_result(&store, &slot, budget)
            .await
            .unwrap()
            .is_none()
    );
}

fn id(value: u64) -> Uuid {
    format!("00000000-0000-0000-0000-{value:012}")
        .parse()
        .unwrap()
}

async fn pool(port: u16, user: &str, password: &str) -> PgPool {
    PgPoolOptions::new()
        .max_connections(3)
        .connect_with(
            PgConnectOptions::new_without_pgpass()
                .host("127.0.0.1")
                .port(port)
                .username(user)
                .password(password)
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable)
                .disable_statement_logging(),
        )
        .await
        .expect("COMMAND_DISPATCH_FIXTURE_LOGIN")
}

async fn observe(
    issuer: &PgPool,
    boot: Uuid,
    connection: Uuid,
    tick: i64,
    uncertainty: i64,
) -> bool {
    sqlx::query_scalar(
        "SELECT command_lab.observe($1,$2,floor(extract(epoch FROM clock_timestamp())*1000)::bigint,$3,$4)",
    )
    .bind(boot)
    .bind(connection)
    .bind(tick)
    .bind(uncertainty)
    .fetch_one(issuer)
    .await
    .unwrap()
}

async fn claim(tx: &mut Transaction<'_, Postgres>, event: Uuid) -> Option<PgRow> {
    sqlx::query("SELECT * FROM command_lab.claim_final($1)")
        .bind(event)
        .fetch_optional(&mut **tx)
        .await
        .unwrap()
}

async fn claim_and_commit(pool: &PgPool) -> Option<PgRow> {
    let mut tx = pool.begin().await.unwrap();
    let result = claim(&mut tx, id(9811)).await;
    tx.commit().await.unwrap();
    result
}

struct CommittedFixtureClock(ClockEvidence);

impl CommandClockSource for CommittedFixtureClock {
    async fn clock_observation(
        &mut self,
        binding: ClockBinding,
    ) -> Result<Option<ClockEvidence>, ApplicationError> {
        Ok((self.0.binding == binding).then_some(self.0))
    }
}

/// Exercise the actual dispatch authority boundary before interpreting an attempt as a send.
#[tokio::test]
#[ignore = "requires owned PostgreSQL command authority fixture"]
async fn scoped_clock_and_final_claim_are_one_shot() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture = serde_json::from_str(&line).expect("COMMAND_DISPATCH_FIXTURE_INPUT");
    drop(line);
    let issuer = pool(
        fixture.port,
        "iot_command_lab_issuer",
        &fixture.issuer_password,
    )
    .await;
    let claimant = pool(
        fixture.port,
        "iot_command_lab_claim",
        &fixture.claimant_password,
    )
    .await;
    drop(fixture.issuer_password);
    drop(fixture.claimant_password);

    for (login, statement) in [
        (&issuer, "SELECT * FROM command_lab.claim_final(NULL)"),
        (
            &claimant,
            "SELECT command_lab.observe(NULL,NULL,NULL,NULL,NULL)",
        ),
        (&claimant, "SELECT * FROM public.command_final_attempts"),
        (&claimant, "SELECT * FROM command_lab.clock_evidence"),
        (&claimant, "SELECT payload FROM public.outbox_events"),
        (&issuer, "SELECT * FROM public.device_credentials"),
    ] {
        let error = sqlx::query(statement).fetch_all(login).await.unwrap_err();
        assert_eq!(
            error.as_database_error().unwrap().code().as_deref(),
            Some("42501")
        );
    }

    assert!(claim_and_commit(&claimant).await.is_none(), "clock missing");
    assert!(!observe(&issuer, id(1), id(9804), 10_000, 75).await);
    assert!(!observe(&issuer, id(9805), id(1), 10_000, 75).await);
    assert!(!observe(&issuer, id(9805), id(9804), 10_000, 101).await);
    assert!(observe(&issuer, id(9805), id(9804), 10_000, 75).await);
    assert!(!observe(&issuer, id(9805), id(9804), 9_999, 75).await);
    if let Some(denial) = fixture.denial {
        if denial == "stale-clock" {
            tokio::time::sleep(std::time::Duration::from_millis(2100)).await;
        }
        assert!(claim_and_commit(&claimant).await.is_none(), "{denial}");
        return;
    }
    let mut wrong_event = claimant.begin().await.unwrap();
    assert!(claim(&mut wrong_event, id(9813)).await.is_none());
    wrong_event.rollback().await.unwrap();

    let mut before_commit = claimant.begin().await.unwrap();
    let rolled_back: Uuid = claim(&mut before_commit, id(9811))
        .await
        .unwrap()
        .get("attempt");
    before_commit.rollback().await.unwrap();

    // The DB record exists after a committed claim even when the sender never reaches transport.
    let (left, right) = tokio::join!(claim_and_commit(&claimant), claim_and_commit(&claimant));
    assert_ne!(left.is_some(), right.is_some());
    let committed = left.or(right).unwrap();
    assert_ne!(committed.get::<Uuid, _>("attempt"), rolled_back);
    assert!(
        claim_and_commit(&claimant).await.is_none(),
        "no send grant on retry"
    );
    if fixture.crash_after_commit {
        return;
    }

    let binding = ClockBinding {
        workspace: committed.get("workspace"),
        device: committed.get("device"),
        boot: committed.get("boot"),
        credential: committed.get("credential"),
        credential_generation: committed.get("credential_generation"),
        connection: committed.get("connection"),
        connection_generation: committed.get("connection_generation"),
        fence_revision: committed.get("fence_revision"),
    };
    let ms = |field| u64::try_from(committed.get::<i64, _>(field)).unwrap();
    let policy = ClockPolicy {
        issuer: committed.get("issuer"),
        max_age_ms: ms("max_age_ms"),
        max_uncertainty_ms: ms("max_uncertainty_ms"),
    };
    let observation = ClockEvidence {
        issuer: policy.issuer,
        binding,
        observed_at_ms: committed.get("observed_ms"),
        device_utc_at_observation_ms: committed.get("device_utc_ms"),
        device_monotonic_at_observation_ms: ms("device_monotonic_ms"),
        uncertainty_ms: ms("uncertainty_ms"),
    };
    let now = committed.get("now_ms");
    let expires = committed.get("expires_ms");
    let mut source = CommittedFixtureClock(observation);
    let deadline = command_deadline_from_clock(&mut source, policy, binding, now, expires)
        .await
        .unwrap()
        .unwrap();
    let replacement = ClockBinding {
        connection: id(1),
        ..binding
    };
    assert!(
        command_deadline_from_clock(&mut source, policy, replacement, now, expires)
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        command_deadline_from_clock(&mut source, policy, binding, expires, expires)
            .await
            .unwrap()
            .is_none()
    );
    let issued: chrono::DateTime<chrono::Utc> = committed.get("issued_at");
    let expires_at: chrono::DateTime<chrono::Utc> = committed.get("expires_at");
    assert_eq!((expires_at - issued).num_seconds(), 10);

    let observed_tick = observation.device_monotonic_at_observation_ms;
    let receiver_tick = observed_tick + u64::try_from(now - observation.observed_at_ms).unwrap();
    let mut simulated_deliveries = Vec::new();
    let current: bool = sqlx::query_scalar("SELECT command_lab.delivery_current($1)")
        .bind(committed.get::<Uuid, _>("attempt"))
        .fetch_one(&claimant)
        .await
        .unwrap();
    if current && binding.connection == id(9804) && deadline.permits(receiver_tick) {
        let requested = committed.get("requested");
        let stream: String = committed.get("stream");
        let packet = CommandDispatch {
            command_id: committed.get("command"),
            actuator_key: &stream,
            requested: &requested,
            issued_at: issued,
            expires_at,
            correlation_id: committed.get("correlation"),
        };
        simulated_deliveries.push((
            format!("iot/v1/devices/{}/commands", binding.device),
            serde_json::from_slice::<serde_json::Value>(&packet.encode().unwrap()).unwrap(),
        ));
    }
    assert_eq!(
        simulated_deliveries,
        vec![(
            format!("iot/v1/devices/{}/commands", id(301)),
            serde_json::json!({
                "commandId": id(9808),
                "type": "SET_VALUE",
                "params": {"key":"fan","value":true},
                "issuedAt": issued.to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
                "expiresAt": expires_at.to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
                "correlationId": id(9810),
            }),
        )]
    );
    assert!(!deadline.permits(observed_tick + 10_000));
}
