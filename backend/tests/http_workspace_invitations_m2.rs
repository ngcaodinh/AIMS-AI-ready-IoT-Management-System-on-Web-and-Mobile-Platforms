#![cfg(feature = "http-server")]
//! Fixture M2 chạy auth router thật với role PostgreSQL riêng trong cluster dùng một lần.

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Method, Request, StatusCode},
};
use iot_platform_backend::http::{HttpState, auth_router};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{
    ConnectOptions, PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use std::{io::Read, time::Duration};
use tower::ServiceExt;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Fixture {
    port: u16,
    runtime_password: String,
    observer_password: String,
    admin_token: String,
    web_token: String,
    web_context: Uuid,
    member_token: String,
    foreign_token: String,
    workspace: Uuid,
    used_invite: Uuid,
    clock_invite: Uuid,
    materialized_invite: Uuid,
    receipt: Uuid,
    other_receipt: Uuid,
    key: String,
    email: String,
    signing_key: [u8; 32],
}

/**
 * Chỉ mở loopback tới cluster fixture và attest role trên mọi checkout vật lý của pool.
 * Input
 * Param: port — cổng bridge riêng đã được runner cấp.
 * Param: role — role runtime hoặc observer cố định của test.
 * Param: password — SCRAM fixture từ private stdin.
 * Output: pool bị từ chối nếu database, role hoặc flag PostgreSQL không khớp.
 */
async fn verified_pool(port: u16, role: &'static str, password: &str) -> PgPool {
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(port)
        .username(role)
        .password(password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("iot-invitation-m2-fixture")
        .disable_statement_logging();
    PgPoolOptions::new()
        .max_connections(2)
        .acquire_timeout(Duration::from_secs(5))
        .after_connect(move |connection, _| {
            Box::pin(async move {
                let allowed: bool = sqlx::query_scalar(
                    "SELECT current_user::text=$1 AND session_user::text=$1
                         AND current_database()='iot_platform_lab' AND pg_backend_pid()>0
                         AND current_setting('server_version_num')::integer=170011
                         AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls OR rolreplication OR rolinherit)
                         AND NOT EXISTS(SELECT 1 FROM pg_auth_members WHERE member=pg_roles.oid)
                         AND NOT EXISTS(SELECT 1 FROM pg_class WHERE relowner=pg_roles.oid
                             AND relnamespace='public'::regnamespace)
                     FROM pg_roles WHERE rolname::text=$1",
                )
                .bind(role)
                .fetch_one(connection)
                .await?;
                if allowed {
                    Ok(())
                } else {
                    Err(sqlx::Error::Protocol("M2 disposable role attestation failed".into()))
                }
            })
        })
        .connect_with(options)
        .await
        .expect("connect with authenticated M2 fixture role")
}

/**
 * Thử quyền được cấp và quyền cấm trên một checkout thật của pool được đưa vào router.
 * Input
 * Param: pool — pool fixture đã attest danh tính.
 * Param: allowed — câu SQL rỗng phải được cấp quyền.
 * Param: denied — câu SQL rỗng phải bị PostgreSQL từ chối 42501.
 */
async fn acl_canary(pool: &PgPool, allowed: &str, denied: &[&str]) {
    let mut connection = pool.acquire().await.expect("checkout for ACL canary");
    let mut transaction = sqlx::Connection::begin(&mut *connection)
        .await
        .expect("begin canary");
    sqlx::query(allowed)
        .execute(&mut *transaction)
        .await
        .expect("allowed ACL canary");
    for statement in denied {
        sqlx::query("SAVEPOINT m2_canary")
            .execute(&mut *transaction)
            .await
            .expect("canary savepoint");
        let denied = sqlx::query(statement).execute(&mut *transaction).await;
        assert!(
            matches!(denied, Err(sqlx::Error::Database(ref error)) if error.code().as_deref()==Some("42501")),
            "PostgreSQL must deny the canary with 42501"
        );
        sqlx::query("ROLLBACK TO SAVEPOINT m2_canary")
            .execute(&mut *transaction)
            .await
            .expect("rollback canary");
        sqlx::query("RELEASE SAVEPOINT m2_canary")
            .execute(&mut *transaction)
            .await
            .expect("release canary");
    }
    transaction
        .rollback()
        .await
        .expect("close canary transaction");
}

/**
 * Gửi request như mobile bearer tới router thật, giữ bí mật ngoài output lỗi.
 * Input
 * Param: router — composition HTTP dùng runtime fixture pool.
 * Param: method — thao tác trên collection hoặc invitation.
 * Param: path — path fixture, invitation ID chỉ là metadata.
 * Param: token — session bearer synthetic.
 * Param: header — tùy chọn key hoặc If-Match của ca thử.
 * Param: body — JSON hoặc zero byte theo contract.
 * Output: status và JSON, tất cả response phải no-store, 204 phải rỗng.
 */
async fn request(
    router: &Router,
    method: Method,
    path: &str,
    token: &str,
    header: Option<(&str, &str)>,
    body: Body,
) -> (StatusCode, Value) {
    let mut builder = Request::builder()
        .method(method)
        .uri(path)
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json");
    if let Some((name, value)) = header {
        builder = builder.header(name, value);
    }
    dispatch(router, builder.body(body).expect("M2 fixture request")).await
}

/// Chạy request trên router thật, gom response giới hạn và kiểm cache/bodyless.
async fn dispatch(router: &Router, request: Request<Body>) -> (StatusCode, Value) {
    let response = router
        .clone()
        .oneshot(request)
        .await
        .expect("M2 auth router response");
    let status = response.status();
    assert_eq!(response.headers()["cache-control"], "no-store");
    let bytes = to_bytes(response.into_body(), 32_768)
        .await
        .expect("bounded response");
    if status == StatusCode::NO_CONTENT {
        assert!(bytes.is_empty());
        (status, Value::Null)
    } else {
        (
            status,
            serde_json::from_slice(&bytes).expect("M2 JSON response"),
        )
    }
}

/**
 * Kiểm status và error code theo oracle M2, không in chi tiết response có thể chứa dữ liệu nhạy cảm.
 * Input
 * Param: response — status/body từ auth router.
 * Param: status — HTTP status theo contract.
 * Param: code — mã wire đã pin.
 */
#[track_caller]
fn assert_error(response: (StatusCode, Value), status: u16, code: &str) {
    assert_eq!(response.0.as_u16(), status);
    assert!(
        response.1["error"]["code"].as_str() == Some(code),
        "M2 error code mismatch"
    );
    assert!(response.1["error"]["correlationId"].as_str().is_some());
}

/// Đọc profile synthetic từ private stdin, không giữ bản JSON thô hoặc in credentials.
fn fixture_from_stdin() -> Fixture {
    let mut input = String::new();
    std::io::stdin()
        .read_to_string(&mut input)
        .expect("read private M2 profile");
    serde_json::from_str(&input).expect("decode private M2 profile")
}

/**
 * Đọc bằng chứng expiry với observer hiện có; chỉ trả timestamp, revision và audit count.
 * Input
 * Param: observer — pool chỉ đọc.
 * Param: fixture — workspace và invitation đã materialize expiry.
 */
async fn materialized_state(
    observer: &PgPool,
    fixture: &Fixture,
) -> (chrono::DateTime<chrono::Utc>, i64, bool, i64) {
    sqlx::query_as(
        "SELECT expired_at,revision,revoked_at IS NOT NULL,
                (SELECT count(*) FROM public.audit_events WHERE workspace_id=$1
                 AND resource_id=$2::uuid::text AND event_type='INVITATION_REVOKED')
         FROM public.workspace_invitations
         WHERE workspace_id=$1 AND invitation_id=$2 AND used_at IS NULL",
    )
    .bind(fixture.workspace)
    .bind(fixture.materialized_invite)
    .fetch_one(observer)
    .await
    .expect("observe materialized expiry")
}

/**
 * Ép INSERT audit bị từ chối trong đúng runtime pool; revoke phải rollback revision và giữ expiry.
 * Output: 503 với current CAS, 412 với stale CAS, observer không thấy audit hoặc mutation.
 */
#[tokio::test]
#[ignore = "requires the disposable runner to temporarily deny one audit column"]
async fn invitation_m2_materialized_audit_rollback() {
    let fixture = fixture_from_stdin();
    let runtime = verified_pool(fixture.port, "iot_runtime", &fixture.runtime_password).await;
    let observer = verified_pool(fixture.port, "iot_m2_observer", &fixture.observer_password).await;
    acl_canary(
        &runtime,
        "UPDATE public.workspace_invitations SET revoked_at=NULL WHERE FALSE",
        &["INSERT INTO public.audit_events(redacted_diff) SELECT '{}'::jsonb WHERE FALSE"],
    )
    .await;
    let before = materialized_state(&observer, &fixture).await;
    assert_eq!((before.1, before.2, before.3), (1, false, 0));
    let router = auth_router(
        HttpState::new(
            runtime.clone(),
            fixture.signing_key,
            "https://m2.example.invalid",
        )
        .await
        .expect("compose M2 rollback runtime pool"),
    );
    let path = format!(
        "/api/v1/workspaces/{}/invitations/{}",
        fixture.workspace, fixture.materialized_invite
    );
    for (revision, status, code) in [
        (r#""2""#, 412, "VERSION_CONFLICT"),
        (r#""1""#, 503, "SERVICE_UNAVAILABLE"),
    ] {
        assert_error(
            request(
                &router,
                Method::DELETE,
                &path,
                &fixture.admin_token,
                Some(("if-match", revision)),
                Body::empty(),
            )
            .await,
            status,
            code,
        );
    }
    assert_eq!(before, materialized_state(&observer, &fixture).await);
    drop(router);
    observer.close().await;
    runtime.close().await;
}

/**
 * Chạy HTTP M2 với fixture PostgreSQL disposable, observer chỉ đọc và owner seed ngoài test process.
 * Output: chứng minh ACL, create/replay, scope và revoke CAS đã có oracle.
 */
#[tokio::test]
#[ignore = "requires the M2 disposable runner and private stdin"]
async fn invitation_m2_runtime_fixture() {
    let fixture = fixture_from_stdin();
    let runtime = verified_pool(fixture.port, "iot_runtime", &fixture.runtime_password).await;
    let observer = verified_pool(fixture.port, "iot_m2_observer", &fixture.observer_password).await;
    acl_canary(
        &runtime,
        "UPDATE public.workspace_idempotency_records SET response_status=NULL WHERE FALSE",
        &[
            "DELETE FROM public.workspace_idempotency_records WHERE FALSE",
            "UPDATE public.workspace_idempotency_records SET route_key='OTHER' WHERE FALSE",
            "SELECT token_digest FROM public.workspace_invitations WHERE FALSE",
            "UPDATE public.workspace_invitations SET used_at=NULL WHERE FALSE",
            "UPDATE public.workspace_invitations SET revision=1 WHERE FALSE",
            "SELECT event_type FROM public.audit_events WHERE FALSE",
        ],
    )
    .await;
    acl_canary(
        &observer,
        "SELECT invitation_id FROM public.workspace_invitations WHERE FALSE",
        &["UPDATE public.workspace_invitations SET revoked_at=NULL WHERE FALSE"],
    )
    .await;

    let router = auth_router(
        HttpState::new(
            runtime.clone(),
            fixture.signing_key,
            "https://m2.example.invalid",
        )
        .await
        .expect("compose M2 runtime HTTP pool"),
    );
    let collection = format!("/api/v1/workspaces/{}/invitations", fixture.workspace);
    for token in [&fixture.member_token, &fixture.foreign_token] {
        assert_error(
            request(
                &router,
                Method::GET,
                &collection,
                token,
                None,
                Body::empty(),
            )
            .await,
            403,
            "FORBIDDEN",
        );
    }
    // Web Origin sai bị từ chối ở GET; context sai vẫn thắng Origin và mọi mutation guard.
    for (method, path, context, status, code) in [
        (
            Method::GET,
            collection.clone(),
            fixture.web_context,
            403,
            "CSRF_INVALID",
        ),
        (
            Method::GET,
            collection.clone(),
            Uuid::nil(),
            409,
            "AUTH_CONTEXT_MISMATCH",
        ),
        (
            Method::POST,
            collection.clone(),
            Uuid::nil(),
            409,
            "AUTH_CONTEXT_MISMATCH",
        ),
        (
            Method::DELETE,
            format!("{collection}/{}", fixture.used_invite),
            Uuid::nil(),
            409,
            "AUTH_CONTEXT_MISMATCH",
        ),
    ] {
        let hostile = Request::builder()
            .method(method)
            .uri(path)
            .header("cookie", format!("iot_session={}", fixture.web_token))
            .header("x-auth-context-id", context.to_string())
            .header("origin", "https://foreign.example.invalid")
            .body(Body::empty())
            .expect("Web invitation guard request");
        assert_error(dispatch(&router, hostile).await, status, code);
    }
    assert_error(
        request(
            &router,
            Method::GET,
            &collection,
            &fixture.admin_token,
            Some(("origin", "https://foreign.example.invalid")),
            Body::empty(),
        )
        .await,
        403,
        "CSRF_INVALID",
    );

    // Receipt owner seed đã hết hạn; runtime không có DELETE, create phải đi qua scoped upsert.
    let body = json!({"email":fixture.email,"role":"USER"}).to_string();
    let (status, created) = request(
        &router,
        Method::POST,
        &collection,
        &fixture.admin_token,
        Some(("idempotency-key", &fixture.key)),
        Body::from(body.clone()),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let issued = Uuid::parse_str(created["invitation"]["id"].as_str().expect("invitation ID"))
        .expect("UUID invitation ID");
    let token = created["invitationToken"]
        .as_str()
        .expect("one-time invitation token");
    assert_eq!(token.len(), 43);
    let (status, replay) = request(
        &router,
        Method::POST,
        &collection,
        &fixture.admin_token,
        Some(("idempotency-key", &fixture.key)),
        Body::from(body),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(replay["invitation"] == created["invitation"]);
    assert!(replay["secretAvailable"] == false && replay.get("invitationToken").is_none());
    for (key, role, code) in [
        ("m2-independent-intent", "USER", "INVITATION_EXISTS"),
        (fixture.key.as_str(), "ADMIN", "IDEMPOTENCY_CONFLICT"),
    ] {
        assert_error(
            request(
                &router,
                Method::POST,
                &collection,
                &fixture.admin_token,
                Some(("idempotency-key", key)),
                Body::from(json!({"email":fixture.email,"role":role}).to_string()),
            )
            .await,
            409,
            code,
        );
    }
    let (status, page) = request(
        &router,
        Method::GET,
        &collection,
        &fixture.admin_token,
        None,
        Body::empty(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(page["items"] == json!([created["invitation"]]));
    assert!(!page.to_string().contains(token));

    let used = format!("{collection}/{}", fixture.used_invite);
    for (header, code, status) in [
        (None, "PRECONDITION_REQUIRED", 428),
        (Some("\"9223372036854775808\""), "INVALID_IF_MATCH", 400),
        (Some("\"9223372036854775807\""), "VERSION_CONFLICT", 412),
        (Some("\"1\""), "INVALID_TRANSITION", 409),
    ] {
        let response = request(
            &router,
            Method::DELETE,
            &used,
            &fixture.admin_token,
            header.map(|value| ("if-match", value)),
            Body::empty(),
        )
        .await;
        if status == 409 {
            assert!(response.1["error"]["message"] == "Không thể thu hồi lời mời đã được sử dụng.");
            assert!(response.1["error"]["details"] == json!({}));
        }
        assert_error(response, status, code);
    }
    let clock = format!("{collection}/{}", fixture.clock_invite);
    assert_eq!(
        request(
            &router,
            Method::DELETE,
            &clock,
            &fixture.admin_token,
            Some(("if-match", "\"1\"")),
            Body::empty()
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        request(
            &router,
            Method::DELETE,
            &clock,
            &fixture.admin_token,
            Some(("if-match", "\"2\"")),
            Body::empty()
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );

    // Hai CAS cùng revision trên expiry đã ghi: một 204, một stale 412 và audit đúng một lần.
    let materialized = format!("{collection}/{}", fixture.materialized_invite);
    let materialized_before = materialized_state(&observer, &fixture).await;
    assert_eq!(
        (
            materialized_before.1,
            materialized_before.2,
            materialized_before.3
        ),
        (1, false, 0)
    );
    let (left, right) = tokio::join!(
        request(
            &router,
            Method::DELETE,
            &materialized,
            &fixture.admin_token,
            Some(("if-match", r#""1""#)),
            Body::empty()
        ),
        request(
            &router,
            Method::DELETE,
            &materialized,
            &fixture.admin_token,
            Some(("if-match", r#""1""#)),
            Body::empty()
        ),
    );
    if left.0 == StatusCode::NO_CONTENT {
        assert_error(right, 412, "VERSION_CONFLICT");
    } else {
        assert_eq!(right.0, StatusCode::NO_CONTENT);
        assert_error(left, 412, "VERSION_CONFLICT");
    }
    assert_eq!(
        request(
            &router,
            Method::DELETE,
            &materialized,
            &fixture.admin_token,
            Some(("if-match", r#""2""#)),
            Body::empty()
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        materialized_state(&observer, &fixture).await,
        (materialized_before.0, 2, true, 1)
    );

    // Observer kiểm receipt, khóa tenant và một audit cho mỗi mutation, không có quyền seed.
    let observed: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM public.workspace_idempotency_records
             WHERE workspace_id=$1 AND idempotency_record_id=$2 AND route_key='INVITATION_CREATE_V1'
             AND state='COMPLETED' AND response_status=201
             AND sanitized_result=jsonb_build_object('workspaceId',$1::uuid::text,'invitationId',$4::uuid::text))
         AND EXISTS(SELECT 1 FROM public.workspace_idempotency_records
             WHERE workspace_id=$1 AND idempotency_record_id=$3 AND route_key='MEMBER_CREATE_V1'
             AND sanitized_result=jsonb_build_object('kind','fixture'))
         AND (SELECT count(*)=1 FROM public.audit_events WHERE workspace_id=$1
             AND resource_id=$4::uuid::text AND event_type='INVITATION_CREATED')
         AND (SELECT count(*)=1 FROM public.audit_events WHERE workspace_id=$1
             AND resource_id=$5::uuid::text AND event_type='INVITATION_REVOKED')
         AND EXISTS(SELECT 1 FROM public.workspace_invitations WHERE workspace_id=$1
             AND invitation_id=$5 AND revision=2 AND revoked_at IS NOT NULL AND expired_at IS NULL)
         AND EXISTS(SELECT 1 FROM public.workspace_invitations WHERE workspace_id=$1
             AND invitation_id=$6 AND revision=1 AND used_at IS NOT NULL AND revoked_at IS NULL)",
    ).bind(fixture.workspace).bind(fixture.receipt).bind(fixture.other_receipt).bind(issued)
     .bind(fixture.clock_invite).bind(fixture.used_invite)
     .fetch_one(&observer).await.expect("read redacted M2 database evidence");
    assert!(observed, "M2 persisted evidence mismatch");
    drop(router);
    observer.close().await;
    runtime.close().await;
}

/// Đọc projection receipt, số row lời mời và audit tạo qua observer trước/sau replay bị cấm.
async fn replay_evidence(observer: &PgPool, fixture: &Fixture) -> Value {
    sqlx::query_scalar(
        "SELECT jsonb_build_array(
          (SELECT count(*) FROM public.workspace_invitations WHERE workspace_id=$1 AND email_normalized=$2),
          (SELECT sanitized_result FROM public.workspace_idempotency_records
           WHERE workspace_id=$1 AND idempotency_record_id=$3 AND route_key='INVITATION_CREATE_V1'
             AND state='COMPLETED' AND response_status=201),
          (SELECT count(*) FROM public.audit_events WHERE workspace_id=$1 AND event_type='INVITATION_CREATED'))",
    ).bind(fixture.workspace).bind(&fixture.email).bind(fixture.receipt)
      .fetch_one(observer).await.expect("observe invitation replay evidence")
}

/// Actor giữ session hợp lệ nhưng đã mất grant Admin, nên replay phải bị từ chối trước receipt.
#[tokio::test]
#[ignore = "requires the disposable runner to revoke the original Admin grant"]
async fn invitation_m2_replay_lost_authority() {
    let fixture = fixture_from_stdin();
    let runtime = verified_pool(fixture.port, "iot_runtime", &fixture.runtime_password).await;
    let observer = verified_pool(fixture.port, "iot_m2_observer", &fixture.observer_password).await;
    let before = replay_evidence(&observer, &fixture).await;
    assert!(before[0] == 1 && before[1]["invitationId"].is_string() && before[2] == 1);
    let router = auth_router(
        HttpState::new(
            runtime.clone(),
            fixture.signing_key,
            "https://m2.example.invalid",
        )
        .await
        .expect("compose M2 lost authority runtime pool"),
    );
    let path = format!("/api/v1/workspaces/{}/invitations", fixture.workspace);
    let body = json!({"email":fixture.email,"role":"USER"}).to_string();
    let response = request(
        &router,
        Method::POST,
        &path,
        &fixture.admin_token,
        Some(("idempotency-key", &fixture.key)),
        Body::from(body),
    )
    .await;
    assert!(response.1.get("invitation").is_none() && response.1.get("invitationToken").is_none());
    assert_error(response, 403, "FORBIDDEN");
    assert!(replay_evidence(&observer, &fixture).await == before);
    drop(router);
    observer.close().await;
    runtime.close().await;
}
