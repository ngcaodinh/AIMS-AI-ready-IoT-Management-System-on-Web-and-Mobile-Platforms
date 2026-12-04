use std::time::Duration;

use iot_application::device_ports::{DeviceStore, DeviceTransaction};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};

use super::*;
use crate::PgIdentityStore;

/// Param: key — UUID tổng hợp có phần đuôi fixture.
fn id(key: u64) -> Uuid {
    format!("00000000-0000-0000-0000-{key:012}")
        .parse()
        .unwrap()
}

/// Giữ đúng khóa của authorization/admission fixture và execution khi làm consumer.
async fn lock(tx: &mut PgUnitOfWork, device: Uuid, execution: bool) {
    let mut queries = vec![
        "SELECT 1 FROM public.users WHERE user_id='00000000-0000-0000-0000-000000000001' FOR SHARE",
        "SELECT 1 FROM public.workspaces WHERE workspace_id=$1 FOR SHARE",
    ];
    if execution {
        queries.extend([
            "SELECT 1 FROM public.rule_runtime WHERE workspace_id=$1 AND rule_id='00000000-0000-0000-0000-000000000701' FOR UPDATE",
            "SELECT 1 FROM public.rule_executions WHERE workspace_id=$1 AND rule_execution_id='00000000-0000-0000-0000-000000009601' FOR UPDATE",
        ]);
    }
    queries.extend([
        "SELECT 1 FROM public.devices WHERE workspace_id=$1 AND device_id=$2 FOR UPDATE",
        "SELECT 1 FROM public.actuator_states WHERE workspace_id=$1 AND device_id=$2 AND stream_key='fan' FOR UPDATE",
    ]);
    for statement in queries {
        let mut query = sqlx::query(statement);
        if statement.contains("$1") {
            query = query.bind(id(101));
        }
        if statement.contains("$2") {
            query = query.bind(device);
        }
        query.fetch_one(&mut *tx.transaction).await.unwrap();
    }
}

/// Stage the fixture result after checking the real session and workspace.
async fn stage_winner(
    tx: &mut PgUnitOfWork,
    fault: bool,
) -> Result<iot_application::command_admission::OriginalAdmission, ApplicationError> {
    use crate::ManualCommandIntent;
    use iot_application::command_admission::AdmissionKey;
    use iot_domain::{
        identity::SessionProof,
        template::{StreamType, StreamValue},
    };

    let proof = SessionProof {
        token_digest: [0x4a; 32],
        expected_context: None,
    };
    let locked = tx.lock_device_actor(&proof, None).await?;
    let actor =
        locked
            .session
            .authorize_actor(&locked.account, &proof, locked.observed_at, false)?;
    let scope = tx
        .lock_device_scope(id(101), actor.user_id())
        .await?
        .authorize(&actor, false)?;
    lock(tx, id(301), true).await;
    tx.stage_manual_command(&ManualCommandIntent {
        scope: &scope,
        actor: &actor,
        device: id(301),
        stream: "fan",
        stream_type: StreamType::Boolean,
        value: &StreamValue::Boolean(true),
        key: &AdmissionKey {
            route: "POST /api/v1/devices/00000000-0000-0000-0000-000000000301/commands",
            key_digest: &[0x11; 32],
            request_digest: &[0x22; 32],
        },
        manual_epoch: 1,
        correlation_id: id(if fault { 9699 } else { 9698 }),
        cancel_pending_command: Some(id(9610)),
    })
    .await
}

/// Kiểm staging, rollback, replay và lease/cutoff thật trên fixture role.
#[test]
#[ignore = "requires owned PostgreSQL manual override fixture"]
fn stages_scoped_override_and_live_receipt() {
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).unwrap();
    let (port, password) = input.trim_end().split_once(' ').unwrap();
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(async {
        let options=PgConnectOptions::new_without_pgpass().host("127.0.0.1").port(port.parse().unwrap())
                .username("iot_manual_override_fixture").password(password)
                .database("iot_platform_lab").ssl_mode(PgSslMode::Disable);
        let pool=PgPoolOptions::new().max_connections(3).connect_with(options.clone())
            .await.unwrap_or_else(|_| panic!("MANUAL_OVERRIDE_FIXTURE_CONNECTION"));
        let store=PgIdentityStore::new(pool.clone());
        let mut fault = store.begin_device().await.unwrap();
        assert!(stage_winner(&mut fault, true).await.is_err());
        fault.commit_device().await.unwrap();
        let mut rolled_back = store.begin_device().await.unwrap();
        let staged = stage_winner(&mut rolled_back, false).await.unwrap();
        assert_eq!((staged.expires_at - staged.issued_at).num_seconds(), 10);
        let externally_visible: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT FROM public.outbox_events WHERE event_type='ACTUATOR_MANUAL_EPOCH_ADVANCED')",
        ).fetch_one(&pool).await.unwrap();
        assert!(!externally_visible);
        drop(rolled_back);
        let mut winner = store.begin_device().await.unwrap();
        let admitted = stage_winner(&mut winner, false).await.unwrap();
        assert_ne!(admitted.command, staged.command);
        assert_eq!(winner.stage_manual_override_epoch(id(101),id(301),"fan",admitted.command).await.unwrap(),None);
        winner.commit_device().await.unwrap();
        let (event,old_lease):(Uuid,i64)=sqlx::query_as(
            "SELECT claimed_event_id,claimed_generation FROM public.claim_outbox('AUTOMATION_MANUAL_OVERRIDE',30,1)",
        ).fetch_one(&pool).await.unwrap();
        sqlx::query("UPDATE public.outbox_consumptions SET lease_until=clock_timestamp()
            WHERE outbox_event_id=$1 AND consumer_code='AUTOMATION_MANUAL_OVERRIDE'")
            .bind(event).execute(&pool).await.unwrap();
        let (reclaimed,lease):(Uuid,i64)=sqlx::query_as(
            "SELECT claimed_event_id,claimed_generation FROM public.claim_outbox('AUTOMATION_MANUAL_OVERRIDE',30,1)",
        ).fetch_one(&pool).await.unwrap();
        assert_eq!((reclaimed,lease),(event,old_lease+1));
        let scope=|| ManualOverrideScope{workspace:id(101),device:id(301),stream:"fan"};
        let mut rolled_back=store.begin_device().await.unwrap();
        lock(&mut rolled_back,id(301),true).await;
        assert!(rolled_back.stage_manual_override_action(scope(),event,lease,id(9601)).await.unwrap());
        drop(rolled_back);
        let mut tx=store.begin_device().await.unwrap();
        lock(&mut tx,id(301),true).await;
        assert!(!tx.stage_complete_manual_override(id(101),id(301),"fan",event,lease).await.unwrap());
        assert!(!tx.stage_manual_override_action(scope(),event,old_lease,id(9601)).await.unwrap());
        assert!(!tx.stage_complete_manual_override(id(101),id(301),"fan",event,old_lease).await.unwrap());
        assert!(!tx.stage_manual_override_action(scope(),event,lease,id(9603)).await.unwrap());
        assert!(tx.stage_manual_override_action(scope(),event,lease,id(9601)).await.unwrap());
        assert!(tx.stage_manual_override_action(scope(),event,lease,id(9602)).await.unwrap());
        assert!(!tx.stage_manual_override_action(scope(),event,lease,id(9601)).await.unwrap());
        assert!(tx.stage_complete_manual_override(id(101),id(301),"fan",event,lease).await.unwrap());
        tx.commit_device().await.unwrap();
        let contender=PgIdentityStore::new(PgPoolOptions::new().max_connections(1)
            .connect_with(options.application_name("manual-override-contender")).await.unwrap());
        let mut final_claim=store.begin_device().await.unwrap();
        lock(&mut final_claim,id(302),true).await;
        let pid:i32=sqlx::query_scalar("SELECT pg_backend_pid()").fetch_one(&mut *final_claim.transaction).await.unwrap();
        sqlx::query("UPDATE public.commands SET state='DISPATCHING',dispatch_intent_at=admitted_at WHERE workspace_id=$1 AND command_id=$2")
            .bind(id(101)).bind(id(9620)).execute(&mut *final_claim.transaction).await.unwrap();
        let manual=tokio::spawn(async move {
            let mut tx=contender.begin_device().await.unwrap();
            lock(&mut tx,id(302),false).await;
            let result=tx.stage_cancel_preclaim_automation(id(101),id(302),"fan",id(9620)).await.unwrap();
            tx.commit_device().await.unwrap();
            result
        });
        tokio::time::timeout(Duration::from_secs(5),async {
            loop {
                let blocked:bool=sqlx::query_scalar("SELECT EXISTS (SELECT FROM pg_stat_activity
                    WHERE application_name='manual-override-contender' AND $1=ANY(pg_blocking_pids(pid)))")
                    .bind(pid).fetch_one(&pool).await.unwrap();
                if blocked { break; }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }).await.expect("MANUAL_OVERRIDE_LOCK_BARRIER");
        final_claim.commit_device().await.unwrap();
        assert_eq!(manual.await.unwrap(),None);
    });
}
