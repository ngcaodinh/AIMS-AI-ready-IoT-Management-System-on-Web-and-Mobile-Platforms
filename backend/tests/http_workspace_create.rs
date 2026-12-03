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
