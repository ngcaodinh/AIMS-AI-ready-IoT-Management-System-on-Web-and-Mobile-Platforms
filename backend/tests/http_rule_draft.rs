//! FEAT-TN-023 GET/list trên router và PostgreSQL fixture sở hữu; runner chuyển secret qua stdin.

#![cfg(feature = "integrated-lab")]

use std::io::{BufRead, Write};

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Method, Request, StatusCode, header},
};
use iot_platform_backend::{
    adapters::security::{CryptoService, PasswordService},
    application::{
        audit::{AuditFilters, AuditPageError, AuditPageRequest, AuditRange},
        error::ApplicationError,
        identity::IdentityService,
        rule_draft::{RuleDraftService, RuleWriteError},
    },
    domain::{
        audit::AuditCursor,
        identity::{SecretString, SessionProof},
        preferences::DisplayTimezone,
        rule_lifecycle::RuleRuntimeChange,
    },
    http::{
        DryRunBudget, HttpState, audit_cursor, integrated_lab_batch2b_router,
        integrated_lab_router, integrated_lab_rule_dry_run_router,
        integrated_lab_rule_lifecycle_router, integrated_lab_rule_publication_router,
    },
    postgres::PgIdentityStore,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{
    PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use tower::ServiceExt;
use uuid::Uuid;

#[path = "rule_realtime_socket/cases.rs"]
mod rule_realtime_socket;
use rule_realtime_socket::round_trip;

#[derive(Deserialize)]
struct FixtureInput {
    port: u16,
    password: String,
    owner: String,
    admin: String,
    foreign: String,
    observer: Option<String>,
    #[serde(default)]
    publication_socket: bool,
}

/// Current Admin và CAS phải thắng trước khi đóng Device; lỗi audit rollback toàn bộ.
#[tokio::test]
#[ignore = "requires owned 039 suspend overlay"]
async fn device_suspend_commits_only_local_pending_intent() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    let crypto = CryptoService::new(PasswordService::default(), [32; 32])
        .await
        .unwrap();
    let service = IdentityService::new(PgIdentityStore::new(pool.clone()), crypto);
    let proof = |token: &str| SessionProof {
        token_digest: Sha256::digest(token).into(),
        expected_context: None,
    };
    let owner = proof(&fixture.owner);
    let admin = proof(&fixture.admin);
    let other = proof(&fixture.foreign);
    let workspace = id(101).parse().unwrap();
    let device = id(301).parse().unwrap();
    let suspend = |proof, workspace, device, revision, reason| {
        service.suspend_device(proof, workspace, device, revision, Uuid::new_v4(), reason)
    };
    assert!(
        suspend(&owner, workspace, device, 1, "reason")
            .await
            .is_err()
    );
    assert!(matches!(
        suspend(&other, id(102).parse().unwrap(), device, 1, "reason").await,
        Err(ApplicationError::ResourceNotFound)
    ));
    assert!(matches!(
        suspend(&admin, workspace, device, 0, "reason").await,
        Err(ApplicationError::StaleRevision)
    ));
    assert!(matches!(
        suspend(&admin, workspace, device, 1, " ").await,
        Err(ApplicationError::InvalidInput)
    ));
    let (left, right) = tokio::join!(
        suspend(&admin, workspace, device, 1, " Cafe\u{301} "),
        suspend(&admin, workspace, device, 1, " Cafe\u{301} ")
    );
    let pending = match (left, right) {
        (Ok(pending), Err(ApplicationError::StaleRevision))
        | (Err(ApplicationError::StaleRevision), Ok(pending)) => pending,
        pair => panic!("suspend CAS: {pair:?}"),
    };
    assert_eq!((pending.revision, pending.lifecycle_epoch), (2, 2));
    assert_eq!(
        suspend(&admin, workspace, device, 2, "changed reason")
            .await
            .unwrap(),
        pending
    );
    assert!(matches!(
        suspend(&admin, workspace, id(302).parse().unwrap(), 1, "fault").await,
        Err(ApplicationError::Unavailable)
    ));
    let c2 = id(303).parse().unwrap();
    let transferred = suspend(&admin, workspace, c2, 1, "C2 cleanup")
        .await
        .unwrap();
    assert_eq!((transferred.revision, transferred.lifecycle_epoch), (2, 2));
    assert!(matches!(
        suspend(&admin, workspace, c2, 1, "stale").await,
        Err(ApplicationError::StaleRevision)
    ));
    assert_eq!(
        suspend(&admin, workspace, c2, 2, "replay").await.unwrap(),
        transferred
    );
    pool.close().await;
    println!("DEVICE_SUSPEND_PASS");
}

/// Tạo UUID fixture theo cùng profile với fixture SQL platform.
fn id(value: u16) -> String {
    format!("00000000-0000-0000-0000-{value:012}")
}

/// Gọi router thật với bearer chỉ trong header và trả status/cache/body đã giới hạn.
async fn get(
    router: &Router,
    token: &str,
    workspace: u16,
    uri: &str,
) -> (StatusCode, HeaderMap, Value) {
    call(router, token, workspace, uri, Method::GET, None, None).await
}

/// Gửi body JSON và revision tùy chọn qua cùng normal router của GET/POST/PATCH.
async fn call(
    router: &Router,
    token: &str,
    workspace: u16,
    uri: &str,
    method: Method,
    body: Option<Value>,
    revision: Option<&str>,
) -> (StatusCode, HeaderMap, Value) {
    let mut request = Request::builder()
        .method(method)
        .uri(uri)
        .header("x-workspace-id", id(workspace))
        .header(header::AUTHORIZATION, format!("Bearer {token}"));
    if let Some(revision) = revision {
        request = request.header(header::IF_MATCH, revision);
    }
    let body = body.map_or_else(Body::empty, |value| Body::from(value.to_string()));
    let request = request
        .header(header::CONTENT_TYPE, "application/json")
        .body(body)
        .unwrap_or_else(|_| panic!("RULE_HTTP_REQUEST"));
    let response = router
        .clone()
        .oneshot(request)
        .await
        .unwrap_or_else(|_| panic!("RULE_HTTP_CALL"));
    let (parts, body) = response.into_parts();
    let bytes = to_bytes(body, 65_536)
        .await
        .unwrap_or_else(|_| panic!("RULE_RESPONSE_BODY"));
    let value = serde_json::from_slice(&bytes).unwrap_or_else(|_| panic!("RULE_RESPONSE_JSON"));
    (parts.status, parts.headers, value)
}

/// Mở pool của fixture bằng transient principal, giữ secret ngoài argv và stdout.
async fn fixture_connection(input: &mut impl BufRead) -> (FixtureInput, PgPool) {
    let mut line = String::new();
    input
        .read_line(&mut line)
        .unwrap_or_else(|_| panic!("RULE_TEST_STDIN"));
    let mut fixture: FixtureInput =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("RULE_TEST_INPUT"));
    let password = SecretString::new(std::mem::take(&mut fixture.password));
    let pool = PgPoolOptions::new()
        .max_connections(if fixture.publication_socket { 4 } else { 2 })
        .connect_with(
            PgConnectOptions::new()
                .host("127.0.0.1")
                .port(fixture.port)
                .username("iot_repository_probe")
                .password(password.expose())
                .database("iot_platform_lab")
                .ssl_mode(PgSslMode::Disable),
        )
        .await
        .unwrap_or_else(|_| panic!("RULE_TEST_RUNTIME_CONNECT"));
    drop(password);
    (fixture, pool)
}

/// Kiểm owner/tenant, con trỏ độc lập, phiên bản aggregate và cursor sau khi mất membership.
#[tokio::test]
#[ignore = "requires an owned PostgreSQL 0035 HTTP fixture"]
async fn rule_draft_owner_reads_and_cursor_reauthorization() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    // Chứng minh đầu đọc dùng role hạn chế và không có quyền SELECT cả bảng hay UPDATE định nghĩa.
    assert!(
        sqlx::query_scalar::<_, bool>(
            "SELECT current_user='iot_repository_probe'
          AND has_column_privilege('rules','owner_user_id','SELECT')
          AND NOT has_table_privilege('rules','SELECT')
          AND NOT has_column_privilege('rule_versions','content_digest','SELECT')
          AND NOT has_column_privilege('rules','revision','UPDATE')"
        )
        .fetch_one(&pool)
        .await
        .unwrap_or(false),
        "RULE_TEST_ACL"
    );
    let state = HttpState::new(pool.clone(), [31; 32], "https://rule-fixture.invalid")
        .await
        .unwrap_or_else(|_| panic!("RULE_TEST_HTTP_STATE"));
    let router = integrated_lab_router(state);
    let path = format!("/api/v1/rules/{}/draft", id(701));
    let (_, _, list) = get(&router, &fixture.owner, 101, "/api/v1/rules?limit=1").await;
    let cursor = list["nextCursor"]
        .as_str()
        .unwrap_or_else(|| panic!("RULE_TEST_CURSOR"));
    let continuation = format!("/api/v1/rules?limit=1&cursor={cursor}");
    let (status, headers, body) = get(&router, &fixture.owner, 101, &path).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::ETAG], "\"9\"");
    assert_eq!(headers[header::CACHE_CONTROL], "private, no-store");
    assert_eq!(body["id"], id(701));
    assert_eq!(body["ownerId"], id(3));
    assert_eq!(body["revision"], 9);
    assert_eq!(body["draftRevision"], 4);
    assert_eq!(body["publishedVersionId"], id(802));
    assert_eq!(body["activeVersionId"], id(801));
    assert_eq!(body["nextRunAt"], "2099-01-01T09:00:00Z");
    assert_eq!(body["trigger"], json!({"type":"MANUAL"}));
    assert_eq!(body["conditions"], json!({"op":"AND","children":[]}));
    assert_eq!(
        body["actions"],
        json!([
            {"type":"WAIT","id":id(900),"seconds":5}, {"type":"NOTIFY","id":id(901),"message":"Synthetic message"}
        ])
    );
    assert_eq!(body["policy"]["executionDeadlineSeconds"], 900);
    let (status, _, archived) = get(
        &router,
        &fixture.owner,
        101,
        &format!("/api/v1/rules/{}/draft", id(702)),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(archived["status"], "ARCHIVED");
    assert!(archived["nextRunAt"].is_null());
    for (token, workspace) in [(&fixture.admin, 101), (&fixture.foreign, 102)] {
        let (status, _, body) = get(&router, token, workspace, &path).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body["error"]["code"], "RULE_NOT_FOUND");
        let (status, _, body) = get(&router, token, workspace, "/api/v1/rules").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["items"], json!([]));
    }
    assert!(list["items"][0].get("actions").is_none());
    let (_, _, next) = get(&router, &fixture.owner, 101, &continuation).await;
    assert_ne!(next["items"][0]["id"], list["items"][0]["id"]);
    assert!(next["nextCursor"].is_null());
    let (status, _, denied) = get(&router, &fixture.admin, 101, &continuation).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(denied["error"]["code"], "CURSOR_INVALID");

    // Runner thực hiện revoke bằng migrator sau khi trang đầu đã trả; runtime vẫn chỉ có quyền đọc.
    println!("RULE_FIXTURE_REVOKE_OWNER");
    std::io::stdout()
        .flush()
        .unwrap_or_else(|_| panic!("RULE_FIXTURE_FLUSH"));
    let mut line = String::new();
    input
        .read_line(&mut line)
        .unwrap_or_else(|_| panic!("RULE_FIXTURE_REVOKE_ACK"));
    assert_eq!(line.trim(), "OK");
    let (status, _, body) = get(&router, &fixture.owner, 101, &continuation).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_ne!(body["error"]["code"], "CURSOR_INVALID");
    pool.close().await;
    println!("RULE_DRAFT_READS_PASS");
}

/// Dừng test ở ranh giới cần SQL migrator riêng và nhận ACK không chứa credential.
fn stage(input: &mut impl BufRead, marker: &str) {
    println!("{marker}");
    std::io::stdout()
        .flush()
        .unwrap_or_else(|_| panic!("RULE_FIXTURE_FLUSH"));
    let mut line = String::new();
    input
        .read_line(&mut line)
        .unwrap_or_else(|_| panic!("RULE_FIXTURE_STAGE"));
    assert_eq!(line.trim(), "OK");
}

/// Chạy socket thật dưới hai composition để kiểm opt-in mà không mở route production.
#[tokio::test]
#[ignore = "requires the owned 0035 RULE realtime fixture"]
async fn rule_realtime_owner_projection_round_trip() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    round_trip(&fixture, &pool, &mut input).await;
    pool.close().await;
    println!("RULE_WS_PASS");
}

/// Kiểm read FEAT039 qua current Admin, không dùng trạng thái UNKNOWN như bằng chứng broker.
#[tokio::test]
#[ignore = "requires an owned PostgreSQL FEAT039 ledger fixture"]
async fn device_archive_ledger_facts_are_current_admin_scoped() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    let crypto = CryptoService::new(PasswordService::default(), [32; 32])
        .await
        .unwrap();
    let service = IdentityService::new(PgIdentityStore::new(pool.clone()), crypto);
    let admin = SessionProof {
        token_digest: Sha256::digest(&fixture.admin).into(),
        expected_context: None,
    };
    let owner = SessionProof {
        token_digest: Sha256::digest(&fixture.owner).into(),
        expected_context: None,
    };
    let ws: Uuid = id(101).parse().unwrap();
    let device: Uuid = id(301).parse().unwrap();
    let first = service
        .read_archive_ledger_facts(&admin, ws, device)
        .await
        .unwrap();
    assert!(first.unsettled_command && first.unsettled_operation);
    assert!(!first.unsettled_ota);
    assert_eq!(first.revision, 1);
    assert!(matches!(
        service.read_archive_ledger_facts(&owner, ws, device).await,
        Err(ApplicationError::Forbidden)
    ));
    assert!(matches!(
        service
            .read_archive_ledger_facts(&admin, ws, id(323).parse().unwrap())
            .await,
        Err(ApplicationError::ResourceNotFound)
    ));
    stage(&mut input, "RULE_ARCHIVE_RESOLVE_COMMAND");
    let second = service
        .read_archive_ledger_facts(&admin, ws, device)
        .await
        .unwrap();
    assert!(!second.unsettled_command && second.unsettled_operation);
    assert!(second.unsettled_ota);
    assert_eq!(first.lifecycle, second.lifecycle);
    assert_eq!(first.revision, second.revision);
    pool.close().await;
    println!("RULE_ARCHIVE_READ_PASS");
}

/// Đọc audit 040 của hai mutation 023 đã commit, kiểm scope và cutoff/keyset bằng PostgreSQL thật.
async fn verify_filtered_draft_audit(
    pool: &PgPool,
    fixture: &FixtureInput,
    input: &mut impl BufRead,
) {
    let crypto = CryptoService::new(PasswordService::default(), [32; 32])
        .await
        .unwrap();
    let service = IdentityService::new(PgIdentityStore::new(pool.clone()), crypto);
    let admin = SessionProof {
        token_digest: Sha256::digest(&fixture.admin).into(),
        expected_context: None,
    };
    let owner = SessionProof {
        token_digest: Sha256::digest(&fixture.owner).into(),
        expected_context: None,
    };
    let ws: Uuid = id(101).parse().unwrap();
    let filters = AuditFilters {
        actor_id: Some(id(3).parse().unwrap()),
        action: Some("RULE_DRAFT_CHANGED"),
        resource_type: Some("RULE"),
        resource_id: Some(id(701).parse().unwrap()),
        correlation_id: None,
    };
    let (closed, first) = service
        .list_audit_filtered(
            &admin,
            ws,
            AuditRange {
                from: None,
                to: None,
            },
            filters,
            None,
            1,
        )
        .await
        .unwrap();
    assert_eq!(first.len(), 1);
    let cursor = AuditCursor {
        created_at: first[0].created_at,
        audit_event_id: first[0].audit_event_id,
    };
    let (_, next) = service
        .list_audit_filtered(
            &admin,
            ws,
            AuditRange {
                from: Some(closed.from),
                to: Some(closed.to),
            },
            filters,
            Some(&cursor),
            10,
        )
        .await
        .unwrap();
    assert_eq!(next.len(), 1);
    assert_ne!(next[0].audit_event_id, first[0].audit_event_id);
    let (_, before) = service
        .list_audit_filtered(
            &admin,
            ws,
            AuditRange {
                from: Some(closed.from),
                to: Some(first[0].created_at),
            },
            filters,
            None,
            10,
        )
        .await
        .unwrap();
    assert!(
        before
            .iter()
            .all(|row| row.created_at < first[0].created_at)
    );
    let correlation = sqlx::query_scalar::<_, Uuid>(
        "SELECT correlation_id FROM audit_events WHERE workspace_id=$1 AND audit_event_id=$2",
    )
    .bind(ws)
    .bind(first[0].audit_event_id)
    .fetch_one(pool)
    .await
    .unwrap();
    let (_, correlated) = service
        .list_audit_filtered(
            &admin,
            ws,
            AuditRange {
                from: None,
                to: None,
            },
            AuditFilters {
                correlation_id: Some(correlation),
                ..filters
            },
            None,
            10,
        )
        .await
        .unwrap();
    assert_eq!(correlated.len(), 1);
    assert_eq!(correlated[0].audit_event_id, first[0].audit_event_id);
    assert!(matches!(
        service
            .list_audit_filtered(
                &owner,
                ws,
                AuditRange {
                    from: None,
                    to: None
                },
                filters,
                None,
                10
            )
            .await,
        Err(ApplicationError::Forbidden)
    ));

    let key = [93; 32];
    let request = |filters| AuditPageRequest {
        range: AuditRange {
            from: None,
            to: None,
        },
        filters,
        limit: 1,
    };
    let page = service
        .list_audit_page(&admin, ws, request(filters), |_, _, _| Ok(None))
        .await
        .unwrap();
    assert_eq!(page.entries.len(), 1);
    let continuation = page.next.as_ref().unwrap();
    let window = continuation.window;
    let token =
        audit_cursor::encode(&key, &page.scope, page.checked_at, filters, continuation).unwrap();
    let decode = |scope: &iot_domain::workspace::WorkspaceAdmission, now, filters| {
        let verified = audit_cursor::decode(&key, &token, scope, now, filters)?;
        assert_eq!(verified.window, window);
        Ok(Some(verified))
    };
    let resumed = service
        .list_audit_page(&admin, ws, request(filters), decode)
        .await
        .unwrap();
    assert_eq!(resumed.entries.len(), 1);
    assert_ne!(
        resumed.entries[0].audit_event_id,
        page.entries[0].audit_event_id
    );
    assert!(resumed.next.is_none());
    let changed = AuditFilters {
        action: Some("RULE_DRAFT_CREATED"),
        ..filters
    };
    assert!(matches!(
        service
            .list_audit_page(&admin, ws, request(changed), decode)
            .await,
        Err(AuditPageError::InvalidCursor)
    ));
    let changed_window = AuditPageRequest {
        range: AuditRange {
            from: None,
            to: Some(window.to - chrono::TimeDelta::seconds(1)),
        },
        ..request(filters)
    };
    assert!(matches!(
        service
            .list_audit_page(&admin, ws, changed_window, decode)
            .await,
        Err(AuditPageError::InvalidCursor)
    ));
    assert!(
        audit_cursor::decode(
            &key,
            &format!("{token}x"),
            &page.scope,
            page.checked_at,
            filters
        )
        .is_err()
    );
    assert!(
        audit_cursor::decode(
            &key,
            &token,
            &page.scope,
            page.checked_at + chrono::TimeDelta::hours(1),
            filters
        )
        .is_err()
    );
    let global = AuditFilters {
        action: Some("AUDIT_GLOBAL_PROVENANCE_PROBE"),
        ..AuditFilters::default()
    };
    assert!(
        service
            .list_audit_page(&admin, ws, request(global), |_, _, _| Ok(None))
            .await
            .unwrap()
            .entries
            .is_empty()
    );

    stage(input, "RULE_AUDIT_REVOKE_ADMIN");
    let denied = service
        .list_audit_page(&admin, ws, request(filters), |_, _, _| {
            panic!("REVOKED_AUDIT_CURSOR_DECODED")
        })
        .await;
    assert!(matches!(
        denied,
        Err(AuditPageError::Application(
            ApplicationError::SessionRevoked
        ))
    ));
    println!("RULE_AUDIT_FILTERS_PASS");
}

/// Kiểm publish-preflight 030 dùng lock/validation 023 thật, không tiến revision hoặc con trỏ đã lưu.
async fn verify_publication_check(pool: &PgPool, fixture: &FixtureInput) {
    let service = RuleDraftService::new(PgIdentityStore::new(pool.clone()));
    let owner = SessionProof {
        token_digest: Sha256::digest(&fixture.owner).into(),
        expected_context: None,
    };
    let admin = SessionProof {
        token_digest: Sha256::digest(&fixture.admin).into(),
        expected_context: None,
    };
    let ws: Uuid = id(101).parse().unwrap();
    let rule: Uuid = id(701).parse().unwrap();
    assert!(matches!(
        service.check_publication(&admin, ws, rule, 9, false).await,
        Err(RuleWriteError::Application(
            ApplicationError::ResourceNotFound
        ))
    ));
    assert!(matches!(
        service.check_publication(&owner, ws, rule, 4, false).await,
        Err(RuleWriteError::VersionConflict(9))
    ));
    let checked = service
        .check_publication(&owner, ws, rule, 9, false)
        .await
        .unwrap();
    assert_eq!(checked.source_draft_revision, 4);
    assert_eq!(checked.next_aggregate_revision, 10);
    assert_eq!(checked.pointers.active, Some(id(801).parse().unwrap()));
    assert_eq!(checked.runtime_change, RuleRuntimeChange::None);
    let persisted = service.detail(&owner, ws, rule).await.unwrap().summary;
    assert_eq!((persisted.revision, persisted.draft_revision), (9, 4));
    assert_eq!(
        persisted.published_version_id,
        Some(id(802).parse().unwrap())
    );
    assert_eq!(persisted.active_version_id, Some(id(801).parse().unwrap()));
    println!("RULE_PUBLICATION_CHECK_PASS");
}

/// Kiểm HTTP publication dưới ACL disposable, gồm race và rollback khi ghi effects lỗi.
#[tokio::test]
#[ignore = "requires an owned PostgreSQL publication fixture"]
async fn rule_inactive_publication_is_immutable_and_atomic() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    let state = HttpState::new(pool.clone(), [31; 32], "https://rule-fixture.invalid")
        .await
        .unwrap();
    let path = format!("/api/v1/rules/{}/publish", id(701));
    // Fallback xác thực session trước khi trả 404 cho route chưa mount.
    let (status, _, body) = call(
        &integrated_lab_router(state.clone()),
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(json!({"activate":false})),
        Some("\"9\""),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(body["error"]["code"], "RESOURCE_NOT_FOUND");
    let preview_router = integrated_lab_rule_dry_run_router(
        state.clone(),
        DryRunBudget::new(std::time::Duration::from_secs(5), 1).unwrap(),
    );
    let router = integrated_lab_rule_publication_router(state);
    let publish = |token, workspace, revision| {
        call(
            &router,
            token,
            workspace,
            &path,
            Method::POST,
            Some(json!({"activate":false})),
            revision,
        )
    };
    for (token, workspace) in [(&fixture.admin, 101), (&fixture.foreign, 102)] {
        let (status, _, body) = publish(token, workspace, None).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body["error"]["code"], "RULE_NOT_FOUND");
    }
    let (status, _, body) = publish(&fixture.owner, 101, None).await;
    assert_eq!(status, StatusCode::PRECONDITION_REQUIRED);
    assert_eq!(body["error"]["code"], "PRECONDITION_REQUIRED");
    let (status, _, old) = call(
        &router,
        &fixture.owner,
        101,
        &format!("/api/v1/rules/{}/draft", id(701)),
        Method::GET,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(old["nextRunAt"], "2099-01-01T09:00:00Z");
    stage(&mut input, "RULE_PUBLISH_SCHEDULE_BEFORE");
    let store = PgIdentityStore::new(pool.clone());
    let crypto = CryptoService::new(PasswordService::default(), [31; 32])
        .await
        .unwrap();
    let preferences = IdentityService::new(store, crypto);
    let owner = SessionProof {
        token_digest: Sha256::digest(&fixture.owner).into(),
        expected_context: None,
    };
    let profile = preferences.get_preferences(&owner).await.unwrap();
    let timezone = DisplayTimezone::new("Asia/Ho_Chi_Minh").unwrap();
    let changed = preferences
        .update_preferences(&owner, &timezone, profile.revision, Uuid::new_v4())
        .await
        .unwrap();
    assert_eq!(changed.revision, profile.revision + 1);
    stage(&mut input, "RULE_PUBLISH_SCHEDULE_AFTER");
    let (status, _, refreshed) = call(
        &router,
        &fixture.owner,
        101,
        &format!("/api/v1/rules/{}/draft", id(701)),
        Method::GET,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(refreshed["nextRunAt"], old["nextRunAt"]);
    let (a, b) = tokio::join!(
        publish(&fixture.owner, 101, Some("\"9\"")),
        publish(&fixture.owner, 101, Some("\"9\""))
    );
    let ((_, headers, winner), (_, _, conflict)) = match (a.0, b.0) {
        (StatusCode::OK, StatusCode::PRECONDITION_FAILED) => (a, b),
        (StatusCode::PRECONDITION_FAILED, StatusCode::OK) => (b, a),
        (left, right) => panic!("publication race: {left:?} / {right:?}"),
    };
    assert_eq!(conflict["error"]["code"], "VERSION_CONFLICT");
    assert_eq!(headers[header::ETAG], "\"10\"");
    assert_eq!(headers[header::CACHE_CONTROL], "private, no-store");
    assert_eq!(winner["revision"], 10);
    assert_eq!(winner["draftRevision"], 4);
    assert_eq!(winner["status"], "ENABLED");
    assert_eq!(winner["activeVersionId"], old["activeVersionId"]);
    assert_eq!(winner["nextRunAt"], old["nextRunAt"]);
    assert_ne!(winner["publishedVersionId"], old["publishedVersionId"]);
    assert_eq!(
        publish(&fixture.owner, 101, Some("\"9\"")).await.0,
        StatusCode::PRECONDITION_FAILED
    );
    let vectors: Value = serde_json::from_str(include_str!(
        "../../contracts/fixtures/rule/version-content.v1.json"
    ))
    .unwrap();
    for vector in vectors.as_array().unwrap() {
        let canonical: Value = serde_json::from_str(vector["canonical"].as_str().unwrap()).unwrap();
        let mut draft = canonical[1].clone();
        let manual = draft["trigger"]["type"] == "MANUAL";
        if draft["trigger"]["type"] == "THRESHOLD" {
            draft["trigger"]["clearValue"] = json!(30);
            draft["trigger"]["value"] = json!(32);
        }
        let (status, _, created) = call(
            &router,
            &fixture.owner,
            101,
            "/api/v1/rules",
            Method::POST,
            Some(draft.clone()),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::CREATED, "{created:?}");
        let new_rule = created["id"].as_str().unwrap();
        let (status, _, saved) = call(
            &router,
            &fixture.owner,
            101,
            &format!("/api/v1/rules/{new_rule}/publish"),
            Method::POST,
            Some(json!({"activate":false})),
            Some("\"1\""),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(saved["revision"], 2);
        assert_eq!(saved["draftRevision"], 1);
        assert_eq!(saved["status"], "DISABLED");
        assert!(saved["activeVersionId"].is_null() && saved["nextRunAt"].is_null());
        stage(&mut input, "RULE_PREVIEW_BEFORE");
        if manual {
            verify_dry_run(
                &preview_router,
                &fixture,
                new_rule,
                &saved["publishedVersionId"],
                draft,
            )
            .await;
        } else {
            let path = format!("/api/v1/rules/{new_rule}/dry-run");
            let (status, headers, preview) = call(
                &preview_router,
                &fixture.owner,
                101,
                &path,
                Method::POST,
                Some(json!({"versionId":saved["publishedVersionId"],"liveSnapshot":true})),
                None,
            )
            .await;
            assert_eq!(status, StatusCode::OK, "{preview:?}");
            assert_eq!(headers[header::CACHE_CONTROL], "no-store");
            assert_eq!(preview["triggerTrace"]["type"], "THRESHOLD");
            assert_eq!(preview["triggerTrace"]["outcome"], "UNKNOWN");
            assert_eq!(preview["input"]["pointRefs"], json!([]));
            assert_eq!(preview["actionTimeline"], json!([]));
        }
        stage(&mut input, "RULE_PREVIEW_AFTER");
    }

    stage(&mut input, "RULE_PUBLISH_DENY_AUDIT");
    let (status, _, body) = publish(&fixture.owner, 101, Some("\"10\"")).await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(body["error"]["code"], "AUDIT_UNAVAILABLE");
    stage(&mut input, "RULE_PUBLISH_DENY_OUTBOX");
    assert_eq!(
        publish(&fixture.owner, 101, Some("\"10\"")).await.0,
        StatusCode::SERVICE_UNAVAILABLE
    );
    stage(&mut input, "RULE_PUBLISH_REVOKE");
    assert!(
        !publish(&fixture.owner, 101, Some("\"10\""))
            .await
            .0
            .is_success()
    );
    println!("RULE_PUBLISH_PASS");
}

/// Kiểm preview từ cùng Rule provider và role test, gồm quyền, CAS và timeline WAIT thuần.
async fn verify_dry_run(
    router: &Router,
    fixture: &FixtureInput,
    rule: &str,
    version: &Value,
    mut draft: Value,
) {
    let path = format!("/api/v1/rules/{rule}/dry-run");
    let published =
        json!({"versionId":version,"liveSnapshot":true,"simulatedClock":"2026-01-01T00:00:00Z"});
    for token in [&fixture.admin, &fixture.owner] {
        let workspace = if token == &fixture.admin { 101 } else { 102 };
        let (status, headers, response) = call(
            router,
            token,
            workspace,
            &path,
            Method::POST,
            Some(published.clone()),
            None,
        )
        .await;
        assert!(
            matches!(status, StatusCode::FORBIDDEN | StatusCode::NOT_FOUND),
            "{response:?}"
        );
        assert_eq!(headers[header::CACHE_CONTROL], "no-store");
    }
    let (status, headers, result) = call(
        router,
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(published),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{result:?}");
    assert_eq!(headers[header::CACHE_CONTROL], "no-store");
    assert_eq!(result["simulation"], true);
    assert_eq!(result["triggerTrace"]["outcome"], "ELIGIBLE");
    assert_eq!(
        result["actionTimeline"][0]["predictedOutcome"],
        "WOULD_ADMIT"
    );
    assert_eq!(result["input"]["pointRefs"], json!([]));
    draft["actions"][0] =
        json!({"type":"WAIT","id":"00000000-0000-4000-8000-000000000001","seconds":5});
    let submitted = json!({"draft":draft,"samples":[],"simulatedClock":"2026-01-01T00:00:00Z"});
    let (status, _, projected) = call(
        router,
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(submitted.clone()),
        Some("\"2\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{projected:?}");
    assert_eq!(
        projected["actionTimeline"][0]["predictedOutcome"],
        "WOULD_WAIT"
    );
    assert_eq!(
        projected["actionTimeline"][0]["waitUntil"],
        "2026-01-01T00:00:05Z"
    );
    let (status, _, required) = call(
        router,
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(submitted.clone()),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::PRECONDITION_REQUIRED);
    assert_eq!(required["error"]["code"], "PRECONDITION_REQUIRED");
    let (status, _, stale) = call(
        router,
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(submitted),
        Some("\"1\""),
    )
    .await;
    assert_eq!(status, StatusCode::PRECONDITION_FAILED);
    assert_eq!(stale["error"]["details"]["currentRevision"], 2);
    let (status, headers, huge) = call(
        router,
        &fixture.owner,
        101,
        &path,
        Method::POST,
        Some(json!({"versionId":version,"samples":vec![json!({});1001]})),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(huge["error"]["code"], "SIMULATION_INPUT_INVALID");
    assert_eq!(headers[header::CACHE_CONTROL], "no-store");
}

/// Kiểm archive yêu cầu disable trước, dùng owner CAS và trả đúng hai con trỏ version.
#[tokio::test]
#[ignore = "requires the owned rule lifecycle PostgreSQL fixture"]
async fn rule_lifecycle_cas_cancels_wait_without_removing_history() {
    let (fixture, pool) = fixture_connection(&mut std::io::stdin().lock()).await;
    let state = HttpState::new(pool, [31; 32], "https://rule-fixture.invalid")
        .await
        .expect("lifecycle fixture state");
    let router = integrated_lab_rule_lifecycle_router(state);
    let disable = format!("/api/v1/rules/{}/disable", id(701));
    let archive = format!("/api/v1/rules/{}/archive", id(701));

    let (status, _, _) = call(
        &router,
        &fixture.admin,
        101,
        &disable,
        Method::POST,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, _, _) = call(
        &router,
        &fixture.owner,
        101,
        &disable,
        Method::POST,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::PRECONDITION_REQUIRED);
    let (status, _, body) = call(
        &router,
        &fixture.owner,
        101,
        &disable,
        Method::POST,
        None,
        Some("\"8\""),
    )
    .await;
    assert_eq!(status, StatusCode::PRECONDITION_FAILED);
    assert_eq!(body["error"]["details"]["currentRevision"], 9);
    let (status, _, body) = call(
        &router,
        &fixture.owner,
        101,
        &archive,
        Method::POST,
        Some(json!({})),
        Some("\"9\""),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(body["error"]["code"], "RULE_STATE_CONFLICT");

    let (status, headers, body) = call(
        &router,
        &fixture.owner,
        101,
        &disable,
        Method::POST,
        None,
        Some("\"9\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body:?}");
    assert_eq!(headers[header::ETAG], "\"10\"");
    assert_eq!(body["status"], "DISABLED");
    assert_eq!(body["publishedVersionId"], json!(id(802)));
    assert!(body["activeVersionId"].is_null() && body["nextRunAt"].is_null());

    let (status, headers, body) = call(
        &router,
        &fixture.owner,
        101,
        &archive,
        Method::POST,
        Some(json!({})),
        Some("\"10\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body:?}");
    assert_eq!(headers[header::ETAG], "\"11\"");
    assert_eq!(body["status"], "ARCHIVED");
    assert_eq!(body["publishedVersionId"], json!(id(802)));
    assert_eq!(body["draftRevision"], 4);
}

/**
 * Kiểm đường 2B từ HTTP qua WAIT và NOTIFY có restart, đọc lịch sử và inbox theo tenant.
 * Side effects: chỉ ghi vào PostgreSQL synthetic do launcher sở hữu.
 */
#[tokio::test]
#[ignore = "requires the owned Batch 2B PostgreSQL fixture"]
async fn batch2b_run_wait_notify_and_private_mutations() {
    use iot_platform_backend::postgres::WaitProgress;
    use rule_realtime_socket::{response, serve, socket, subscribe};

    let (fixture, pool) = fixture_connection(&mut std::io::stdin().lock()).await;
    let workspace = Uuid::parse_str(&id(101)).unwrap();
    let state = HttpState::new(pool.clone(), [31; 32], "http://localhost:5173")
        .await
        .expect("batch2b fixture state")
        .with_batch2b_realtime_projection()
        .await
        .expect("batch2b projection");
    let router = integrated_lab_batch2b_router(state);
    // Phiên độc lập cùng recipient nhận mục mới qua feed trước khi biết ID Notification.
    let (address, server) = serve(&router).await;
    let observer = fixture.observer.as_deref().expect("recipient observer");
    let mut feed = socket(&router, address, observer, 101).await;
    let feed_resource = json!({"resourceType":"NOTIFICATION_FEED","resourceId":id(3)});
    assert_eq!(
        subscribe(&mut feed, json!([feed_resource])).await["type"],
        "subscribe.ack"
    );
    let run = format!("/api/v1/rules/{}/run", id(701));
    // Kiểm hai HTTP receipt đồng thời dùng cùng idempotency key qua đúng router.
    let original_key = "batch2b-fixture-key-v1";
    let (first, replay) = tokio::join!(
        batch2b_run(&router, &fixture.owner, &run, original_key, json!({})),
        batch2b_run(&router, &fixture.owner, &run, original_key, json!({}))
    );
    assert_eq!(first.0, StatusCode::ACCEPTED, "{:?}", first.1);
    assert_eq!(first, replay);
    assert_eq!(first.1["status"], "ADMITTED");
    assert_eq!(first.1["versionId"], id(803));
    assert_eq!(
        batch2b_run(
            &router,
            &fixture.owner,
            &run,
            original_key,
            json!({"versionId":id(801)})
        )
        .await
        .0,
        StatusCode::CONFLICT
    );
    let execution = first.1["executionId"].as_str().unwrap();
    let detail = format!("/api/v1/executions/{execution}");
    assert_eq!(
        get(&router, &fixture.admin, 101, &detail).await.0,
        StatusCode::NOT_FOUND
    );

    let worker = PgIdentityStore::new(pool.clone());
    assert_eq!(
        worker.advance_rule_local_action(workspace).await.unwrap(),
        WaitProgress::Entered
    );
    let (_, _, waiting) = get(&router, &fixture.owner, 101, &detail).await;
    assert_eq!(waiting["status"], "WAITING", "{waiting:?}");
    let due_at = waiting["actionTimeline"][0]["dueAt"].clone();
    assert!(due_at.is_string());
    drop(worker);
    let restarted = PgIdentityStore::new(pool);
    assert_eq!(
        restarted
            .advance_rule_local_action(workspace)
            .await
            .unwrap(),
        WaitProgress::Idle
    );
    // Các intent khác nhau khi WAIT giữ slot không tạo job hay rate admission mới.
    for sequence in 0..20 {
        let key = format!("batch2b-distinct-intent-{sequence:02}");
        let (status, skipped) = batch2b_run(&router, &fixture.owner, &run, &key, json!({})).await;
        assert_eq!(status, StatusCode::ACCEPTED, "{skipped:?}");
        assert_eq!(
            skipped,
            json!({"status":"SKIPPED","reasonCode":"SKIPPED_BUSY"})
        );
    }
    tokio::time::sleep(std::time::Duration::from_secs(5)).await;
    let (a, b) = tokio::join!(
        restarted.advance_rule_local_action(workspace),
        restarted.advance_rule_local_action(workspace)
    );
    assert_eq!(
        [a.unwrap(), b.unwrap()]
            .into_iter()
            .filter(|step| *step == WaitProgress::Advanced)
            .count(),
        1
    );
    restarted
        .advance_rule_local_action(workspace)
        .await
        .unwrap();
    let (_, _, finished) = get(&router, &fixture.owner, 101, &detail).await;
    assert_eq!(finished["status"], "SUCCEEDED", "{finished:?}");
    assert_eq!(finished["actionTimeline"][0]["dueAt"], due_at);
    assert_eq!(finished["actionTimeline"][1]["type"], "NOTIFY");

    // 20 quyết định busy mới hơn execution gốc, nên cursor phải giữ execution đã hoàn tất ở trang sau.
    let history = format!("/api/v1/rules/{}/executions?limit=20", id(701));
    let (status, _, page) = get(&router, &fixture.owner, 101, &history).await;
    assert_eq!(status, StatusCode::OK, "{page:?}");
    let skips = page["items"].as_array().expect("history items");
    assert_eq!(skips.len(), 20);
    assert!(skips.iter().all(|item| item["status"] == "SKIPPED"));
    let cursor = page["nextCursor"].as_str().expect("history cursor");
    let next_page = format!("{history}&cursor={cursor}");
    let (status, _, page) = get(&router, &fixture.owner, 101, &next_page).await;
    assert_eq!(status, StatusCode::OK, "{page:?}");
    let final_page = page["items"].as_array().expect("history items");
    assert_eq!(final_page.len(), 1);
    assert_eq!(final_page[0]["executionId"], execution);
    assert_eq!(final_page[0]["status"], "SUCCEEDED");
    assert!(page["nextCursor"].is_null());

    let (_, _, inbox) = get(&router, &fixture.owner, 101, "/api/v1/notifications").await;
    let items = inbox["items"].as_array().expect("inbox items");
    assert_eq!(items.len(), 1, "{inbox:?}");
    let notice = &items[0];
    let created = response(&mut feed).await;
    assert_eq!(created["type"], "notification.created");
    assert_eq!(created["resourceId"], notice["notificationId"]);
    let event_id = notice["eventId"].as_str().unwrap();
    let read = format!(
        "/api/v1/notifications/{}/read",
        notice["notificationId"].as_str().unwrap()
    );
    let ack = format!("/api/v1/events/{event_id}/ack");
    let resolve = format!("/api/v1/events/{event_id}/resolve");
    assert_eq!(
        call(
            &router,
            &fixture.admin,
            101,
            &read,
            Method::POST,
            None,
            None
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );
    let (status, _, read_back) = call(
        &router,
        &fixture.owner,
        101,
        &read,
        Method::POST,
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{read_back:?}");
    assert!(read_back["readAt"].is_string());
    let updated = response(&mut feed).await;
    assert_eq!(updated["type"], "notification.updated");
    assert_eq!(updated["resourceId"], notice["notificationId"]);
    let (status, _, event) = get(
        &router,
        observer,
        101,
        &format!("/api/v1/events/{event_id}"),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{event:?}");
    assert_eq!(event["state"], "OPEN");
    // Event và Inbox dùng quyền riêng, nên đăng ký Event sau khi xác nhận mark-read giữ OPEN.
    let event_resource = json!({"resourceType":"EVENT","resourceId":event_id});
    assert_eq!(
        subscribe(&mut feed, json!([event_resource])).await["type"],
        "subscribe.ack"
    );
    let (status, _, acknowledged) =
        call(&router, &fixture.owner, 101, &ack, Method::POST, None, None).await;
    assert_eq!(status, StatusCode::OK, "{acknowledged:?}");
    assert_eq!(acknowledged["state"], "ACKNOWLEDGED");
    let frame = response(&mut feed).await;
    assert_eq!(frame["type"], "event.updated");
    assert_eq!(frame["resourceId"], event_id);
    assert_eq!(frame["data"]["state"], "ACKNOWLEDGED");
    let (status, _, resolved) = call(
        &router,
        &fixture.owner,
        101,
        &resolve,
        Method::POST,
        Some(json!({"reason": "Fixture confirmed"})),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{resolved:?}");
    assert_eq!(resolved["state"], "RESOLVED");
    let frame = response(&mut feed).await;
    assert_eq!(frame["type"], "event.updated");
    assert_eq!(frame["resourceId"], event_id);
    assert_eq!(frame["data"]["state"], "RESOLVED");
    let (_, _, repeated) = call(
        &router,
        &fixture.owner,
        101,
        &resolve,
        Method::POST,
        Some(json!({"reason": "Different retry"})),
        None,
    )
    .await;
    assert_eq!(repeated["resolutionReason"], "Fixture confirmed");
    assert_eq!(repeated["revision"], resolved["revision"]);
    assert_eq!(repeated["idempotent"], true);
    drop(feed);
    server.abort();
    assert!(server.await.unwrap_err().is_cancelled());
}

/// Gửi RunNow với key synthetic ổn định qua HTTP và trả đúng receipt đã decode.
async fn batch2b_run(
    router: &Router,
    token: &str,
    path: &str,
    key: &str,
    body: Value,
) -> (StatusCode, Value) {
    let request = Request::post(path)
        .header("x-workspace-id", id(101))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header("idempotency-key", key)
        .body(Body::from(body.to_string()))
        .unwrap();
    let response = router.clone().oneshot(request).await.unwrap();
    let (parts, body) = response.into_parts();
    let bytes = to_bytes(body, 65_536).await.unwrap();
    (parts.status, serde_json::from_slice(&bytes).unwrap())
}

/// Kiểm POST, CAS/no-op, audit và outbox không thể commit riêng, cùng quyền hiện hành.
#[tokio::test]
#[ignore = "requires an owned PostgreSQL 0035 write fixture"]
async fn rule_draft_writes_are_owner_cas_and_atomic() {
    let mut input = std::io::stdin().lock();
    let (fixture, pool) = fixture_connection(&mut input).await;
    verify_publication_check(&pool, &fixture).await;
    let state = HttpState::new(pool.clone(), [31; 32], "https://rule-fixture.invalid")
        .await
        .unwrap_or_else(|_| panic!("RULE_TEST_HTTP_STATE"));
    let router = integrated_lab_router(state);
    let collection = "/api/v1/rules";
    let existing = format!("{collection}/{}/draft", id(701));
    let archived = format!("{collection}/{}/draft", id(702));
    let draft = json!({"name":"  Synthetic draft  ","schemaVersion":1,"trigger":{"type":"MANUAL"},
        "conditions":{"op":"AND","children":[]},"actions":[{"id":id(911),"type":"NOTIFY","message":"{{rule.name}} ready"}],
        "policy":{"priority":"NORMAL","cooldownSeconds":60,"onFailure":"STOP","executionDeadlineSeconds":900}});
    let fake_key = format!("{}.{}", id(654), "A".repeat(43));
    let (status, _, denied) = call(
        &router,
        &fake_key,
        101,
        collection,
        Method::POST,
        Some(draft.clone()),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(denied["error"]["code"], "SCOPE_REQUIRED");
    let mut wrong_manual = draft.clone();
    wrong_manual["trigger"]["deviceId"] = json!(id(301));
    let (status, _, _) = call(
        &router,
        &fixture.owner,
        101,
        collection,
        Method::POST,
        Some(wrong_manual),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    let (status, headers, created) = call(
        &router,
        &fixture.owner,
        101,
        collection,
        Method::POST,
        Some(draft.clone()),
        None,
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CREATED,
        "{:?}",
        created["error"]["code"]
    );
    assert_eq!(headers[header::ETAG], "\"1\"");
    assert_eq!(created["name"], "Synthetic draft");
    assert_eq!(created["draftRevision"], 1);
    assert_eq!(created["status"], "DRAFT");
    assert!(created["publishedVersionId"].is_null() && created["activeVersionId"].is_null());
    let mut threshold = draft.clone();
    threshold["trigger"] = json!({"type":"THRESHOLD","deviceId":id(301),"stream":"temperature",
        "operator":"GT","value":32,"clearOperator":"LTE","clearValue":30,"holdSeconds":20});
    threshold["actions"] =
        json!([{"id":id(913),"type":"SET_VALUE","deviceId":id(301),"stream":"fan","value":true}]);
    let (status, _, bound) = call(
        &router,
        &fixture.owner,
        101,
        collection,
        Method::POST,
        Some(threshold.clone()),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "{:?}", bound["error"]["code"]);
    assert_eq!(bound["actions"], threshold["actions"]);
    threshold["trigger"]["clearOperator"] = json!("GTE");
    let (status, _, _) = call(
        &router,
        &fixture.owner,
        101,
        collection,
        Method::POST,
        Some(threshold),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    let mut schedule = draft;
    schedule["trigger"] = json!({"type":"SCHEDULE","mode":"ONCE","timezone":"UTC","localTime":"09:30","date":"2099-01-06"});
    let (status, _, scheduled) = call(
        &router,
        &fixture.owner,
        101,
        collection,
        Method::POST,
        Some(schedule),
        None,
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CREATED,
        "{:?}",
        scheduled["error"]["code"]
    );
    assert!(scheduled["nextRunAt"].is_null());
    let patch = Some(json!({"name":"Rule detail"}));
    let mut assertions = vec![
        (
            &fixture.owner,
            101,
            existing.as_str(),
            None,
            StatusCode::PRECONDITION_REQUIRED,
            "PRECONDITION_REQUIRED",
        ),
        (
            &fixture.owner,
            101,
            existing.as_str(),
            Some("W/\"9\""),
            StatusCode::BAD_REQUEST,
            "INVALID_IF_MATCH",
        ),
        (
            &fixture.owner,
            101,
            existing.as_str(),
            Some("\"4\""),
            StatusCode::PRECONDITION_FAILED,
            "VERSION_CONFLICT",
        ),
        (
            &fixture.admin,
            101,
            existing.as_str(),
            None,
            StatusCode::NOT_FOUND,
            "RULE_NOT_FOUND",
        ),
        (
            &fixture.foreign,
            102,
            existing.as_str(),
            Some("\"9\""),
            StatusCode::NOT_FOUND,
            "RULE_NOT_FOUND",
        ),
        (
            &fixture.owner,
            101,
            archived.as_str(),
            Some("\"7\""),
            StatusCode::CONFLICT,
            "RULE_STATE_CONFLICT",
        ),
    ];
    for (token, workspace, path, revision, expected, code) in assertions.drain(..) {
        let (status, _, value) = call(
            &router,
            token,
            workspace,
            path,
            Method::PATCH,
            patch.clone(),
            revision,
        )
        .await;
        assert_eq!(status, expected);
        assert_eq!(value["error"]["code"], code);
        if expected == StatusCode::PRECONDITION_FAILED {
            assert_eq!(value["error"]["details"]["currentRevision"], 9);
        }
    }
    let (status, headers, saved) = call(
        &router,
        &fixture.owner,
        101,
        &existing,
        Method::PATCH,
        patch.clone(),
        Some("\"9\""),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::ETAG], "\"10\"");
    assert_eq!(saved["draftRevision"], 5);
    assert_eq!(saved["activeVersionId"], id(801));
    assert_eq!(saved["publishedVersionId"], id(802));
    assert_eq!(saved["nextRunAt"], "2099-01-01T09:00:00Z");
    let (left, right) = tokio::join!(
        call(
            &router,
            &fixture.owner,
            101,
            &existing,
            Method::PATCH,
            Some(json!({"name":"Winner A"})),
            Some("\"10\"")
        ),
        call(
            &router,
            &fixture.owner,
            101,
            &existing,
            Method::PATCH,
            Some(json!({"name":"Winner B"})),
            Some("\"10\"")
        ),
    );
    assert!(
        [left.0, right.0].contains(&StatusCode::OK)
            && [left.0, right.0].contains(&StatusCode::PRECONDITION_FAILED)
    );
    let (status,_,invalid)=call(&router,&fixture.owner,101,&existing,Method::PATCH,
        Some(json!({"trigger":{"type":"CONNECTIVITY","deviceId":id(323),"transition":"ONLINE_TO_OFFLINE"}})),
        Some("\"11\"")).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(invalid["error"]["code"], "RULE_BINDING_INVALID");
    verify_filtered_draft_audit(&pool, &fixture, &mut input).await;
    stage(&mut input, "RULE_WRITE_DENY_AUDIT");
    let (status, _, failed) = call(
        &router,
        &fixture.owner,
        101,
        &existing,
        Method::PATCH,
        Some(json!({"name":"Audit fault"})),
        Some("\"11\""),
    )
    .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(failed["error"]["code"], "AUDIT_UNAVAILABLE");
    stage(&mut input, "RULE_WRITE_DENY_OUTBOX");
    let (status, _, _) = call(
        &router,
        &fixture.owner,
        101,
        &existing,
        Method::PATCH,
        Some(json!({"name":"Outbox fault"})),
        Some("\"11\""),
    )
    .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    stage(&mut input, "RULE_WRITE_REVOKE");
    let (status, _, _) = call(
        &router,
        &fixture.owner,
        101,
        &existing,
        Method::PATCH,
        patch,
        Some("\"11\""),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    pool.close().await;
    println!("RULE_DRAFT_WRITES_PASS");
}
