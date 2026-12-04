//! FEAT-TN-024 trên PostgreSQL sở hữu với barrier của source transaction.

use std::io::{BufRead, Write};

use chrono::{TimeDelta, Utc};
use iot_application::{
    error::ApplicationError,
    rule_evaluation::{
        ReceiptDecision, RuleDecisionReceipt, RuleEvaluationOutcome, RuleEvaluationService,
        RuleTriggerIntake,
    },
};
use iot_domain::identity::SecretString;
use iot_postgres::{PgIdentityStore, RuleSourceDecision, RuleSourceKind, ThresholdProduction};
use serde::Deserialize;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use uuid::Uuid;

#[derive(Deserialize)]
struct Input {
    port: u16,
    password: String,
}

/// Dùng cùng UUID synthetic với fixture SQL.
fn id(number: u16) -> Uuid {
    format!("00000000-0000-0000-0000-{number:012}")
        .parse()
        .unwrap()
}

/// Chờ runner thực hiện source commit hoặc fault đúng phase, không chuyển DB credential mới.
fn stage(input: &mut impl BufRead, marker: &str) {
    println!("{marker}");
    std::io::stdout().flush().unwrap();
    let mut line = String::new();
    input.read_line(&mut line).unwrap();
    assert_eq!(line.trim(), "OK");
}

/// Opaque stable key là output đã chọn của intake fixture, không tái sinh từ latest marker.
fn intake(key: &str) -> RuleTriggerIntake {
    RuleTriggerIntake {
        workspace_id: id(101),
        rule_id: id(701),
        rule_version_id: id(810),
        generation: 2,
        stable_trigger_id: key.into(),
        intake_expires_at: Utc::now() + TimeDelta::minutes(2),
    }
}

/// Kiểm lock thực, mới nhất NULL, replay, TRUE không admission, rollback và revoke owner.
#[tokio::test]
#[ignore = "requires the owned PostgreSQL rule fixture --evaluation"]
async fn rule_evaluation_locks_and_records_no_match_once() {
    let mut stdin = std::io::stdin().lock();
    let mut line = String::new();
    stdin.read_line(&mut line).unwrap();
    let input: Input = serde_json::from_str(&line).unwrap();
    let password = SecretString::new(input.password);
    let pool = PgPoolOptions::new()
        .max_connections(3)
        .connect_with(
            PgConnectOptions::new()
                .host("127.0.0.1")
                .port(input.port)
                .username("iot_repository_probe")
                .password(password.expose())
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap_or_else(|_| panic!("RULE_EVAL_RUNTIME_CONNECT"));
    drop(password);
    let service = RuleEvaluationService::new(PgIdentityStore::new(pool.clone()));
    let mut foreign = intake("foreign-scope");
    foreign.workspace_id = id(102);
    assert_eq!(
        service.evaluate(&foreign).await,
        Err(ApplicationError::Forbidden)
    );
    let mut stale = intake("wrong-generation");
    stale.generation = 1;
    assert_eq!(
        service.evaluate(&stale).await,
        Ok(RuleEvaluationOutcome::StaleIntake)
    );
    let decision = intake("locked-marker");
    stage(&mut stdin, "RULE_EVAL_LOCK_MARKER");
    let RuleEvaluationOutcome::RecordedNoMatch(execution_id) =
        service.evaluate(&decision).await.unwrap()
    else {
        panic!("RULE_EVAL_EXPECTED_LOCKED_NO_MATCH");
    };
    stage(&mut stdin, "RULE_EVAL_ADVANCE_GOOD");
    assert_eq!(
        service.evaluate(&decision).await,
        Ok(RuleEvaluationOutcome::Replay(RuleDecisionReceipt {
            decision: ReceiptDecision::NoMatch,
            execution_id: Some(execution_id),
        }))
    );
    assert_eq!(
        service.evaluate(&intake("true-boundary")).await,
        Ok(RuleEvaluationOutcome::RequiresAdmission)
    );
    stage(&mut stdin, "RULE_EVAL_DENY_SNAPSHOT");
    let retry = intake("retry-after-rollback");
    assert_eq!(
        service.evaluate(&retry).await,
        Err(ApplicationError::Unavailable)
    );
    stage(&mut stdin, "RULE_EVAL_RESTORE_SNAPSHOT");
    let (left, right) = tokio::join!(service.evaluate(&retry), service.evaluate(&retry));
    match (left.unwrap(), right.unwrap()) {
        (RuleEvaluationOutcome::RecordedNoMatch(id), RuleEvaluationOutcome::Replay(receipt))
        | (RuleEvaluationOutcome::Replay(receipt), RuleEvaluationOutcome::RecordedNoMatch(id)) => {
            assert_eq!(
                receipt,
                RuleDecisionReceipt {
                    decision: ReceiptDecision::NoMatch,
                    execution_id: Some(id)
                }
            );
        }
        result => panic!("RULE_EVAL_CONCURRENT_DECISIONS {result:?}"),
    }
    stage(&mut stdin, "RULE_EVAL_REVOKE");
    assert_eq!(
        service.evaluate(&intake("after-revoke")).await,
        Err(ApplicationError::Forbidden)
    );
    pool.close().await;
    println!("RULE_EVALUATION_PASS");
}

/// Kiểm fanout, stale lease, terminal ACK và rollback bằng role runtime disposable.
#[tokio::test]
#[ignore = "requires owned PostgreSQL source decision fixture"]
async fn source_decision_commits_fanout_and_ack_atomically() {
    let mut stdin = std::io::stdin().lock();
    let mut line = String::new();
    stdin.read_line(&mut line).unwrap();
    let input: Input = serde_json::from_str(&line).unwrap();
    let password = SecretString::new(input.password);
    let pool = PgPoolOptions::new()
        .max_connections(3)
        .connect_with(
            PgConnectOptions::new()
                .host("127.0.0.1")
                .port(input.port)
                .username("iot_repository_probe")
                .password(password.expose())
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap();
    drop(password);
    let store = PgIdentityStore::new(pool.clone());
    let ws = id(101);
    let device = id(301);
    let claim = |kind| store.claim_rule_source(ws, device, kind, 45);
    assert!(
        store
            .claim_rule_source(id(102), device, RuleSourceKind::Connectivity, 45)
            .await
            .unwrap()
            .is_none()
    );
    let first = claim(RuleSourceKind::Connectivity).await.unwrap().unwrap();
    assert_eq!((first.event, first.generation), (id(951), 1));
    assert_eq!(
        store.freeze_rule_source_fanout(first).await.unwrap(),
        Some(2)
    );
    assert_eq!(
        store.freeze_rule_source_fanout(first).await.unwrap(),
        Some(2)
    );
    assert_eq!(
        store.decide_rule_source(first, id(814)).await.unwrap(),
        RuleSourceDecision::Stale
    );
    let result = store.decide_rule_source(first, id(811)).await.unwrap();
    assert!(matches!(
        result,
        RuleSourceDecision::Terminal {
            execution_id: Some(_),
            acknowledged: false
        }
    ));
    assert_eq!(
        store.decide_rule_source(first, id(811)).await.unwrap(),
        result
    );
    stage(&mut stdin, "SOURCE_EXPIRE");
    let second = claim(RuleSourceKind::Connectivity).await.unwrap().unwrap();
    assert_eq!((second.event, second.generation), (first.event, 2));
    assert_eq!(
        store.decide_rule_source(second, id(811)).await.unwrap(),
        result
    );
    assert_eq!(
        store.decide_rule_source(first, id(812)).await.unwrap(),
        RuleSourceDecision::Stale
    );
    stage(&mut stdin, "SOURCE_DENY_FRONTIER");
    assert!(store.decide_rule_source(second, id(812)).await.is_err());
    stage(&mut stdin, "SOURCE_RESTORE_FRONTIER");
    assert!(matches!(
        store.decide_rule_source(second, id(812)).await.unwrap(),
        RuleSourceDecision::Terminal {
            execution_id: Some(_),
            acknowledged: true
        }
    ));
    assert_eq!(
        store.decide_rule_source(second, id(812)).await.unwrap(),
        RuleSourceDecision::Stale
    );

    stage(&mut stdin, "SOURCE_BEGIN_HOLD");
    let opening = claim(RuleSourceKind::Threshold).await.unwrap().unwrap();
    assert_eq!(opening.event, id(964));
    assert_eq!(store.freeze_rule_source_fanout(opening).await.unwrap(), Some(1));
    assert_eq!(
        store.produce_threshold_episode(opening, id(813)).await.unwrap(),
        ThresholdProduction::Consumed { acknowledged: true }
    );
    stage(&mut stdin, "SOURCE_COMPLETE_HOLD");
    let threshold = claim(RuleSourceKind::Threshold).await.unwrap().unwrap();
    assert_eq!(threshold.event, id(965));
    assert_eq!(
        store.freeze_rule_source_fanout(threshold).await.unwrap(),
        Some(1)
    );
    assert!(matches!(
        {
            stage(&mut stdin, "SOURCE_DENY_FIRE");
            assert!(
                store
                    .produce_threshold_episode(threshold, id(813))
                    .await
                    .is_err()
            );
            stage(&mut stdin, "SOURCE_RESTORE_FIRE");
            assert_eq!(
                store
                    .produce_threshold_episode(threshold, id(813))
                    .await
                    .unwrap(),
                ThresholdProduction::Fired
            );
            assert_eq!(
                store
                    .produce_threshold_episode(threshold, id(813))
                    .await
                    .unwrap(),
                ThresholdProduction::Fired
            );
            stage(&mut stdin, "SOURCE_CHECK_FIRE");
            stage(&mut stdin, "SOURCE_EXPIRE_FIRE");
            assert_eq!(
                store.produce_threshold_episode(threshold, id(813)).await.unwrap(),
                ThresholdProduction::Stale
            );
            assert_eq!(
                store.decide_rule_source(threshold, id(813)).await.unwrap(),
                RuleSourceDecision::Stale
            );
            let replacement = claim(RuleSourceKind::Threshold).await.unwrap().unwrap();
            assert_eq!(replacement.event, threshold.event);
            assert_eq!(replacement.generation, threshold.generation + 1);
            assert_eq!(
                store.decide_rule_source(threshold, id(813)).await.unwrap(),
                RuleSourceDecision::Stale
            );
            assert_eq!(
                store.produce_threshold_episode(replacement, id(813)).await.unwrap(),
                ThresholdProduction::Fired
            );
            stage(&mut stdin, "SOURCE_CHECK_RECLAIM_FIRE");
            store.decide_rule_source(replacement, id(813)).await.unwrap()
        },
        RuleSourceDecision::Terminal {
            execution_id: Some(_),
            acknowledged: true
        }
    ));
    stage(&mut stdin, "SOURCE_COOLDOWN_EDGES");
    for event in [966, 967] {
        let edge = claim(RuleSourceKind::Threshold).await.unwrap().unwrap();
        assert_eq!(edge.event, id(event));
        assert_eq!(store.freeze_rule_source_fanout(edge).await.unwrap(), Some(1));
        if event == 967 {
            stage(&mut stdin, "SOURCE_DENY_COOLDOWN");
            assert!(store.produce_threshold_episode(edge, id(813)).await.is_err());
            stage(&mut stdin, "SOURCE_RESTORE_COOLDOWN");
        }
        assert_eq!(
            store.produce_threshold_episode(edge, id(813)).await.unwrap(),
            ThresholdProduction::Consumed { acknowledged: true }
        );
        assert_eq!(
            store.produce_threshold_episode(edge, id(813)).await.unwrap(),
            ThresholdProduction::Stale
        );
    }
    stage(&mut stdin, "SOURCE_ADVANCE");
    let newer = claim(RuleSourceKind::Connectivity).await.unwrap().unwrap();
    assert_eq!(newer.event, id(952));
    assert_eq!(
        store.freeze_rule_source_fanout(newer).await.unwrap(),
        Some(1)
    );
    assert_eq!(
        store.decide_rule_source(newer, id(814)).await.unwrap(),
        RuleSourceDecision::RequiresAdmission
    );
    stage(&mut stdin, "SOURCE_SUPERSEDE_PRESENCE");
    assert_eq!(
        store.decide_rule_source(newer, id(814)).await.unwrap(),
        RuleSourceDecision::Terminal {
            execution_id: None,
            acknowledged: true
        }
    );
    let late = claim(RuleSourceKind::Threshold).await.unwrap().unwrap();
    assert_eq!(late.event, id(961));
    assert_eq!(store.freeze_rule_source_fanout(late).await.unwrap(), None);
    pool.close().await;
    println!("RULE_SOURCE_DECISION_PASS");
}
