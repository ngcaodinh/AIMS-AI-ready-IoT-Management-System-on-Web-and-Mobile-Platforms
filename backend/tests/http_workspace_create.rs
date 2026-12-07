//! Kiểm tra provider tạo workspace thật qua HTTP và PostgreSQL disposable.

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode},
};
use chrono::DateTime;
use iot_platform_backend::{
    adapters::security::{CryptoService, PasswordService, generate_token},
    application::identity::IdentityService,
    domain::identity::SecretString,
    http::{HttpState, auth_router},
    postgres::{PgIdentityStore, connection::connect_local_probe},
};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{
    ConnectOptions, PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use std::{io::Read, time::Duration};
use tower::ServiceExt;
use uuid::Uuid;

type AuthService = IdentityService<PgIdentityStore, CryptoService>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TestConfig {
    database_port: u16,
    runtime_password: String,
    custodian_username: String,
    custodian_password: String,
    observer_username: String,
    observer_password: String,
    serve: Option<ServeConfig>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ServeConfig {
    port: u16,
    web_origin: String,
    password: String,
}

struct Actor {
    user_id: Uuid,
    auth_context_id: Uuid,
    token: SecretString,
}

struct Fixtures {
    actor_a: Actor,
    actor_b: Actor,
    actor_c: Actor,
    user_workspace_id: Uuid,
}

/// Mở pool riêng theo vai trò để custodian, API runtime và observer không dùng chung ACL.
async fn connect_pool(port: u16, username: &str, password: &str, max_connections: u32) -> PgPool {
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(port)
        .username(username)
        .password(password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("iot-workspace-create-verification")
        .disable_statement_logging();
    PgPoolOptions::new()
        .max_connections(max_connections)
        .acquire_timeout(Duration::from_secs(5))
        .connect_with(options)
        .await
        .expect("connect to the disposable workspace-create database")
}

/// Đối chiếu danh tính checkout mà không in password hoặc chuỗi kết nối.
async fn assert_pool_identity(pool: &PgPool, username: &str) {
    let identity: (String, String) =
        sqlx::query_as("SELECT current_user::text,current_database()::text")
            .fetch_one(pool)
            .await
            .expect("read database role identity");
    assert_eq!(identity.0, username);
    assert_eq!(identity.1, "iot_platform_lab");
}

fn new_actor(user_id: Uuid) -> Actor {
    let auth_context_id = Uuid::new_v4();
    let token = generate_token();
    Actor {
        user_id,
        auth_context_id,
        token,
    }
}

async fn insert_actor_session(
    transaction: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    identity: &AuthService,
    actor: &Actor,
    client_type: &str,
) {
    let proof = identity.session_proof(actor.token.expose(), Some(actor.auth_context_id));
    sqlx::query(
        "INSERT INTO sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
         VALUES($1,$2,$3,$4,false,$5,transaction_timestamp(),transaction_timestamp()+interval '24 hours')",
    )
    .bind(Uuid::new_v4())
    .bind(actor.user_id)
    .bind(proof.token_digest.as_slice())
    .bind(actor.auth_context_id)
    .bind(client_type)
    .execute(&mut **transaction)
    .await
    .expect("seed Web session as custodian");
}

/// Seed fixture chỉ bằng custodian; pool runtime chỉ xử lý request HTTP và observer chỉ đọc.
async fn seed(custodian: &PgPool, identity: &AuthService) -> Fixtures {
    let user_a = Uuid::new_v4();
    let user_b = Uuid::new_v4();
    let user_c = Uuid::new_v4();
    let actor_a = new_actor(user_a);
    let actor_b = new_actor(user_b);
    let actor_c = new_actor(user_c);
    let mut transaction = custodian.begin().await.expect("begin custodian fixture");
    for user_id in [user_a, user_b, user_c] {
        sqlx::query(
            "INSERT INTO users(user_id,email_normalized,password_hash,account_status,activation_provenance)
             VALUES($1,$2,'invalid-test-verifier','ACTIVE','TEST_FIXTURE')",
        )
        .bind(user_id)
        .bind(format!("{user_id}@example.invalid"))
        .execute(&mut *transaction)
        .await
        .expect("seed active fixture account");
    }

    for (index, status) in ["ACTIVE", "ACTIVE", "SUSPENDED", "ARCHIVED"]
        .into_iter()
        .enumerate()
    {
        let workspace_id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO workspaces(workspace_id,name,created_by_user_id,status,archived_at)
             VALUES($1,$2,$3,$4,CASE WHEN $4='ARCHIVED' THEN clock_timestamp() ELSE NULL END)",
        )
        .bind(workspace_id)
        .bind(format!("Existing workspace {index}"))
        .bind(user_a)
        .bind(status)
        .execute(&mut *transaction)
        .await
        .expect("seed creator quota workspace");
        sqlx::query(
            "INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
             VALUES($1,$2,'ADMIN',1)",
        )
        .bind(workspace_id)
        .bind(user_a)
        .execute(&mut *transaction)
        .await
        .expect("seed creator Admin membership");
        sqlx::query(
            "INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
             VALUES($1,$2,1)",
        )
        .bind(workspace_id)
        .bind(user_a)
        .execute(&mut *transaction)
        .await
        .expect("seed creator grant");
        sqlx::query("INSERT INTO workspace_runtime_quotas(workspace_id) VALUES($1)")
            .bind(workspace_id)
            .execute(&mut *transaction)
            .await
            .expect("seed existing workspace quota");
        sqlx::query(
            "INSERT INTO workspace_notification_preferences(workspace_id,user_id,enabled,minimum_severity)
             VALUES($1,$2,false,'INFO')",
        )
        .bind(workspace_id)
        .bind(user_a)
        .execute(&mut *transaction)
        .await
        .expect("seed existing workspace preference");
    }

    let user_workspace_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO workspaces(workspace_id,name,created_by_user_id)
         VALUES($1,'User membership workspace',$2)",
    )
    .bind(user_workspace_id)
    .bind(user_c)
    .execute(&mut *transaction)
    .await
    .expect("seed separate user-membership workspace");
    for (user_id, role) in [(user_c, "ADMIN"), (user_a, "USER")] {
        sqlx::query(
            "INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
             VALUES($1,$2,$3,1)",
        )
        .bind(user_workspace_id)
        .bind(user_id)
        .bind(role)
        .execute(&mut *transaction)
        .await
        .expect("seed scoped membership");
        sqlx::query(
            "INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
             VALUES($1,$2,1)",
        )
        .bind(user_workspace_id)
        .bind(user_id)
        .execute(&mut *transaction)
        .await
        .expect("seed scoped membership grant");
    }
    sqlx::query("INSERT INTO workspace_runtime_quotas(workspace_id) VALUES($1)")
        .bind(user_workspace_id)
        .execute(&mut *transaction)
        .await
        .expect("seed user-membership workspace quota");
    for user_id in [user_a, user_c] {
        sqlx::query(
            "INSERT INTO workspace_notification_preferences(workspace_id,user_id,enabled,minimum_severity)
             VALUES($1,$2,false,'INFO')",
        )
        .bind(user_workspace_id)
        .bind(user_id)
        .execute(&mut *transaction)
        .await
        .expect("seed user-membership preference");
    }

    for (actor, client_type) in [(&actor_a, "WEB"), (&actor_b, "ANDROID"), (&actor_c, "WEB")] {
        insert_actor_session(&mut transaction, identity, actor, client_type).await;
    }
    transaction
        .commit()
        .await
        .expect("commit custodian fixture");
    Fixtures {
        actor_a,
        actor_b,
        actor_c,
        user_workspace_id,
    }
}

/// Lấy CSRF đã ký từ phiên Web thật để các POST dùng đúng context cookie hiện hành.
async fn csrf_token(router: &Router, actor: &Actor) -> String {
    let response = router
        .clone()
        .oneshot(
            Request::get("/api/v1/me")
                .header("cookie", format!("iot_session={}", actor.token.expose()))
                .header("x-auth-context-id", actor.auth_context_id.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    response
        .headers()
        .get("x-csrf-token")
        .unwrap()
        .to_str()
        .unwrap()
        .to_owned()
}

/**
 * Gọi route preference với Web context và ghi nhận header chỉ phục vụ kiểm thử CAS.
 * Input: router, actor của fixture, CSRF hiện tại, scope/revision và JSON PATCH nếu ghi.
 * Output: status, ETag và body đã parse; mọi response phải có no-store.
 */
async fn preference_request(
    router: &Router,
    actor: &Actor,
    csrf: &str,
    workspace: Option<Uuid>,
    patch: Option<(Option<&str>, Value)>,
) -> (StatusCode, Option<String>, Value) {
    let path = if workspace.is_some() {
        "/api/v1/me/workspace-notification-preferences"
    } else if patch.is_some() {
        "/api/v1/me/preferences"
    } else {
        "/api/v1/me"
    };
    let mut request = Request::builder()
        .uri(path)
        .header("cookie", format!("iot_session={}", actor.token.expose()))
        .header("x-auth-context-id", actor.auth_context_id.to_string());
    if let Some(workspace_id) = workspace {
        request = request.header("x-workspace-id", workspace_id.to_string());
    }
    let body = if let Some((revision, body)) = patch {
        request = request
            .method("PATCH")
            .header("origin", "https://workspace.example.invalid")
            .header("x-csrf-token", csrf)
            .header("content-type", "application/json");
        if let Some(value) = revision {
            request = request.header("if-match", value);
        }
        Body::from(body.to_string())
    } else {
        Body::empty()
    };
    let response = router
        .clone()
        .oneshot(request.body(body).unwrap())
        .await
        .unwrap();
    assert_eq!(response.headers()["cache-control"], "no-store");
    let status = response.status();
    let etag = response
        .headers()
        .get("etag")
        .map(|value| value.to_str().unwrap().to_owned());
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    (status, etag, serde_json::from_slice(&bytes).unwrap())
}

/**
 * Chứng minh CAS/revision 0, không rò tenant, audit rollback và alias trên cùng HTTP fixture.
 * Input: router và các actor synthetic; custodian chỉ thay ACL/hàng fixture để fault injection.
 */
async fn verify_preferences(
    router: &Router,
    custodian: &PgPool,
    fixtures: &Fixtures,
    workspace_b: Uuid,
    csrf: &str,
) {
    let actor = &fixtures.actor_a;
    let zone = json!({"displayTimezone":"Asia/Saigon"});
    let workspace_a = fixtures.user_workspace_id;
    let initial = preference_request(router, actor, csrf, None, None).await;
    assert_eq!(initial.1, None);
    assert_eq!(initial.2["preferencesRevision"], 1);
    for (revision, body, expected) in [
        (None, zone.clone(), StatusCode::PRECONDITION_REQUIRED),
        (Some("1"), zone.clone(), StatusCode::BAD_REQUEST),
        (
            Some("\"1\""),
            json!({"displayTimezone":"Etc/GMT+7"}),
            StatusCode::UNPROCESSABLE_ENTITY,
        ),
        (
            Some("\"1\""),
            json!({"displayTimezone":"UTC","userId":fixtures.actor_b.user_id}),
            StatusCode::UNPROCESSABLE_ENTITY,
        ),
    ] {
        let result = preference_request(router, actor, csrf, None, Some((revision, body))).await;
        assert_eq!(result.0, expected);
    }
    let (first, second) = tokio::join!(
        preference_request(
            router,
            actor,
            csrf,
            None,
            Some((Some("\"1\""), zone.clone()))
        ),
        preference_request(router, actor, csrf, None, Some((Some("\"1\""), zone))),
    );
    let (winner, loser) = if first.0 == StatusCode::OK {
        (first, second)
    } else {
        (second, first)
    };
    assert_eq!(winner.1.as_deref(), Some("\"2\""));
    assert_eq!(
        winner.2,
        json!({"displayTimezone":"Asia/Ho_Chi_Minh","preferencesRevision":2})
    );
    assert_eq!(loser.0, StatusCode::PRECONDITION_FAILED);
    assert_eq!(loser.2["error"]["details"], json!({"currentRevision":2}));

    // Xóa chỉ hàng cài đặt synthetic để kiểm revision ảo/vắng; B vẫn giữ hàng hiện hành.
    sqlx::query(
        "DELETE FROM workspace_notification_preferences WHERE workspace_id=$1 AND user_id=$2",
    )
    .bind(workspace_a)
    .bind(actor.user_id)
    .execute(custodian)
    .await
    .unwrap();
    let scoped_a = Some(workspace_a);
    let scoped_b = Some(workspace_b);
    let before_b = preference_request(router, actor, csrf, scoped_b, None)
        .await
        .2;
    assert_eq!(
        preference_request(router, actor, csrf, scoped_a, None)
            .await
            .2,
        json!({"workspaceId":workspace_a,"revision":0,"pushEnabled":false,"minSeverity":"INFO","effectiveAt":null})
    );
    assert_eq!(
        preference_request(router, &fixtures.actor_c, "", scoped_b, None)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let update = json!({"pushEnabled":true});
    let (first, second) = tokio::join!(
        preference_request(
            router,
            actor,
            csrf,
            scoped_a,
            Some((Some("\"0\""), update.clone()))
        ),
        preference_request(
            router,
            actor,
            csrf,
            scoped_a,
            Some((Some("\"0\""), update.clone()))
        ),
    );
    let (winner, loser) = if first.0 == StatusCode::OK {
        (first, second)
    } else {
        (second, first)
    };
    assert_eq!(winner.2["revision"], 1);
    assert!(winner.2["effectiveAt"].as_str().unwrap().ends_with('Z'));
    assert_eq!(loser.2["error"]["details"]["currentRevision"], 1);
    let noop =
        preference_request(router, actor, csrf, scoped_a, Some((Some("\"1\""), update))).await;
    assert_eq!(noop.2["revision"], 2);
    // No-op có revision mới và audit riêng, nhưng không ghi một thay đổi eligibility giả.
    let noop_audit: (bool, Value) = sqlx::query_as(
        "SELECT (redacted_diff->>'noOp')::boolean,redacted_diff->'diff'
        FROM audit_events WHERE workspace_id=$1 AND actor_user_id=$2
          AND event_type='WORKSPACE_PUSH_PREFERENCE_CHANGED'
          AND redacted_diff->>'revision_after'='2'",
    )
    .bind(workspace_a)
    .bind(actor.user_id)
    .fetch_one(custodian)
    .await
    .unwrap();
    assert_eq!(noop_audit, (true, json!([])));
    assert_eq!(
        preference_request(router, actor, csrf, scoped_b, None)
            .await
            .2,
        before_b
    );

    // Thu hồi một cột audit của role fixture rồi khôi phục trước khi assert các kết quả HTTP.
    sqlx::query("REVOKE INSERT(audit_event_id) ON public.audit_events FROM iot_repository_probe")
        .execute(custodian)
        .await
        .unwrap();
    let failed = preference_request(
        router,
        actor,
        csrf,
        scoped_a,
        Some((Some("\"2\""), json!({"minSeverity":"CRITICAL"}))),
    )
    .await;
    let failed_profile = preference_request(
        router,
        actor,
        csrf,
        None,
        Some((Some("\"2\""), json!({"displayTimezone":"UTC"}))),
    )
    .await;
    sqlx::query("GRANT INSERT(audit_event_id) ON public.audit_events TO iot_repository_probe")
        .execute(custodian)
        .await
        .unwrap();
    for failure in [failed, failed_profile] {
        assert_eq!(failure.0, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(failure.2["error"]["code"], "AUDIT_UNAVAILABLE");
    }
    assert_eq!(
        preference_request(router, actor, csrf, scoped_a, None)
            .await
            .2,
        noop.2
    );
    assert_eq!(
        preference_request(router, actor, csrf, None, None).await.2["preferencesRevision"],
        2
    );
}

/// Gọi POST thật không có X-Workspace-Id và parse envelope JSON provider.
async fn create(
    router: &Router,
    actor: &Actor,
    csrf: Option<&str>,
    key: &str,
    body: Value,
) -> (StatusCode, Value) {
    create_with_workspace_selector(router, actor, csrf, key, None, body).await
}

async fn create_with_workspace_selector(
    router: &Router,
    actor: &Actor,
    csrf: Option<&str>,
    key: &str,
    workspace_selector: Option<Uuid>,
    body: Value,
) -> (StatusCode, Value) {
    let mut request = Request::post("/api/v1/workspaces")
        .header("cookie", format!("iot_session={}", actor.token.expose()))
        .header("x-auth-context-id", actor.auth_context_id.to_string())
        .header("origin", "https://workspace.example.invalid")
        .header("idempotency-key", key)
        .header("content-type", "application/json");
    if let Some(workspace_id) = workspace_selector {
        request = request.header("x-workspace-id", workspace_id.to_string());
    }
    if let Some(csrf) = csrf {
        request = request.header("x-csrf-token", csrf);
    }
    let response = router
        .clone()
        .oneshot(request.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    let status = response.status();
    assert_eq!(
        response
            .headers()
            .get("cache-control")
            .and_then(|value| value.to_str().ok()),
        Some("no-store")
    );
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    let value = serde_json::from_slice(&bytes).expect("provider response JSON");
    (status, value)
}

/// Gửi App request bằng bearer không có cookie, auth context hoặc CSRF.
async fn create_bearer(
    router: &Router,
    actor: &Actor,
    key: &str,
    workspace_selector: Option<Uuid>,
    body: Value,
) -> (StatusCode, Value) {
    let mut request = Request::post("/api/v1/workspaces")
        .header("authorization", format!("Bearer {}", actor.token.expose()))
        .header("idempotency-key", key)
        .header("content-type", "application/json");
    if let Some(workspace_id) = workspace_selector {
        request = request.header("x-workspace-id", workspace_id.to_string());
    }
    let response = router
        .clone()
        .oneshot(request.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    let status = response.status();
    assert_eq!(
        response
            .headers()
            .get("cache-control")
            .and_then(|value| value.to_str().ok()),
        Some("no-store")
    );
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    let value = serde_json::from_slice(&bytes).expect("App provider response JSON");
    (status, value)
}

/// Đọc detail active bằng cùng phiên Web, không gửi workspace selector làm authority.
async fn detail(router: &Router, actor: &Actor, workspace_id: Uuid) -> (StatusCode, Value) {
    let response = router
        .clone()
        .oneshot(
            Request::get(format!("/api/v1/workspaces/{workspace_id}"))
                .header("cookie", format!("iot_session={}", actor.token.expose()))
                .header("x-auth-context-id", actor.auth_context_id.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    assert_eq!(
        response
            .headers()
            .get("cache-control")
            .and_then(|value| value.to_str().ok()),
        Some("no-store")
    );
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    let value = serde_json::from_slice(&bytes).expect("provider detail JSON");
    (status, value)
}

/// Đọc detail bằng bearer App mà không chuyển workspace selector thành quyền.
async fn detail_bearer(router: &Router, actor: &Actor, workspace_id: Uuid) -> (StatusCode, Value) {
    let response = router
        .clone()
        .oneshot(
            Request::get(format!("/api/v1/workspaces/{workspace_id}"))
                .header("authorization", format!("Bearer {}", actor.token.expose()))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    assert_eq!(
        response
            .headers()
            .get("cache-control")
            .and_then(|value| value.to_str().ok()),
        Some("no-store")
    );
    let bytes = to_bytes(response.into_body(), 65_536).await.unwrap();
    let value = serde_json::from_slice(&bytes).expect("App provider detail JSON");
    (status, value)
}

/// Đếm dữ liệu do actor tạo bằng observer projection, theo đúng thứ tự bảy aggregate relation.
async fn owned_counts(observer: &PgPool, actor_id: Uuid) -> [i64; 7] {
    let workspaces: i64 = sqlx::query_scalar(
        "SELECT count(workspace_id) FROM workspaces WHERE created_by_user_id=$1",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe creator workspaces");
    let memberships: i64 = sqlx::query_scalar(
        "SELECT count(membership.workspace_id) FROM memberships membership
         JOIN workspaces workspace USING(workspace_id)
         WHERE workspace.created_by_user_id=$1 AND membership.user_id=$1",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe creator memberships");
    let grants: i64 = sqlx::query_scalar(
        "SELECT count(grant_row.workspace_id) FROM membership_grants grant_row
         JOIN workspaces workspace USING(workspace_id)
         WHERE workspace.created_by_user_id=$1 AND grant_row.user_id=$1",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe creator grants");
    let quotas: i64 = sqlx::query_scalar(
        "SELECT count(quota.workspace_id) FROM workspace_runtime_quotas quota
         JOIN workspaces workspace USING(workspace_id)
         WHERE workspace.created_by_user_id=$1",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe creator quotas");
    let preferences: i64 = sqlx::query_scalar(
        "SELECT count(preference.workspace_id) FROM workspace_notification_preferences preference
         JOIN workspaces workspace USING(workspace_id)
         WHERE workspace.created_by_user_id=$1 AND preference.user_id=$1",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe creator preferences");
    let audits: i64 = sqlx::query_scalar(
        "SELECT count(event.workspace_id) FROM audit_events event
         WHERE event.actor_user_id=$1 AND event.event_type='WORKSPACE_CREATED'",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe create audits");
    let receipts: i64 = sqlx::query_scalar(
        "SELECT count(receipt.user_id) FROM global_idempotency_records receipt
         WHERE receipt.user_id=$1 AND receipt.route_key='WORKSPACE_CREATE_V1'",
    )
    .bind(actor_id)
    .fetch_one(observer)
    .await
    .expect("observe create receipts");
    [
        workspaces,
        memberships,
        grants,
        quotas,
        preferences,
        audits,
        receipts,
    ]
}

/// So sánh seed, grant, audit và receipt độc lập với response của API.
async fn assert_created_rows(
    observer: &PgPool,
    actor: &Actor,
    workspace_id: Uuid,
    response: &Value,
) {
    let workspace = sqlx::query_as::<_, (String, String, Uuid, i64, i64)>(
        "SELECT status,name,created_by_user_id,revision,authorization_version
         FROM workspaces WHERE workspace_id=$1",
    )
    .bind(workspace_id)
    .fetch_one(observer)
    .await
    .expect("observe created workspace");
    assert_eq!(
        workspace,
        (
            "ACTIVE".to_owned(),
            response["name"].as_str().unwrap().to_owned(),
            actor.user_id,
            1,
            1,
        )
    );
    let admin_rows = sqlx::query_as::<_, (i64, i64, i64)>(
        "SELECT (SELECT count(*) FROM memberships WHERE workspace_id=$1),
                (SELECT count(*) FROM membership_grants WHERE workspace_id=$1),
                count(*)
         FROM memberships membership
         JOIN membership_grants grant_row
           ON (grant_row.workspace_id,grant_row.user_id,grant_row.grant_generation)=
              (membership.workspace_id,membership.user_id,membership.current_grant_generation)
         WHERE membership.workspace_id=$1 AND membership.user_id=$2 AND membership.role='ADMIN'
           AND membership.status='ACTIVE' AND membership.revision=1
           AND membership.authorization_version=1 AND grant_row.revoked_at IS NULL",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .fetch_one(observer)
    .await
    .expect("observe creator Admin and grant");
    assert_eq!(admin_rows, (1, 1, 1));

    let seeds = sqlx::query_as::<_, (i32, i32, i64, bool, String, i64, bool)>(
        "SELECT quota.active_execution_count,quota.active_ota_jobs,quota.revision,
                preference.enabled,preference.minimum_severity,preference.revision,
                preference.updated_at=workspace.created_at
         FROM workspace_runtime_quotas quota
         JOIN workspace_notification_preferences preference USING(workspace_id)
         JOIN workspaces workspace USING(workspace_id)
         WHERE quota.workspace_id=$1 AND preference.user_id=$2",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .fetch_one(observer)
    .await
    .expect("observe atomic quota and preference seed");
    assert_eq!(seeds, (0, 0, 1, false, "INFO".to_owned(), 1, true));

    let audit_count: i64 = sqlx::query_scalar(
        "SELECT count(workspace_id) FROM audit_events
         WHERE workspace_id=$1 AND actor_user_id=$2 AND session_id IS NOT NULL
           AND event_type='WORKSPACE_CREATED'",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .fetch_one(observer)
    .await
    .expect("observe required create audit");
    assert_eq!(audit_count, 1);
    let receipt: Value = sqlx::query_scalar(
        "SELECT sanitized_result FROM global_idempotency_records
         WHERE user_id=$1 AND route_key='WORKSPACE_CREATE_V1'
           AND state='COMPLETED' AND response_status=201
           AND sanitized_result->>'workspaceId'=$2",
    )
    .bind(actor.user_id)
    .bind(workspace_id.to_string())
    .fetch_one(observer)
    .await
    .expect("observe completed response receipt");
    assert_eq!(receipt["workspaceId"], workspace_id.to_string());
    assert_eq!(receipt["snapshotVersion"], 1);
    let stored_created_at = DateTime::parse_from_rfc3339(
        receipt["originalResponse"]["createdAt"]
            .as_str()
            .expect("snapshot create timestamp"),
    )
    .expect("parse stored snapshot timestamp")
    .timestamp_micros();
    let response_created_at = DateTime::parse_from_rfc3339(
        response["createdAt"]
            .as_str()
            .expect("response create timestamp"),
    )
    .expect("parse response timestamp")
    .timestamp_micros();
    assert_eq!(stored_created_at, response_created_at);
    let mut stored_response = receipt["originalResponse"].clone();
    let mut expected_response = response.clone();
    stored_response.as_object_mut().unwrap().remove("createdAt");
    expected_response
        .as_object_mut()
        .unwrap()
        .remove("createdAt");
    assert_eq!(stored_response, expected_response);
}

/// Thay metadata và vai trò nhưng giữ một Admin khác để actor còn quyền đọc.
async fn change_workspace_after_admission(
    custodian: &PgPool,
    actor: &Actor,
    alternate_admin: &Actor,
    workspace_id: Uuid,
) {
    let mut transaction = custodian
        .begin()
        .await
        .expect("begin custodian role change");
    sqlx::query(
        "INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
         VALUES($1,$2,'ADMIN',1)",
    )
    .bind(workspace_id)
    .bind(alternate_admin.user_id)
    .execute(&mut *transaction)
    .await
    .expect("add alternate capable administrator");
    sqlx::query(
        "INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
         VALUES($1,$2,1)",
    )
    .bind(workspace_id)
    .bind(alternate_admin.user_id)
    .execute(&mut *transaction)
    .await
    .expect("add alternate current grant");
    sqlx::query(
        "UPDATE workspaces
         SET name='Changed after admission',description='Current description',
             default_timezone='UTC',revision=revision+1,updated_at=clock_timestamp()
         WHERE workspace_id=$1",
    )
    .bind(workspace_id)
    .execute(&mut *transaction)
    .await
    .expect("change current workspace metadata");
    sqlx::query(
        "UPDATE memberships
         SET role='USER',revision=revision+1,authorization_version=authorization_version+1
         WHERE workspace_id=$1 AND user_id=$2",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .execute(&mut *transaction)
    .await
    .expect("change creator role while preserving read access");
    transaction
        .commit()
        .await
        .expect("commit current metadata and role change");
}

/// Revoke actor read access while the alternate Admin remains capable.
async fn revoke_current_reader(custodian: &PgPool, actor: &Actor, workspace_id: Uuid) {
    let mut transaction = custodian
        .begin()
        .await
        .expect("begin custodian read revocation");
    sqlx::query(
        "UPDATE membership_grants SET revoked_at=clock_timestamp()
         WHERE workspace_id=$1 AND user_id=$2 AND grant_generation=1",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .execute(&mut *transaction)
    .await
    .expect("revoke current grant");
    sqlx::query(
        "UPDATE memberships
         SET status='REMOVED',removed_at=clock_timestamp(),
             revision=revision+1,authorization_version=authorization_version+1
         WHERE workspace_id=$1 AND user_id=$2",
    )
    .bind(workspace_id)
    .bind(actor.user_id)
    .execute(&mut *transaction)
    .await
    .expect("remove current membership");
    transaction.commit().await.expect("commit read revocation");
}

// Các cột INSERT đã duyệt trong QA288, sắp theo tên để đối chiếu catalog.
const AUDIT_INSERT_COLUMNS: [&str; 12] = [
    "actor_user_id",
    "audit_event_id",
    "client_type",
    "correlation_id",
    "event_type",
    "outcome",
    "reason_code",
    "redacted_diff",
    "resource_id",
    "resource_type",
    "session_id",
    "workspace_id",
];

type AuditInsertAcl = (bool, Vec<String>, Vec<String>);

/**
 * Đọc quyền INSERT hiệu lực trên audit, kể cả quyền qua PUBLIC hoặc role kế thừa.
 * Input
 * Param: custodian — pool quản lý ACL của cơ sở dữ liệu dùng một lần.
 * Output
 * Quyền cấp bảng, danh sách cột có INSERT và danh sách cột có quyền cấp lại.
 */
async fn audit_insert_acl(custodian: &PgPool) -> Result<AuditInsertAcl, sqlx::Error> {
    // Tên role và bảng cố định. Đọc mọi cột để phát hiện quyền cấp thừa.
    sqlx::query_as(
        r#"SELECT has_table_privilege('iot_repository_probe','public.audit_events','INSERT'),
                  ARRAY(SELECT attname::text FROM pg_attribute
                        WHERE attrelid='public.audit_events'::regclass AND attnum>0 AND NOT attisdropped
                          AND has_column_privilege('iot_repository_probe',attrelid,attnum,'INSERT')
                        ORDER BY attname::text COLLATE "C"),
                  ARRAY(SELECT attname::text FROM pg_attribute
                        WHERE attrelid='public.audit_events'::regclass AND attnum>0 AND NOT attisdropped
                          AND has_column_privilege('iot_repository_probe',attrelid,attnum,
                                                   'INSERT WITH GRANT OPTION')
                        ORDER BY attname::text COLLATE "C")"#,
    )
    .fetch_one(custodian)
    .await
}

/// Kiểm API, ACL tách vai trò, quota race, snapshot replay, rollback và seed trên PostgreSQL disposable.
#[tokio::test]
#[ignore = "requires a granted disposable profile and private role credentials on stdin"]
async fn provider_creates_workspace_atomically_at_creator_quota_boundary() {
    let mut input = String::new();
    std::io::stdin()
        .read_to_string(&mut input)
        .expect("read private disposable profile from stdin");
    let config: TestConfig =
        serde_json::from_str(&input).expect("decode private disposable profile");
    assert_ne!(config.custodian_username, "iot_repository_probe");
    assert_ne!(config.custodian_username.to_ascii_lowercase(), "postgres");
    assert_ne!(config.observer_username, "iot_repository_probe");
    assert_ne!(config.custodian_username, config.observer_username);

    let runtime = connect_local_probe(
        config.database_port,
        "iot_repository_probe",
        &config.runtime_password,
    )
    .await
    .expect("connect through the supported restricted runtime connector");
    let custodian = connect_pool(
        config.database_port,
        &config.custodian_username,
        &config.custodian_password,
        1,
    )
    .await;
    let observer = connect_pool(
        config.database_port,
        &config.observer_username,
        &config.observer_password,
        2,
    )
    .await;
    assert_pool_identity(&runtime, "iot_repository_probe").await;
    assert_pool_identity(&custodian, &config.custodian_username).await;
    assert_pool_identity(&observer, &config.observer_username).await;
    let server_version: i32 =
        sqlx::query_scalar("SELECT current_setting('server_version_num')::integer")
            .fetch_one(&runtime)
            .await
            .expect("read PostgreSQL server version");
    assert_eq!(server_version, 170011);

    let key = [41; 32];
    let crypto = CryptoService::new(PasswordService::default(), key)
        .await
        .expect("initialize test crypto");
    let identity = IdentityService::new(PgIdentityStore::new(runtime.clone()), crypto);
    let fixtures = seed(&custodian, &identity).await;
    let baseline_a = owned_counts(&observer, fixtures.actor_a.user_id).await;
    let baseline_b = owned_counts(&observer, fixtures.actor_b.user_id).await;
    assert_eq!(baseline_a[..5], [4, 4, 4, 4, 4]);
    assert_eq!(baseline_b, [0; 7]);
    let b_memberships: i64 =
        sqlx::query_scalar("SELECT count(workspace_id) FROM memberships WHERE user_id=$1")
            .bind(fixtures.actor_b.user_id)
            .fetch_one(&observer)
            .await
            .expect("confirm first-create actor has no membership");
    assert_eq!(b_memberships, 0);
    let user_role: String =
        sqlx::query_scalar("SELECT role FROM memberships WHERE workspace_id=$1 AND user_id=$2")
            .bind(fixtures.user_workspace_id)
            .bind(fixtures.actor_a.user_id)
            .fetch_one(&observer)
            .await
            .expect("observe existing USER membership");
    assert_eq!(user_role, "USER");

    let state = HttpState::new(runtime.clone(), key, "https://workspace.example.invalid")
        .await
        .expect("build auth router state with restricted runtime pool");
    let router = auth_router(state);
    let csrf_a = csrf_token(&router, &fixtures.actor_a).await;
    let canonical_body = json!({
        "name": " Cafe\u{301} ",
        "description": "",
        "defaultTimezone": "Asia/Bangkok"
    });

    let denied = create(
        &router,
        &fixtures.actor_a,
        None,
        "csrf-denied-workspace-01",
        canonical_body.clone(),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN);
    assert_eq!(denied.1["error"]["code"], "CSRF_INVALID");

    // Input lỗi phải trả cùng envelope lọc và không ghi workspace, seed, receipt hoặc audit.
    for (intent_key, body) in [
        (
            "workspace-invalid-name-01",
            json!({"name": format!(" {} ", "e\u{301}".repeat(101)), "defaultTimezone": "Asia/Bangkok"}),
        ),
        (
            "workspace-invalid-text-01",
            json!({"name": "Lab", "description": "room\0notes", "defaultTimezone": "Asia/Bangkok"}),
        ),
        (
            "workspace-invalid-text-02",
            json!({"name": "Lab", "defaultTimezone": "Asia/Bangkok\0"}),
        ),
    ] {
        let rejected = create(
            &router,
            &fixtures.actor_a,
            Some(csrf_a.as_str()),
            intent_key,
            body,
        )
        .await;
        assert_eq!(rejected.0, StatusCode::UNPROCESSABLE_ENTITY);
        assert_eq!(rejected.1["error"]["code"], "VALIDATION_ERROR");
        assert_eq!(
            rejected.1["error"]["details"],
            json!({"fieldErrors": [{"path": "/", "code": "FORMAT"}]})
        );
    }
    assert_eq!(
        owned_counts(&observer, fixtures.actor_a.user_id).await,
        baseline_a
    );

    let (first, second) = tokio::join!(
        create_with_workspace_selector(
            &router,
            &fixtures.actor_a,
            Some(csrf_a.as_str()),
            "workspace-create-race-01",
            Some(fixtures.user_workspace_id),
            canonical_body.clone(),
        ),
        create(
            &router,
            &fixtures.actor_a,
            Some(csrf_a.as_str()),
            "workspace-create-race-02",
            canonical_body.clone(),
        )
    );
    let (winner_key, winner) = if first.0 == StatusCode::CREATED {
        assert_eq!(second.0, StatusCode::CONFLICT);
        assert_eq!(second.1["error"]["code"], "WORKSPACE_LIMIT_EXCEEDED");
        ("workspace-create-race-01", first)
    } else {
        assert_eq!(first.0, StatusCode::CONFLICT);
        assert_eq!(first.1["error"]["code"], "WORKSPACE_LIMIT_EXCEEDED");
        assert_eq!(second.0, StatusCode::CREATED);
        ("workspace-create-race-02", second)
    };
    assert_eq!(winner.1["name"], "Café");
    assert_eq!(winner.1["description"], Value::Null);
    assert_eq!(winner.1["defaultTimezone"], "Asia/Bangkok");
    assert_eq!(winner.1["status"], "ACTIVE");
    assert_eq!(winner.1["role"], "ADMIN");
    assert_eq!(winner.1["revision"], 1);
    assert_eq!(winner.1["membershipStatus"], "ACTIVE");
    assert_eq!(winner.1["authzVersion"], 1);
    assert_eq!(winner.1["membershipRevision"], 1);
    assert_eq!(winner.1["membershipAuthzVersion"], 1);
    let workspace_id: Uuid = winner.1["id"].as_str().unwrap().parse().unwrap();
    assert_created_rows(&observer, &fixtures.actor_a, workspace_id, &winner.1).await;
    assert_eq!(
        owned_counts(&observer, fixtures.actor_a.user_id).await,
        [5, 5, 5, 5, 5, 1, 1]
    );
    let creator_count: i64 = sqlx::query_scalar(
        "SELECT count(workspace_id) FROM workspaces WHERE created_by_user_id=$1",
    )
    .bind(fixtures.actor_a.user_id)
    .fetch_one(&observer)
    .await
    .expect("observe archived and suspended creator quota");
    assert_eq!(creator_count, 5);
    let active_detail = detail(&router, &fixtures.actor_a, workspace_id).await;
    assert_eq!(active_detail.0, StatusCode::OK);
    assert_eq!(active_detail.1, winner.1);

    change_workspace_after_admission(
        &custodian,
        &fixtures.actor_a,
        &fixtures.actor_c,
        workspace_id,
    )
    .await;
    let equivalent_replay = create(
        &router,
        &fixtures.actor_a,
        Some(csrf_a.as_str()),
        winner_key,
        json!({"name":"Café","defaultTimezone":"Asia/Bangkok"}),
    )
    .await;
    assert_eq!(equivalent_replay.0, StatusCode::CREATED);
    assert_eq!(equivalent_replay.1, winner.1);
    let current_detail = detail(&router, &fixtures.actor_a, workspace_id).await;
    assert_eq!(current_detail.0, StatusCode::OK);
    assert_eq!(current_detail.1["name"], "Changed after admission");
    assert_eq!(current_detail.1["description"], "Current description");
    assert_eq!(current_detail.1["defaultTimezone"], "UTC");
    assert_eq!(current_detail.1["role"], "USER");
    assert_ne!(current_detail.1, equivalent_replay.1);

    let changed_replay = create(
        &router,
        &fixtures.actor_a,
        Some(csrf_a.as_str()),
        winner_key,
        json!({"name":"Other workspace","defaultTimezone":"Asia/Bangkok"}),
    )
    .await;
    assert_eq!(changed_replay.0, StatusCode::CONFLICT);
    assert_eq!(changed_replay.1["error"]["code"], "IDEMPOTENCY_CONFLICT");

    let before_failed_b = owned_counts(&observer, fixtures.actor_b.user_id).await;
    let baseline_acl = audit_insert_acl(&custodian)
        .await
        .expect("read baseline audit ACL");
    assert_eq!(
        baseline_acl,
        (
            false,
            AUDIT_INSERT_COLUMNS.map(str::to_owned).to_vec(),
            vec![]
        )
    );
    let mut expected_denied_acl = baseline_acl.clone();
    expected_denied_acl
        .1
        .retain(|column| column != "audit_event_id");

    // Chặn đúng một cột bắt buộc để lỗi xảy ra tại bước ghi audit.
    sqlx::query("REVOKE INSERT (audit_event_id) ON public.audit_events FROM iot_repository_probe")
        .execute(&custodian)
        .await
        .expect("temporarily revoke one runtime audit column");
    let denied_acl = audit_insert_acl(&custodian).await;
    let failed_b = if denied_acl
        .as_ref()
        .is_ok_and(|acl| acl == &expected_denied_acl)
    {
        Some(
            create_bearer(
                &router,
                &fixtures.actor_b,
                "first-create-empty-01",
                Some(workspace_id),
                json!({"name":"First workspace","defaultTimezone":"UTC"}),
            )
            .await,
        )
    } else {
        None
    };
    // Khôi phục cột vừa thu hồi kể cả khi catalog không đạt điều kiện chạy POST.
    sqlx::query("GRANT INSERT (audit_event_id) ON public.audit_events TO iot_repository_probe")
        .execute(&custodian)
        .await
        .expect("restore the original runtime audit column");
    assert_eq!(
        audit_insert_acl(&custodian)
            .await
            .expect("re-attest restored audit ACL"),
        baseline_acl
    );
    assert_eq!(
        denied_acl.expect("read restricted audit ACL"),
        expected_denied_acl
    );
    let failed_b = failed_b.expect("execute POST with exactly the audit ID column denied");
    assert_eq!(failed_b.0, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(failed_b.1["error"]["code"], "SERVICE_UNAVAILABLE");
    assert_eq!(
        owned_counts(&observer, fixtures.actor_b.user_id).await,
        before_failed_b
    );

    let first_b = create_bearer(
        &router,
        &fixtures.actor_b,
        "first-create-empty-01",
        Some(workspace_id),
        json!({"name":"First workspace","defaultTimezone":"UTC"}),
    )
    .await;
    assert_eq!(first_b.0, StatusCode::CREATED);
    assert_eq!(first_b.1["creatorId"], fixtures.actor_b.user_id.to_string());
    assert_eq!(first_b.1["role"], "ADMIN");
    let first_b_workspace: Uuid = first_b.1["id"].as_str().unwrap().parse().unwrap();
    assert_created_rows(&observer, &fixtures.actor_b, first_b_workspace, &first_b.1).await;
    assert_eq!(
        owned_counts(&observer, fixtures.actor_b.user_id).await,
        [1, 1, 1, 1, 1, 1, 1]
    );
    assert_eq!(
        detail_bearer(&router, &fixtures.actor_b, workspace_id)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        detail(&router, &fixtures.actor_a, first_b_workspace)
            .await
            .0,
        StatusCode::NOT_FOUND
    );

    let before_lost_read = owned_counts(&observer, fixtures.actor_a.user_id).await;
    revoke_current_reader(&custodian, &fixtures.actor_a, workspace_id).await;
    let lost_read_replay = create(
        &router,
        &fixtures.actor_a,
        Some(csrf_a.as_str()),
        winner_key,
        json!({"name":"Café","defaultTimezone":"Asia/Bangkok"}),
    )
    .await;
    assert_eq!(lost_read_replay.0, StatusCode::NOT_FOUND);
    assert_eq!(
        owned_counts(&observer, fixtures.actor_a.user_id).await,
        before_lost_read
    );
}

/// Chạy acceptance HTTP/DB của Batch 3 độc lập với quota/replay 065 trong PostgreSQL fixture sở hữu riêng.
#[tokio::test]
#[ignore = "requires a granted disposable profile and private role credentials on stdin"]
async fn provider_batch3_preferences_compare_and_swap() {
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input).unwrap();
    let config: TestConfig = serde_json::from_str(&input).unwrap();
    assert_eq!(config.custodian_username, "iot_migrator");
    let runtime = connect_local_probe(
        config.database_port,
        "iot_repository_probe",
        &config.runtime_password,
    )
    .await
    .unwrap();
    let custodian = connect_pool(
        config.database_port,
        &config.custodian_username,
        &config.custodian_password,
        1,
    )
    .await;
    assert_pool_identity(&runtime, "iot_repository_probe").await;
    assert_pool_identity(&custodian, &config.custodian_username).await;
    use rand::{RngCore, rngs::OsRng};
    let mut key = [0; 32];
    OsRng.fill_bytes(&mut key);
    let identity = IdentityService::new(
        PgIdentityStore::new(runtime.clone()),
        CryptoService::new(PasswordService::default(), key)
            .await
            .unwrap(),
    );
    let fixtures = seed(&custodian, &identity).await;
    // Một workspace khác của cùng actor có hàng preference hiện hữu để so hiệu ứng trước/sau.
    let workspace_b = sqlx::query_scalar("SELECT workspace_id FROM workspaces WHERE created_by_user_id=$1 AND status='ACTIVE' LIMIT 1")
        .bind(fixtures.actor_a.user_id).fetch_one(&custodian).await.unwrap();
    // Khóa test chỉ sinh trong RAM. Không cấu hình HTTP sender hoặc provider thật.
    let mut keys = [[0; 32]; 3];
    for key in &mut keys {
        OsRng.fill_bytes(key);
    }
    let vault = iot_platform_backend::adapters::push_vault::PushVault::new(
        &keys[0],
        &keys[1],
        &keys[2],
        "batch3-fixture-v1".into(),
        "owned-pg-fixture".into(),
    )
    .unwrap();
    let origin = config
        .serve
        .as_ref()
        .map_or("https://workspace.example.invalid", |serve| {
            serve.web_origin.as_str()
        });
    let store = PgIdentityStore::new(runtime.clone());
    let state = HttpState::new(runtime, key, origin)
        .await
        .unwrap()
        .with_push_vault(vault)
        .with_fixture_push_test_admission()
        .with_verified_audit_projection();
    let router = auth_router(state);
    if let Some(serve) = config.serve {
        serve_batch3(router, &custodian, &fixtures, workspace_b, serve).await;
        return;
    }
    let csrf = csrf_token(&router, &fixtures.actor_a).await;
    verify_preferences(&router, &custodian, &fixtures, workspace_b, &csrf).await;
    verify_batch3_reads(&router, &custodian, &fixtures, workspace_b).await;
    verify_installation(&router, &custodian, &fixtures.actor_b).await;
    let dispatch_vault = iot_platform_backend::adapters::push_vault::PushVault::new(
        &keys[0],
        &keys[1],
        &keys[2],
        "batch3-fixture-v1".into(),
        "owned-pg-fixture".into(),
    )
    .unwrap();
    verify_dispatch(
        &router,
        &custodian,
        &fixtures,
        &store,
        &dispatch_vault,
        workspace_b,
    )
    .await;
}

/// Transport giả lập không dùng network; kiểm lại từ kết nối thứ hai rằng intent đã commit trước send.
struct ScriptedPush<'a> {
    owner: &'a PgPool,
    workspace: Uuid,
    notification: Uuid,
    delivery_id: Uuid,
    attempt: i64,
    status: u16,
}

impl iot_platform_backend::adapters::push_fcm::FcmWorkloadIdentity for &ScriptedPush<'_> {
    /// Cấp bearer synthetic chỉ dùng qua double HTTP trong tiến trình test.
    async fn access_token(&self, scope: &str) -> Option<SecretString> {
        assert_eq!(scope, "https://www.googleapis.com/auth/firebase.messaging");
        Some(SecretString::new("fixture-bearer".into()))
    }
}

impl iot_platform_backend::adapters::push_fcm::FcmHttpClient for &ScriptedPush<'_> {
    /// Xác minh request và intent đã commit trước khi trả kết quả FCM synthetic.
    async fn post_once(
        &self,
        endpoint: &str,
        bearer: &SecretString,
        request: &SecretString,
    ) -> Option<iot_platform_backend::adapters::push_fcm::FcmHttpResponse> {
        use iot_platform_backend::adapters::push_fcm::FcmHttpResponse;
        assert_eq!(
            endpoint,
            "https://fcm.googleapis.com/v1/projects/fixture-project/messages:send"
        );
        assert!(bearer.expose() == "fixture-bearer");
        // Đọc ở connection khác để chứng minh intent nhìn thấy trước lúc nhận POST.
        let state: (String, i64) = sqlx::query_as(
            "SELECT d.state,count(a.attempt_number) FROM push_deliveries d
            JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
            WHERE d.workspace_id=$1 AND d.push_delivery_id=$2 GROUP BY d.state",
        )
        .bind(self.workspace)
        .bind(self.delivery_id)
        .fetch_one(self.owner)
        .await
        .unwrap();
        assert_eq!(state, ("SENDING".into(), self.attempt));
        let body: Value = serde_json::from_str(request.expose()).expect("FCM request JSON");
        assert_eq!(
            body["message"]["data"],
            json!({"schemaVersion":"1","routeType":"NOTIFICATION",
            "workspaceId":self.workspace,"notificationId":self.notification})
        );
        assert_eq!(
            body["message"]["android"]["notification"]["tag"],
            self.notification.to_string()
        );
        assert!(body["message"]["android"].get("collapse_key").is_none());
        Some(FcmHttpResponse {
            status: self.status,
            body: br#"{"name":"projects/fixture-project/messages/synthetic"}"#.to_vec(),
            retry_after: None,
        })
    }
}

/// Seed một PUSH_TEST personal có target tự thân, không tạo Event giả hay dùng provider thật.
async fn seed_scripted_delivery(
    owner: &PgPool,
    workspace: Uuid,
    receiver: Uuid,
    installation: Uuid,
    event: Option<Uuid>,
) -> (Uuid, Uuid) {
    let notification = Uuid::new_v4();
    let delivery = Uuid::new_v4();
    let mut tx = owner.begin().await.unwrap();
    // Fixture giữ quan hệ Event thật khi kiểm ngưỡng severity; test riêng dùng target tự thân.
    let (kind, target) = if event.is_some() {
        ("EVENT", "EVENT")
    } else {
        ("PUSH_TEST", "NOTIFICATION")
    };
    sqlx::query("INSERT INTO notifications(workspace_id,notification_id,recipient_user_id,kind,target_type,event_id,created_at)
        VALUES($1,$2,$3,$4,$5,$6,clock_timestamp())")
        .bind(workspace).bind(notification).bind(receiver).bind(kind).bind(target).bind(event)
        .execute(&mut *tx).await.unwrap();
    sqlx::query("INSERT INTO push_deliveries(workspace_id,push_delivery_id,notification_id,installation_id,
        recipient_user_id,binding_generation,created_at,expires_at,diagnostic_revision,diagnostic_updated_at,active_session_id_snapshot)
        SELECT n.workspace_id,$3,n.notification_id,$4,n.recipient_user_id,i.binding_generation,
            n.created_at,n.created_at+interval '1 hour',1,n.created_at,i.active_session_id
        FROM notifications n JOIN push_installations i ON i.installation_id=$4
        WHERE n.workspace_id=$1 AND n.notification_id=$2")
        .bind(workspace).bind(notification).bind(delivery).bind(installation)
        .execute(&mut *tx).await.unwrap();
    tx.commit().await.unwrap();
    (notification, delivery)
}

/// Chứng minh suppression, commit-before-send, read độc lập, recovery lease và callback stale trên PostgreSQL thật.
async fn verify_dispatch(
    router: &Router,
    owner: &PgPool,
    fixtures: &Fixtures,
    store: &PgIdentityStore,
    vault: &iot_platform_backend::adapters::push_vault::PushVault,
    workspace_b: Uuid,
) {
    use iot_platform_backend::{
        adapters::push_fcm::FcmTransport,
        application::push_dispatch::{DispatchObservation, PushDispatchStore, dispatch_one},
        domain::push_delivery::PushObservation,
    };
    let actor = &fixtures.actor_b;
    let workspace = fixtures.user_workspace_id;
    let mut tx = owner.begin().await.unwrap();
    sqlx::query("INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation) VALUES($1,$2,'USER',1)")
        .bind(workspace).bind(actor.user_id).execute(&mut *tx).await.unwrap();
    sqlx::query(
        "INSERT INTO membership_grants(workspace_id,user_id,grant_generation) VALUES($1,$2,1)",
    )
    .bind(workspace)
    .bind(actor.user_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    let token = generate_token();
    let created = installation_request(
        router,
        actor,
        "POST",
        "/api/v1/me/push-installations",
        None,
        Some(
            &json!({"installationId":Uuid::new_v4(),"platform":"ANDROID","appVersion":"1",
            "permissionStatus":"GRANTED","token":token.expose(),"installationSequence":1}),
        ),
    )
    .await;
    assert_eq!(created.0, StatusCode::CREATED);
    let installation: Uuid = created.1["id"].as_str().unwrap().parse().unwrap();

    let (_, suppressed) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, None).await;
    assert!(store.reserve_due().await.unwrap().is_none());
    let suppression: (String, String) = sqlx::query_as(
        "SELECT state,diagnostic_reason_code FROM push_deliveries
        WHERE workspace_id=$1 AND push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(suppressed)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(
        suppression,
        ("SUPPRESSED".into(), "SUPPRESSED_PREFERENCE".into())
    );
    sqlx::query("INSERT INTO workspace_notification_preferences(workspace_id,user_id,enabled,minimum_severity)
        VALUES($1,$2,true,'CRITICAL')").bind(workspace).bind(actor.user_id).execute(owner).await.unwrap();
    let rule = Uuid::new_v4();
    let event = Uuid::new_v4();
    sqlx::query("INSERT INTO rules(workspace_id,rule_id,owner_user_id,name) VALUES($1,$2,$3,'Fixture rule')")
        .bind(workspace).bind(rule).bind(actor.user_id).execute(owner).await.unwrap();
    seed_warning_event(owner, workspace, rule, event).await;
    let (below_threshold, below_threshold_delivery) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, Some(event)).await;
    assert!(store.reserve_due().await.unwrap().is_none());
    let threshold: (String, String, i64) = sqlx::query_as(
        "SELECT d.state,d.diagnostic_reason_code,count(a.attempt_number)
         FROM push_deliveries d LEFT JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
         WHERE d.workspace_id=$1 AND d.push_delivery_id=$2
         GROUP BY d.state,d.diagnostic_reason_code",
    )
    .bind(workspace)
    .bind(below_threshold_delivery)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(
        threshold,
        ("SUPPRESSED".into(), "SUPPRESSED_PREFERENCE".into(), 0)
    );
    let inbox = router
        .clone()
        .oneshot(
            Request::get(format!("/api/v1/notifications/{below_threshold}"))
                .header("authorization", format!("Bearer {}", actor.token.expose()))
                .header("x-workspace-id", workspace.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(inbox.status(), StatusCode::OK);
    let body: Value =
        serde_json::from_slice(&to_bytes(inbox.into_body(), 65_536).await.unwrap()).unwrap();
    assert_eq!(body["readAt"], Value::Null);

    let (notification, delivery_id) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, None).await;
    let provider = ScriptedPush {
        owner,
        workspace,
        notification,
        delivery_id,
        attempt: 1,
        status: 503,
    };
    let unavailable = FcmTransport::new("fixture-project".into(), &provider, &provider).unwrap();
    assert!(dispatch_one(store, vault, &unavailable).await.unwrap());
    assert!(store.reserve_due().await.unwrap().is_none());
    // Kiểm mốc backoff đã commit trước khi ép lượt kế tiếp đến hạn trong fixture.
    let scheduled: bool = sqlx::query_scalar(
        "SELECT d.state='RETRY_WAIT' AND a.outcome='TRANSIENT_FAILURE'
           AND a.diagnostic_http_status=503 AND d.next_attempt_at>=a.observed_at+interval '30 seconds'
         FROM push_deliveries d JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
         WHERE d.workspace_id=$1 AND d.push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(delivery_id)
    .fetch_one(owner)
    .await
    .unwrap();
    assert!(scheduled);
    sqlx::query(
        "UPDATE push_deliveries SET next_attempt_at=clock_timestamp()-interval '1 second'
        WHERE workspace_id=$1 AND push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(delivery_id)
    .execute(owner)
    .await
    .unwrap();
    let provider = ScriptedPush {
        attempt: 2,
        status: 200,
        ..provider
    };
    let accepted = FcmTransport::new("fixture-project".into(), &provider, &provider).unwrap();
    assert!(dispatch_one(store, vault, &accepted).await.unwrap());
    let state: (String, Option<chrono::DateTime<chrono::Utc>>) = sqlx::query_as("SELECT d.state,n.read_at FROM push_deliveries d
        JOIN notifications n USING(workspace_id,notification_id) WHERE d.workspace_id=$1 AND d.push_delivery_id=$2 AND n.notification_id=$3")
        .bind(workspace).bind(delivery_id).bind(notification).fetch_one(owner).await.unwrap();
    assert_eq!(state, ("ACCEPTED".into(), None));

    let (_, restarted) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, None).await;
    let first = store.reserve_due().await.unwrap().unwrap();
    assert_eq!(first.attempt, 1);
    assert!(store.reserve_due().await.unwrap().is_none());
    // Chỉ đồng hồ lease fixture đổi; recovery phải giữ attempt #1 là UNKNOWN và không phát ngay.
    sqlx::query(
        "UPDATE push_deliveries SET lease_until=clock_timestamp()-interval '1 second'
        WHERE workspace_id=$1 AND push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(restarted)
    .execute(owner)
    .await
    .unwrap();
    assert!(store.reserve_due().await.unwrap().is_none());
    let recovered: (String, String) = sqlx::query_as("SELECT d.state,a.outcome FROM push_deliveries d
        JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id) WHERE d.workspace_id=$1 AND d.push_delivery_id=$2")
        .bind(workspace).bind(restarted).fetch_one(owner).await.unwrap();
    assert_eq!(recovered, ("RETRY_WAIT".into(), "UNKNOWN".into()));
    // Mô phỏng retry đến hạn để receipt cũ đến trong lúc lease thứ hai đang giữ parent.
    sqlx::query(
        "UPDATE push_deliveries SET next_attempt_at=clock_timestamp()-interval '1 second'
        WHERE workspace_id=$1 AND push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(restarted)
    .execute(owner)
    .await
    .unwrap();
    let second = store.reserve_due().await.unwrap().unwrap();
    assert_eq!(second.attempt, 2);
    store
        .settle(
            &first,
            DispatchObservation {
                result: PushObservation::Accepted,
                http_status: Some(200),
                retry_after: None,
                latency_ms: None,
            },
        )
        .await
        .unwrap();
    store
        .settle(
            &second,
            DispatchObservation {
                result: PushObservation::InvalidPayload,
                http_status: Some(400),
                retry_after: None,
                latency_ms: None,
            },
        )
        .await
        .unwrap();
    let reconciled: (String, Vec<String>, bool) = sqlx::query_as(
        "SELECT d.state,array_agg(a.outcome ORDER BY a.attempt_number),
                bool_or(a.late_accepted_at IS NOT NULL) FROM push_deliveries d
        JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
        WHERE d.workspace_id=$1 AND d.push_delivery_id=$2 GROUP BY d.state",
    )
    .bind(workspace)
    .bind(restarted)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(
        reconciled,
        (
            "ACCEPTED".into(),
            vec!["UNKNOWN".into(), "PERMANENT_FAILURE".into()],
            true,
        )
    );

    // Receipt đến sau lease nhưng trước recovery phải giữ bằng chứng muộn và khép INTENT.
    let (_, early_receipt) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, None).await;
    let intent = store.reserve_due().await.unwrap().unwrap();
    sqlx::query(
        "UPDATE push_deliveries SET lease_until=clock_timestamp()-interval '1 second'
        WHERE workspace_id=$1 AND push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(early_receipt)
    .execute(owner)
    .await
    .unwrap();
    store
        .settle(
            &intent,
            DispatchObservation {
                result: PushObservation::Accepted,
                http_status: Some(200),
                retry_after: None,
                latency_ms: None,
            },
        )
        .await
        .unwrap();
    assert!(store.reserve_due().await.unwrap().is_none());
    let reconciled: (String, String, bool) = sqlx::query_as(
        "SELECT d.state,a.outcome,a.late_accepted_at IS NOT NULL FROM push_deliveries d
        JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
        WHERE d.workspace_id=$1 AND d.push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(early_receipt)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(reconciled, ("ACCEPTED".into(), "UNKNOWN".into(), true));

    let (_, delayed_error) =
        seed_scripted_delivery(owner, workspace, actor.user_id, installation, None).await;
    let old_token_attempt = store.reserve_due().await.unwrap().unwrap();
    let fresh_token = generate_token();
    let path = format!("/api/v1/me/push-installations/{installation}");
    let rotated = installation_request(
        router,
        actor,
        "PATCH",
        &path,
        created.1["installationProof"].as_str(),
        Some(&json!({"installationSequence":2,"token":fresh_token.expose()})),
    )
    .await;
    assert_eq!(rotated.0, StatusCode::OK);
    store
        .settle(
            &old_token_attempt,
            DispatchObservation {
                result: PushObservation::TokenUnregistered,
                http_status: Some(404),
                retry_after: None,
                latency_ms: Some(12),
            },
        )
        .await
        .unwrap();
    let protected: (String, bool, i64) = sqlx::query_as(
        "SELECT d.state,i.enabled,i.token_generation
        FROM push_deliveries d JOIN push_installations i USING(installation_id)
        WHERE d.workspace_id=$1 AND d.push_delivery_id=$2",
    )
    .bind(workspace)
    .bind(delayed_error)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(protected, ("FAILED".into(), true, 2));
    let client = created.1["installationId"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let queued =
        verify_push_test_admission(router, owner, actor, workspace, workspace_b, client).await;
    // Revoke sau admission thật để kiểm rằng wake-up cũ không cấp quyền tạo intent hoặc gọi FCM.
    revoke_current_reader(owner, actor, workspace).await;
    assert!(!dispatch_one(store, vault, &accepted).await.unwrap());
    let revoked: (String, String, bool, i64) = sqlx::query_as(
        "SELECT d.state,d.diagnostic_reason_code,n.read_at IS NULL,count(a.attempt_number)
         FROM notifications n JOIN push_deliveries d USING(workspace_id,notification_id)
         LEFT JOIN push_delivery_attempts a USING(workspace_id,push_delivery_id)
         WHERE n.workspace_id=$1 AND n.notification_id=$2
         GROUP BY d.state,d.diagnostic_reason_code,n.read_at",
    )
    .bind(workspace)
    .bind(queued)
    .fetch_one(owner)
    .await
    .unwrap();
    assert_eq!(
        revoked,
        ("SUPPRESSED".into(), "WORKSPACE_UNAVAILABLE".into(), true, 0)
    );
}

/// Kiểm admission, replay, cap account A/B và status riêng, rồi trả Notification ID để kiểm dispatch.
async fn verify_push_test_admission(
    router: &Router,
    owner: &PgPool,
    actor: &Actor,
    workspace: Uuid,
    workspace_b: Uuid,
    client: Uuid,
) -> Uuid {
    let key = "batch3-push-test-valid-key";
    // Chặn audit trước lần admit đầu để kiểm cả receipt, cap và target rollback cùng transaction.
    sqlx::query("REVOKE INSERT(audit_event_id) ON public.audit_events FROM iot_repository_probe")
        .execute(owner)
        .await
        .unwrap();
    let failed = push_test_request(router, actor, workspace, client, key).await;
    sqlx::query("GRANT INSERT(audit_event_id) ON public.audit_events TO iot_repository_probe")
        .execute(owner)
        .await
        .unwrap();
    assert_eq!(failed.0, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(failed.2["error"]["code"], "AUDIT_UNAVAILABLE");
    let created = push_test_request(router, actor, workspace, client, key).await;
    assert_eq!(created.0, StatusCode::ACCEPTED);
    let replay = push_test_request(router, actor, workspace, client, key).await;
    assert_eq!(replay.0, StatusCode::ACCEPTED);
    assert_eq!(created.2, replay.2);
    let notification = created.2["notificationId"]
        .as_str()
        .unwrap()
        .parse::<Uuid>()
        .unwrap();
    let result: (String, Option<Uuid>, i64) = sqlx::query_as(
        "SELECT n.kind,n.event_id,count(d.push_delivery_id) FROM notifications n JOIN push_deliveries d
          USING(workspace_id,notification_id) WHERE n.workspace_id=$1 AND n.notification_id=$2 GROUP BY n.kind,n.event_id",
    ).bind(workspace).bind(notification).fetch_one(owner).await.unwrap();
    assert_eq!(result, ("PUSH_TEST".into(), None, 1));
    // Đối chiếu wake-up đã commit với đúng delivery của receipt, kể cả sau replay.
    let wakeups: Vec<(i32, Value, Uuid)> = sqlx::query_as(
        "SELECT o.payload_schema_version,o.payload,d.push_delivery_id
         FROM push_deliveries d JOIN outbox_events o ON
            o.workspace_id=d.workspace_id AND o.event_key='push-delivery:' || d.push_delivery_id::text
         JOIN outbox_consumptions c USING(outbox_event_id)
         WHERE d.workspace_id=$1 AND d.notification_id=$2
           AND o.event_type='PUSH_DELIVERY_QUEUED' AND c.consumer_code='PUSH_DELIVERY'",
    )
    .bind(workspace)
    .bind(notification)
    .fetch_all(owner)
    .await
    .unwrap();
    let [(schema_version, payload, delivery)] = wakeups.as_slice() else {
        panic!("expected exactly one push wake-up");
    };
    assert_eq!(*schema_version, 1);
    assert_eq!(
        *payload,
        json!({"workspaceId":workspace,"deliveryId":delivery})
    );
    let get = router
        .clone()
        .oneshot(
            Request::get(format!("/api/v1/notifications/{notification}"))
                .header("authorization", format!("Bearer {}", actor.token.expose()))
                .header("x-workspace-id", workspace.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get.status(), StatusCode::OK);
    let body: Value =
        serde_json::from_slice(&to_bytes(get.into_body(), 65_536).await.unwrap()).unwrap();
    assert_eq!(body["pushTestStatus"]["status"], "PENDING");
    assert_eq!(body["pushTestStatus"]["attemptCount"], 0);
    assert_eq!(body["readAt"], Value::Null);

    let mut tx = owner.begin().await.unwrap();
    sqlx::query("INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation) VALUES($1,$2,'USER',1)")
        .bind(workspace_b).bind(actor.user_id).execute(&mut *tx).await.unwrap();
    sqlx::query(
        "INSERT INTO membership_grants(workspace_id,user_id,grant_generation) VALUES($1,$2,1)",
    )
    .bind(workspace_b)
    .bind(actor.user_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query("INSERT INTO workspace_notification_preferences(workspace_id,user_id,enabled,minimum_severity)
        VALUES($1,$2,true,'INFO')").bind(workspace_b).bind(actor.user_id).execute(&mut *tx).await.unwrap();
    tx.commit().await.unwrap();
    let limited = push_test_request(router, actor, workspace_b, client, key).await;
    assert_eq!(limited.0, StatusCode::TOO_MANY_REQUESTS);
    assert!(
        (1..=60).contains(
            &limited.1["retry-after"]
                .to_str()
                .unwrap()
                .parse::<i64>()
                .unwrap()
        )
    );
    assert_eq!(limited.2["error"]["code"], "RATE_LIMITED");
    notification
}

/// Enviar somente client installation ID, workspace e key não secreta pela API fixture de teste.
async fn push_test_request(
    router: &Router,
    actor: &Actor,
    workspace: Uuid,
    installation: Uuid,
    key: &str,
) -> (StatusCode, axum::http::HeaderMap, Value) {
    let response = router
        .clone()
        .oneshot(
            Request::post("/api/v1/me/push-test")
                .header("authorization", format!("Bearer {}", actor.token.expose()))
                .header("x-workspace-id", workspace.to_string())
                .header("idempotency-key", key)
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({"installationId":installation}).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    let (head, body) = response.into_parts();
    let json = serde_json::from_slice(&to_bytes(body, 65_536).await.unwrap()).unwrap();
    (head.status, head.headers, json)
}

/// Publica somente loopback com login real e credencial sintética recebida por stdin privado.
async fn serve_batch3(
    router: Router,
    owner: &PgPool,
    fixtures: &Fixtures,
    workspace_b: Uuid,
    config: ServeConfig,
) {
    use std::io::Write;
    let listener = tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, config.port))
        .await
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    let verifier = PasswordService::default()
        .hash(config.password)
        .await
        .unwrap();
    let workspace = fixtures.user_workspace_id;
    let personas = [
        (&fixtures.actor_a, "batch3-member@example.invalid"),
        (&fixtures.actor_c, "batch3-admin@example.invalid"),
        (&fixtures.actor_b, "batch3-foreign@example.invalid"),
    ];
    // Chỉ đổi tài khoản của fixture dùng chung User, session và policy login thật.
    for (actor, email) in personas {
        sqlx::query("UPDATE users SET email_normalized=$2,password_hash=$3 WHERE user_id=$1")
            .bind(actor.user_id)
            .bind(email)
            .bind(&verifier)
            .execute(owner)
            .await
            .unwrap();
    }
    seed_batch3_reads(owner, fixtures).await;
    // Audit lấy provenance từ writer thật, không dựng row audit từ fixture.
    let mut transaction = owner.begin().await.unwrap();
    let marker = Uuid::new_v4();
    sqlx::query("INSERT INTO workspaces(workspace_id,name,created_by_user_id) VALUES($1,'Batch 3 foreign workspace',$2)")
        .bind(marker).bind(fixtures.actor_b.user_id).execute(&mut *transaction).await.unwrap();
    sqlx::query("INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation) VALUES($1,$2,'ADMIN',1)")
        .bind(marker).bind(fixtures.actor_b.user_id).execute(&mut *transaction).await.unwrap();
    sqlx::query(
        "INSERT INTO membership_grants(workspace_id,user_id,grant_generation) VALUES($1,$2,1)",
    )
    .bind(marker)
    .bind(fixtures.actor_b.user_id)
    .execute(&mut *transaction)
    .await
    .unwrap();
    transaction.commit().await.unwrap();

    let scoped = format!("http://127.0.0.1:{port}");
    println!(
        "BATCH3_HTTP_READY {}",
        json!({
            "url":scoped,"webOrigin":config.web_origin,"workspaceA":workspace,"workspaceB":workspace_b,
            "personas":{"member":"batch3-member@example.invalid","admin":"batch3-admin@example.invalid","foreign":"batch3-foreign@example.invalid"},
        })
    );
    std::io::stdout().flush().unwrap();
    axum::serve(
        listener,
        router.layer(axum::middleware::from_fn(restrict_fixture_host)),
    )
    .await
    .unwrap();
}

/// Từ chối Host ngoài loopback để DNS rebinding không biến fixture thành HTTP công khai.
async fn restrict_fixture_host(
    request: Request<Body>,
    next: axum::middleware::Next,
) -> axum::response::Response {
    use axum::response::IntoResponse;
    let host = request
        .headers()
        .get("host")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<axum::http::uri::Authority>().ok());
    if !host.is_some_and(|value| {
        matches!(value.host(), "localhost" | "127.0.0.1") || value.as_str() == "10.0.2.2:8443"
    }) {
        return StatusCode::MISDIRECTED_REQUEST.into_response();
    }
    next.run(request).await
}

/// Kiểm registration first-create, replay, generation guard và DELETE với Android bearer thật của fixture.
async fn verify_installation(router: &Router, owner: &PgPool, actor: &Actor) {
    let client_id = Uuid::new_v4();
    let synthetic = generate_token();
    let body = json!({"installationId":client_id,"platform":"ANDROID","appVersion":"1.0.0",
        "permissionStatus":"GRANTED","token":synthetic.expose(),"installationSequence":1});
    let path = "/api/v1/me/push-installations";
    let created = installation_request(router, actor, "POST", path, None, Some(&body)).await;
    assert_eq!(created.0, StatusCode::CREATED);
    let id = created.1["id"].as_str().unwrap();
    assert_ne!(id, client_id.to_string());
    let possession = created.1["installationProof"].as_str().unwrap();
    assert_eq!(possession.len(), 43);
    assert!(created.1.get("token").is_none());
    assert_eq!(
        installation_request(router, actor, "POST", path, None, Some(&body))
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let replay =
        installation_request(router, actor, "POST", path, Some(possession), Some(&body)).await;
    assert_eq!(replay.0, StatusCode::OK);
    assert!(replay.1.get("installationProof").is_none());
    let id_path = format!("{path}/{id}");
    let patch = json!({"installationSequence":2,"permissionStatus":"DENIED"});
    let disabled = installation_request(
        router,
        actor,
        "PATCH",
        &id_path,
        Some(possession),
        Some(&patch),
    )
    .await;
    assert_eq!(disabled.0, StatusCode::OK);
    assert_eq!(disabled.1["permissionStatus"], "DENIED");
    assert_eq!(disabled.1["enabled"], false);
    assert_eq!(
        installation_request(router, actor, "POST", path, Some(possession), Some(&body))
            .await
            .1["error"]["code"],
        "PUSH_INSTALLATION_STALE_UPDATE"
    );
    let conflicting = json!({"installationSequence":2,"permissionStatus":"GRANTED"});
    assert_eq!(
        installation_request(
            router,
            actor,
            "PATCH",
            &id_path,
            Some(possession),
            Some(&conflicting)
        )
        .await
        .1["error"]["code"],
        "PUSH_INSTALLATION_SEQUENCE_CONFLICT"
    );
    for _ in 0..2 {
        assert_eq!(
            installation_request(router, actor, "DELETE", &id_path, None, None)
                .await
                .0,
            StatusCode::NO_CONTENT
        );
    }
    let replay = installation_request(
        router,
        actor,
        "PATCH",
        &id_path,
        Some(possession),
        Some(&patch),
    )
    .await;
    assert_eq!(replay.1["enabled"], false);
    // Kiểm token đã được bảo vệ bằng key version fixture, không đọc hoặc in ciphertext/digest.
    let sealed: bool = sqlx::query_scalar("SELECT token_ciphertext IS NOT NULL AND token_digest IS NOT NULL AND
          encryption_key_reference='batch3-fixture-v1' AND registration_disabled AND binding_generation=2
          FROM push_installations WHERE client_installation_id=$1")
        .bind(client_id).fetch_one(owner).await.unwrap();
    assert!(sealed);
}

/// Gọi API installation bằng bearer, giữ capability trong memory của fixture và đọc response đã lọc.
async fn installation_request(
    router: &Router,
    actor: &Actor,
    verb: &str,
    path: &str,
    proof: Option<&str>,
    body: Option<&Value>,
) -> (StatusCode, Value) {
    let mut request = Request::builder()
        .method(verb)
        .uri(path)
        .header("authorization", format!("Bearer {}", actor.token.expose()));
    if let Some(proof) = proof {
        request = request.header("x-installation-proof", proof);
    }
    let body = if let Some(value) = body {
        request = request.header("content-type", "application/json");
        Body::from(value.to_string())
    } else {
        Body::empty()
    };
    let response = router
        .clone()
        .oneshot(request.body(body).unwrap())
        .await
        .unwrap();
    let (parts, body) = response.into_parts();
    assert_eq!(parts.headers["cache-control"], "no-store");
    let bytes = to_bytes(body, 65_536).await.unwrap();
    let value = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap()
    };
    (parts.status, value)
}

/**
 * Gọi read model bằng cookie hiện hành, giữ header để kiểm coverage audit và cache boundary.
 * Input: router/actor fixture cùng workspace và path; Output: status, header, JSON đã xác thực.
 */
async fn scoped_get(
    router: &Router,
    actor: &Actor,
    workspace_id: Uuid,
    path: &str,
) -> (StatusCode, axum::http::HeaderMap, Value) {
    let response = router
        .clone()
        .oneshot(
            Request::get(path)
                .header("cookie", format!("iot_session={}", actor.token.expose()))
                .header("x-auth-context-id", actor.auth_context_id.to_string())
                .header("x-workspace-id", workspace_id.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let (head, body) = response.into_parts();
    assert_eq!(head.headers["cache-control"], "no-store");
    let value = serde_json::from_slice(&to_bytes(body, 65_536).await.unwrap()).unwrap();
    (head.status, head.headers, value)
}

/// Kiểm provenance, scope, cursor/replay và redaction trên data thật trong owned PostgreSQL, không chạy producer.
async fn verify_batch3_reads(
    router: &Router,
    owner: &PgPool,
    fixtures: &Fixtures,
    other_workspace: Uuid,
) {
    let workspace = fixtures.user_workspace_id;
    let user = &fixtures.actor_a;
    let admin = &fixtures.actor_c;
    let (event_id, notification_id, delivery_id) = seed_batch3_reads(owner, fixtures).await;
    verify_batch3_read_projections(
        router,
        workspace,
        other_workspace,
        user,
        admin,
        event_id,
        notification_id,
        delivery_id,
    )
    .await;
}

/// Seed bản ghi synthetic có nguồn/quyền rõ ràng, dùng chung cho provider kiểm thử và server loopback.
async fn seed_batch3_reads(owner: &PgPool, fixtures: &Fixtures) -> (Uuid, Uuid, Uuid) {
    let workspace = fixtures.user_workspace_id;
    let user = &fixtures.actor_a;
    let rule_id = Uuid::new_v4();
    let event_id = Uuid::new_v4();
    let notification_id = Uuid::new_v4();
    let delivery_id = Uuid::new_v4();
    let installation_id = Uuid::new_v4();
    // Seed hai Event hợp lệ của rule owner, hai mục inbox chính chủ và delivery có metadata duyệt.
    sqlx::query("INSERT INTO rules(workspace_id,rule_id,owner_user_id,name) VALUES($1,$2,$3,'Fixture rule')")
        .bind(workspace).bind(rule_id).bind(user.user_id).execute(owner).await.unwrap();
    for (event, notification) in [
        (event_id, notification_id),
        (Uuid::new_v4(), Uuid::new_v4()),
    ] {
        seed_warning_event(owner, workspace, rule_id, event).await;
        sqlx::query("INSERT INTO notifications(workspace_id,notification_id,recipient_user_id,kind,event_id,target_type,created_at)
              VALUES($1,$2,$3,'EVENT',$4,'EVENT',clock_timestamp())")
            .bind(workspace).bind(notification).bind(user.user_id).bind(event).execute(owner).await.unwrap();
    }
    sqlx::query("INSERT INTO push_installations(installation_id,installation_proof_digest,platform,permission_state,
          active_user_id,active_session_id,binding_generation)
          SELECT $1,decode(repeat('ab',32),'hex'),'ANDROID','DENIED',user_id,session_id,1 FROM sessions WHERE user_id=$2")
        .bind(installation_id).bind(user.user_id).execute(owner).await.unwrap();
    sqlx::query("INSERT INTO push_deliveries(workspace_id,push_delivery_id,notification_id,installation_id,recipient_user_id,
          binding_generation,created_at,expires_at,diagnostic_revision,diagnostic_updated_at)
          SELECT workspace_id,$3,notification_id,$4,recipient_user_id,1,created_at,created_at+interval '1 hour',1,created_at
          FROM notifications WHERE workspace_id=$1 AND notification_id=$2")
        .bind(workspace).bind(notification_id).bind(delivery_id).bind(installation_id).execute(owner).await.unwrap();
    (event_id, notification_id, delivery_id)
}

/**
 * Tạo Event WARNING có provenance đầy đủ cho Inbox và kiểm ngưỡng preference.
 * Input
 * Param: owner — pool có quyền seed trên PostgreSQL dùng một lần.
 * Param: workspace — workspace sở hữu Event và Rule.
 * Param: rule — Rule đã lưu để xác minh quyền đọc nguồn.
 * Param: event — ID Event synthetic, dùng cả cho episode key duy nhất.
 */
async fn seed_warning_event(owner: &PgPool, workspace: Uuid, rule: Uuid, event: Uuid) {
    // Bind ID theo workspace và ghi provenance hợp lệ để không đi tắt guard của Notification.
    sqlx::query(
        "INSERT INTO events(workspace_id,event_id,source_kind,source_rule_id,episode_key,severity,
          title,safe_message,created_at,wire_event_type,wire_payload_digest,wire_updated_at)
          VALUES($1,$2,'RULE',$3,$4,'WARNING','Fixture title','Fixture message',clock_timestamp(),
                 'RULE_NOTIFICATION',decode(repeat('ab',32),'hex'),clock_timestamp())",
    )
    .bind(workspace)
    .bind(event)
    .bind(rule)
    .bind(format!("fixture:{event}"))
    .execute(owner)
    .await
    .unwrap();
}

/// Kiểm quyền, cursor và wire từ cùng các bản ghi fixture đã commit.
async fn verify_batch3_read_projections(
    router: &Router,
    workspace: Uuid,
    other_workspace: Uuid,
    user: &Actor,
    admin: &Actor,
    event_id: Uuid,
    notification_id: Uuid,
    delivery_id: Uuid,
) {
    let inbox = scoped_get(router, user, workspace, "/api/v1/notifications?limit=1").await;
    assert_eq!(inbox.0, StatusCode::OK);
    let cursor = inbox.2["nextCursor"].as_str().unwrap();
    assert_eq!(inbox.2["items"].as_array().unwrap().len(), 1);
    let next = scoped_get(
        router,
        user,
        workspace,
        &format!("/api/v1/notifications?limit=1&cursor={cursor}"),
    )
    .await;
    assert_eq!(next.0, StatusCode::OK);
    assert_ne!(
        next.2["items"][0]["notificationId"],
        inbox.2["items"][0]["notificationId"]
    );
    assert_eq!(
        scoped_get(
            router,
            user,
            other_workspace,
            &format!("/api/v1/notifications?limit=1&cursor={cursor}")
        )
        .await
        .2["error"]["code"],
        "CURSOR_INVALID"
    );
    assert!(
        scoped_get(router, admin, workspace, "/api/v1/notifications")
            .await
            .2["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let detail_path = format!("/api/v1/notifications/{notification_id}");
    assert_eq!(
        scoped_get(router, admin, workspace, &detail_path).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        scoped_get(router, user, workspace, &detail_path).await.2["readAt"],
        Value::Null
    );
    assert_eq!(
        scoped_get(router, user, workspace, "/api/v1/events")
            .await
            .2["items"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert!(
        scoped_get(router, admin, workspace, "/api/v1/events")
            .await
            .2["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let event_path = format!("/api/v1/events/{event_id}");
    assert_eq!(
        scoped_get(router, user, workspace, &event_path).await.2["state"],
        "OPEN"
    );
    assert_eq!(
        scoped_get(router, admin, workspace, &event_path).await.0,
        StatusCode::NOT_FOUND
    );

    assert_eq!(
        scoped_get(router, user, workspace, "/api/v1/push-deliveries")
            .await
            .0,
        StatusCode::FORBIDDEN
    );
    let diagnostics = scoped_get(
        router,
        admin,
        workspace,
        "/api/v1/push-deliveries?status=PENDING",
    )
    .await;
    assert_eq!(diagnostics.0, StatusCode::OK);
    let delivery = &diagnostics.2["items"][0];
    assert_eq!(delivery["deliveryId"], delivery_id.to_string());
    assert_eq!(delivery["attempts"], json!([]));
    for private in [
        "recipientId",
        "notificationId",
        "installationId",
        "token",
        "sessionId",
        "providerMessageId",
    ] {
        assert!(delivery.get(private).is_none());
    }
    assert_eq!(
        scoped_get(router, user, workspace, "/api/v1/audit-logs")
            .await
            .0,
        StatusCode::FORBIDDEN
    );
    let audit = scoped_get(router, admin, workspace, "/api/v1/audit-logs").await;
    assert_eq!(audit.0, StatusCode::OK);
    assert_eq!(audit.1["x-audit-coverage"], "verified-batch3-http-v1");
    assert_eq!(audit.2["items"].as_array().unwrap().len(), 2);
    assert!(audit.2["items"].as_array().unwrap().iter().all(|row| {
        row["action"] == "WORKSPACE_PUSH_PREFERENCE_CHANGED" && row.get("redactedDiff").is_none()
    }));
    let csrf = csrf_token(router, user).await;
    let admin_csrf = csrf_token(router, admin).await;
    let read_path = format!("{detail_path}/read");
    assert_eq!(
        notification_read(router, admin, &admin_csrf, workspace, &read_path)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let (first, duplicate) = tokio::join!(
        notification_read(router, user, &csrf, workspace, &read_path),
        notification_read(router, user, &csrf, workspace, &read_path),
    );
    assert_eq!(first.0, StatusCode::OK);
    assert_eq!(first, duplicate);
    assert_eq!(first.1["revision"], 2);
    assert_ne!(first.1["readAt"], Value::Null);
    assert_eq!(
        scoped_get(router, user, workspace, &event_path).await.2["state"],
        "OPEN"
    );
    let read_audit = scoped_get(
        router,
        admin,
        workspace,
        "/api/v1/audit-logs?action=NOTIFICATION_READ",
    )
    .await;
    assert_eq!(read_audit.2["items"].as_array().unwrap().len(), 1);
}

/// Gọi explicit read qua cùng Web context, dùng body rỗng và giữ result để kiểm idempotency.
async fn notification_read(
    router: &Router,
    actor: &Actor,
    csrf: &str,
    workspace: Uuid,
    path: &str,
) -> (StatusCode, Value) {
    let response = router
        .clone()
        .oneshot(
            Request::post(path)
                .header("cookie", format!("iot_session={}", actor.token.expose()))
                .header("origin", "https://workspace.example.invalid")
                .header("x-auth-context-id", actor.auth_context_id.to_string())
                .header("x-csrf-token", csrf)
                .header("x-workspace-id", workspace.to_string())
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let (head, body) = response.into_parts();
    let value = serde_json::from_slice(&to_bytes(body, 65_536).await.unwrap()).unwrap();
    (head.status, value)
}
