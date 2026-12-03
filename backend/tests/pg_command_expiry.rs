//! Kiểm writer FEAT018 dưới role fixture giới hạn, không mở MQTT.

#![cfg(feature = "integrated-lab")]

use std::time::Duration;

use iot_platform_backend::{
    application::device_ports::{DeviceStore, DeviceTransaction},
    postgres::PgIdentityStore,
};
use serde::Deserialize;
use sqlx::{
    PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Fixture {
    database_port: u16,
    database_password: String,
}

/// Param: key — số cuối của UUID tổng hợp được seed bởi fixture SQL.
fn identity(key: u64) -> Uuid {
    format!("00000000-0000-0000-0000-{key:012}")
        .parse()
        .unwrap()
}

/// Param: pool — pool role fixture, blocker — backend đã giữ khóa transaction.
async fn wait_for_contender(pool: &PgPool, blocker: i32) {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let waiting: bool = sqlx::query_scalar(
                "SELECT EXISTS (SELECT FROM pg_stat_activity
                 WHERE application_name='command-expiry-contender' AND $1=ANY(pg_blocking_pids(pid)))",
            )
            .bind(blocker)
            .fetch_one(pool)
            .await
            .unwrap();
            if waiting {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("COMMAND_ACTUATOR_LOCK_BARRIER");
}

/// Param: pool — role fixture. Đọc state công khai, không cần quyền đọc payload outbox.
async fn command_state(pool: &PgPool, key: u64) -> (String, String, i64) {
    sqlx::query_as(
        "SELECT state,outcome,revision FROM public.commands WHERE workspace_id=$1 AND command_id=$2",
    )
    .bind(identity(101))
    .bind(identity(key))
    .fetch_one(pool)
    .await
    .unwrap()
}

/// Kiểm cùng lệnh trên transaction thật: rollback, replay, scope và race với dispatch claim.
#[tokio::test]
#[ignore = "requires owned PostgreSQL with the command expiry fixture role"]
async fn manual_expiry_preserves_one_terminal_revision_and_dispatch_winner() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let fixture: Fixture =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("COMMAND_EXPIRY_FIXTURE"));
    drop(line);
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(fixture.database_port)
        .username("iot_command_expiry_fixture")
        .password(&fixture.database_password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable);
    let pool = PgPoolOptions::new()
        .max_connections(3)
        .connect_with(options.clone())
        .await
        .unwrap_or_else(|_| panic!("COMMAND_EXPIRY_CONNECT"));
    let contender_pool = PgPoolOptions::new()
        .max_connections(1)
        .connect_with(options.application_name("command-expiry-contender"))
        .await
        .unwrap_or_else(|_| panic!("COMMAND_EXPIRY_CONTENDER_CONNECT"));
    let store = PgIdentityStore::new(pool.clone());
    let workspace = identity(101);
    let device = identity(301);
    let command = identity(9501);
    let scope_check: bool = sqlx::query_scalar(
        "SELECT NOT has_column_privilege(session_user,'public.outbox_events','payload','SELECT')
            AND NOT has_column_privilege(session_user,'public.actuator_states','manual_epoch','UPDATE')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(scope_check);

    let mut tx = store.begin_device().await.unwrap();
    assert_eq!(
        tx.stage_manual_command_expiry(identity(102), device, "fan", command)
            .await
            .unwrap(),
        None
    );
    assert_eq!(
        tx.stage_manual_command_expiry(workspace, identity(302), "fan", identity(9502))
            .await
            .unwrap(),
        None
    );
    assert_eq!(
        tx.stage_manual_command_expiry(workspace, device, "fan", command)
            .await
            .unwrap(),
        Some(2)
    );
    assert_eq!(command_state(&pool, 9501).await.0, "ADMITTED");
    drop(tx);

    let mut tx = store.begin_device().await.unwrap();
    assert_eq!(
        tx.stage_manual_command_expiry(workspace, device, "fan", command)
            .await
            .unwrap(),
        Some(2)
    );
    tx.commit_device().await.unwrap();
    let mut retry = store.begin_device().await.unwrap();
    assert_eq!(
        retry
            .stage_manual_command_expiry(workspace, device, "fan", command)
            .await
            .unwrap(),
        None
    );
    retry.commit_device().await.unwrap();
    assert_eq!(
        command_state(&pool, 9501).await,
        ("EXPIRED_BEFORE_DISPATCH".into(), "FAILED".into(), 2)
    );
    // known-not-sent-expired: completion của server độc lập với kết quả thiết bị và response replay.
    let preserved: bool = sqlx::query_scalar(
        "SELECT c.boolean_value AND c.dispatch_intent_at IS NULL AND c.terminal_at >= c.deadline_at
            AND i.response_status=202 AND i.sanitized_result->>'id'=c.command_id::text
            AND i.sanitized_result->>'state'='ADMITTED' AND i.sanitized_result->>'outcome'='PENDING'
            AND (i.sanitized_result->>'expiresAt')::timestamptz=c.deadline_at
            AND a.last_reported_value='false'::jsonb AND a.reported_source='TELEMETRY'
            AND NOT EXISTS (SELECT FROM public.command_result_receipts r WHERE (r.workspace_id,r.command_id)=(c.workspace_id,c.command_id))
            AND NOT EXISTS (SELECT FROM public.command_evidence e WHERE (e.workspace_id,e.command_id)=(c.workspace_id,c.command_id))
            AND NOT EXISTS (SELECT FROM public.command_resolutions r WHERE (r.workspace_id,r.command_id)=(c.workspace_id,c.command_id))
         FROM public.commands c JOIN public.workspace_idempotency_records i USING (workspace_id,command_id)
         JOIN public.actuator_states a USING (workspace_id,device_id,stream_key)
         WHERE c.workspace_id=$1 AND c.command_id=$2",
    )
    .bind(workspace)
    .bind(command)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(preserved, "COMMAND_EXPIRY_DURABLE_READ_FACTS");
    let projected: (String, String, String) = sqlx::query_as(
        "SELECT resource_id,revision,data->>'deviceId' FROM public.read_realtime_outbox_v1(
            $1,(SELECT outbox_event_id FROM public.outbox_events WHERE workspace_id=$1 AND event_key=$2))",
    )
    .bind(workspace)
    .bind(format!("command.updated:{command}:2"))
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(
        projected,
        (command.to_string(), "2".into(), device.to_string())
    );
    let mut fault = store.begin_device().await.unwrap();
    assert!(
        fault
            .stage_manual_command_expiry(workspace, identity(304), "fan", identity(9504))
            .await
            .is_err()
    );
    drop(fault);
    assert_eq!(
        command_state(&pool, 9504).await,
        ("ADMITTED".into(), "PENDING".into(), 1)
    );

    let dispatch_device = identity(303);
    let dispatch_command = identity(9503);
    let mut dispatch = pool.begin().await.unwrap();
    let blocker: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *dispatch)
        .await
        .unwrap();
    for statement in [
        "SELECT 1 FROM public.workspaces WHERE workspace_id=$1 FOR SHARE",
        "SELECT 1 FROM public.devices WHERE workspace_id=$1 AND device_id=$2 FOR UPDATE",
        "SELECT 1 FROM public.actuator_states WHERE workspace_id=$1 AND device_id=$2 AND stream_key='fan' FOR UPDATE",
    ] {
        let mut query = sqlx::query(statement).bind(workspace);
        if statement.contains("$2") {
            query = query.bind(dispatch_device);
        }
        query.fetch_one(&mut *dispatch).await.unwrap();
    }
    sqlx::query(
        "UPDATE public.commands SET state='DISPATCHING',dispatch_intent_at=admitted_at,revision=2
         WHERE workspace_id=$1 AND device_id=$2 AND command_id=$3",
    )
    .bind(workspace)
    .bind(dispatch_device)
    .bind(dispatch_command)
    .execute(&mut *dispatch)
    .await
    .unwrap();
    let contender = tokio::spawn(async move {
        let store = PgIdentityStore::new(contender_pool);
        let mut tx = store.begin_device().await.unwrap();
        let result = tx
            .stage_manual_command_expiry(workspace, dispatch_device, "fan", dispatch_command)
            .await
            .unwrap();
        tx.commit_device().await.unwrap();
        result
    });
    wait_for_contender(&pool, blocker).await;
    dispatch.commit().await.unwrap();
    assert_eq!(contender.await.unwrap(), None);
    assert_eq!(
        command_state(&pool, 9503).await,
        ("DISPATCHING".into(), "PENDING".into(), 2)
    );
}
