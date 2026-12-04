//! GET Command v1 dưới integrated-lab router và role PostgreSQL thật.

#![cfg(feature = "integrated-lab")]

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode, header},
};
use iot_platform_backend::{
    domain::identity::SecretString,
    http::{HttpState, integrated_lab_router},
};
use serde::Deserialize;
use serde_json::Value;
use sqlx::{
    ConnectOptions,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use tower::ServiceExt;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Fixture {
    database_port: u16,
    database_password: String,
    signing_key: [u8; 32],
    tokens: [String; 6],
    issuer_password: Option<String>,
}

/// Param: key — phần đuôi UUID của graph dùng một lần.
fn id(key: u64) -> Uuid {
    format!("00000000-0000-0000-0000-{key:012}")
        .parse()
        .unwrap()
}

/// Param: router, token, workspace, command — request scope đi qua cùng handler của client.
async fn get(
    router: &Router,
    token: &str,
    workspace: Option<u64>,
    command: u64,
    status: StatusCode,
) -> Value {
    let mut request = Request::get(format!("/api/v1/commands/{}", id(command)))
        .header(header::AUTHORIZATION, format!("Bearer {token}"));
    if let Some(workspace) = workspace {
        request = request.header("x-workspace-id", id(workspace).to_string());
    }
    let response = router
        .clone()
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(
        response.headers()[header::CACHE_CONTROL],
        "private, no-store"
    );
    let actual = response.status();
    let data: Value =
        serde_json::from_slice(&to_bytes(response.into_body(), 16384).await.unwrap()).unwrap();
    assert_eq!(
        actual, status,
        "COMMAND_GET_STATUS error={}",
        data["error"]["code"]
    );
    data
}

/// Connect the router as the transient runtime role using fixture input on stdin.
async fn fixture_router() -> (Router, [SecretString; 6]) {
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).unwrap();
    let mut fixture: Fixture =
        serde_json::from_str(&input).unwrap_or_else(|_| panic!("COMMAND_READ_FIXTURE"));
    drop(input);
    let password = SecretString::new(std::mem::take(&mut fixture.database_password));
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(fixture.database_port)
        .username("iot_repository_probe")
        .password(password.expose())
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .disable_statement_logging();
    let pool = PgPoolOptions::new()
        .max_connections(4)
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("COMMAND_READ_CONNECT"));
    drop(password);
    let fixture_clock = fixture.issuer_password.is_some();
    let exact_acl:bool=sqlx::query_scalar(
        "SELECT session_user='iot_repository_probe'
            AND ($1 OR NOT has_column_privilege(session_user,'public.commands','state','UPDATE'))
            AND NOT has_column_privilege(session_user,'public.command_result_receipts','result_snapshot','SELECT')
            AND NOT has_column_privilege(session_user,'public.command_evidence','sanitized_payload','SELECT')
            AND NOT has_column_privilege(session_user,'public.command_resolutions','manual_observation','SELECT')",
    ).bind(fixture_clock).fetch_one(&pool).await.unwrap();
    assert!(exact_acl);
    let state = HttpState::new(pool, fixture.signing_key, "https://g1.example.invalid")
        .await
        .unwrap();
    let state = if let Some(issuer_password) = fixture.issuer_password {
        let issuer_password = SecretString::new(issuer_password);
        let issuer = PgPoolOptions::new()
            .max_connections(1)
            .connect_with(
                PgConnectOptions::new_without_pgpass()
                    .host("127.0.0.1")
                    .port(fixture.database_port)
                    .username("iot_command_lab_issuer")
                    .password(issuer_password.expose())
                    .database("iot_platform_lab")
                    .ssl_mode(PgSslMode::Disable)
                    .disable_statement_logging(),
            )
            .await
            .unwrap();
        let observed: bool = sqlx::query_scalar(
            "SELECT command_lab.observe($1,$2,floor(extract(epoch FROM clock_timestamp())*1000)::bigint,10000,75)",
        ).bind(id(9805)).bind(id(9804)).fetch_one(&issuer).await.unwrap();
        assert!(observed, "owned issuer must record a current binding");
        state.with_command_admission_fixture()
    } else {
        state
    };
    let router = integrated_lab_router(state);
    (router, fixture.tokens.map(SecretString::new))
}

/// Twenty fresh concurrent requests must share one committed intent at the real POST route.
#[tokio::test]
#[ignore = "requires the owned issuer-backed Command admission fixture"]
async fn normal_router_admits_once_with_owned_issuer() {
    const INTENT: &str = r#"{"type":"SET_VALUE","params":{"key":"fan","value":true}}"#;
    let (router, [_, owner, _, _, _, _]) = fixture_router().await;
    let owner = std::sync::Arc::new(owner);
    let mut requests = tokio::task::JoinSet::new();
    for _ in 0..20 {
        let (router, owner) = (router.clone(), owner.clone());
        requests.spawn(async move {
            post(
                &router,
                &owner,
                101,
                "issuer-intent-0001",
                INTENT,
                StatusCode::ACCEPTED,
            )
            .await
        });
    }
    let first = requests.join_next().await.unwrap().unwrap();
    assert_eq!(first["state"], "ADMITTED");
    assert_eq!(first["outcome"], "PENDING");
    assert_eq!(first["revision"], 1);
    let instant =
        |key: &str| chrono::DateTime::parse_from_rfc3339(first[key].as_str().unwrap()).unwrap();
    assert_eq!(
        (instant("expiresAt") - instant("issuedAt")).num_milliseconds(),
        10_000
    );
    while let Some(response) = requests.join_next().await {
        assert_eq!(response.unwrap(), first);
    }
}

/// Kiểm session Admin/owner, foreign/no access, kết quả chưa định dạng và GET không settle TTL.
#[tokio::test]
#[ignore = "requires owned PostgreSQL command read fixture"]
async fn normal_router_reads_scoped_command_ledger() {
    let (router, [admin, owner, other, foreign, revoked, removed_admin]) = fixture_router().await;
    let expired = get(&router, owner.expose(), Some(101), 9701, StatusCode::OK).await;
    let contract: Value =
        serde_json::from_str(include_str!("../../contracts/fixtures/api/command.v1.json")).unwrap();
    let cases = contract["examples"].as_array().unwrap();
    let known = cases
        .iter()
        .find(|case| case["name"] == "known-not-sent-expired")
        .unwrap()["payload"]
        .as_object()
        .unwrap();
    let fields = expired.as_object().unwrap();
    assert_eq!(fields.len(), known.len());
    for (field, expected) in known {
        assert!(fields.contains_key(field));
        if !matches!(
            field.as_str(),
            "id" | "workspaceId"
                | "deviceId"
                | "issuedAt"
                | "expiresAt"
                | "completedAt"
                | "revision"
        ) {
            assert_eq!(&fields[field], expected, "COMMAND_GET_FIELD_{field}");
        }
    }
    assert_eq!(expired["revision"], 2);
    assert_eq!(expired["id"], id(9701).to_string());
    assert_eq!(
        get(&router, admin.expose(), Some(101), 9701, StatusCode::OK).await,
        expired
    );
    let pending = get(&router, admin.expose(), Some(101), 9702, StatusCode::OK).await;
    assert_eq!(pending["state"], "ADMITTED");
    assert_eq!(pending["outcome"], "PENDING");
    assert_eq!(pending["revision"], 1);
    let denied = get(
        &router,
        other.expose(),
        Some(101),
        9701,
        StatusCode::NOT_FOUND,
    )
    .await;
    assert_eq!(denied["error"]["code"], "RESOURCE_NOT_FOUND");
    assert_eq!(
        get(
            &router,
            foreign.expose(),
            Some(102),
            9701,
            StatusCode::NOT_FOUND
        )
        .await["error"]["code"],
        denied["error"]["code"]
    );
    assert_eq!(
        get(
            &router,
            foreign.expose(),
            Some(101),
            9701,
            StatusCode::FORBIDDEN
        )
        .await["error"]["code"],
        "FORBIDDEN"
    );
    assert_eq!(
        get(&router, admin.expose(), None, 9701, StatusCode::BAD_REQUEST).await["error"]["code"],
        "WORKSPACE_REQUIRED"
    );
    assert_eq!(
        get(
            &router,
            revoked.expose(),
            Some(101),
            9701,
            StatusCode::UNAUTHORIZED
        )
        .await["error"]["code"],
        "SESSION_REVOKED"
    );
    let evidence = get(
        &router,
        admin.expose(),
        Some(101),
        9703,
        StatusCode::SERVICE_UNAVAILABLE,
    )
    .await;
    assert!(!evidence.to_string().contains("fixture-redacted-shape"));
    assert_eq!(
        get(&router, foreign.expose(), Some(102), 9704, StatusCode::OK).await["state"],
        "CANCELLED"
    );
    assert_eq!(
        get(
            &router,
            other.expose(),
            Some(102),
            9704,
            StatusCode::FORBIDDEN
        )
        .await["error"]["code"],
        "FORBIDDEN"
    );
    let archived = get(&router, foreign.expose(), Some(103), 9705, StatusCode::OK).await;
    assert_eq!(archived["workspaceId"], id(103).to_string());
    assert_eq!(archived["deviceId"], id(341).to_string());
    assert_eq!(archived["state"], "EXPIRED_BEFORE_DISPATCH");
    assert_eq!(archived["revision"], 2);
    assert_eq!(archived["outcome"], "FAILED");
    for denied in [&other, &admin, &removed_admin] {
        assert_eq!(
            get(
                &router,
                denied.expose(),
                Some(103),
                9705,
                StatusCode::FORBIDDEN
            )
            .await["error"]["code"],
            "FORBIDDEN"
        );
    }
}

/// Send POST through the scoped router without direct database access.
async fn post(
    router: &Router,
    token: &SecretString,
    workspace: u64,
    key: &str,
    body: &'static str,
    status: StatusCode,
) -> Value {
    let response = router
        .clone()
        .oneshot(
            Request::post(format!("/api/v1/devices/{}/commands", id(331)))
                .header(header::AUTHORIZATION, format!("Bearer {}", token.expose()))
                .header(header::CONTENT_TYPE, "application/json")
                .header("x-workspace-id", id(workspace).to_string())
                .header("idempotency-key", key)
                .body(Body::from(body))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(
        response.headers()[header::CACHE_CONTROL],
        "private, no-store"
    );
    let actual = response.status();
    let data: Value =
        serde_json::from_slice(&to_bytes(response.into_body(), 16384).await.unwrap()).unwrap();
    assert_eq!(
        actual, status,
        "COMMAND_POST_STATUS error={}",
        data["error"]["code"]
    );
    data
}

/// Verify FEAT018 direct replay and fail-closed fresh admission on real PostgreSQL.
#[tokio::test]
#[ignore = "requires owned PostgreSQL command admission replay fixture"]
async fn normal_router_replays_original_admission_and_denies_unverified_clock() {
    const INTENT: &str = r#"{"type":"SET_VALUE","params":{"key":"fan","value":true}}"#;
    const CHANGED: &str = r#"{"type":"SET_VALUE","params":{"key":"fan","value":false}}"#;
    let (router, [admin, owner, other, foreign, revoked, _]) = fixture_router().await;
    let original = post(
        &router,
        &owner,
        101,
        "replay-intent-0001",
        INTENT,
        StatusCode::ACCEPTED,
    )
    .await;
    assert_eq!(original["id"], id(9780).to_string());
    assert_eq!(original["state"], "ADMITTED");
    assert_eq!(original["outcome"], "PENDING");
    assert_eq!(original["revision"], 1);
    let timestamp =
        |key: &str| chrono::DateTime::parse_from_rfc3339(original[key].as_str().unwrap()).unwrap();
    assert_eq!(
        (timestamp("expiresAt") - timestamp("issuedAt")).num_seconds(),
        10
    );
    let (left, right) = tokio::join!(
        post(
            &router,
            &owner,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::ACCEPTED
        ),
        post(
            &router,
            &owner,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::ACCEPTED
        ),
    );
    assert_eq!(left, original);
    assert_eq!(right, original);
    for (actor, workspace, key, body, status, code) in [
        (
            &owner,
            101,
            "replay-intent-0001",
            CHANGED,
            StatusCode::CONFLICT,
            "IDEMPOTENCY_CONFLICT",
        ),
        (
            &admin,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::CONFLICT,
            "CLOCK_UNSYNCED",
        ),
        (
            &owner,
            101,
            "fresh-intent-0001",
            INTENT,
            StatusCode::CONFLICT,
            "CLOCK_UNSYNCED",
        ),
        (
            &admin,
            101,
            "expired-intent-0001",
            INTENT,
            StatusCode::CONFLICT,
            "IDEMPOTENCY_KEY_EXPIRED",
        ),
        (
            &owner,
            101,
            "incomplete-intent-0001",
            INTENT,
            StatusCode::SERVICE_UNAVAILABLE,
            "SERVICE_UNAVAILABLE",
        ),
        (
            &other,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::NOT_FOUND,
            "RESOURCE_NOT_FOUND",
        ),
        (
            &foreign,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::FORBIDDEN,
            "FORBIDDEN",
        ),
        (
            &revoked,
            101,
            "replay-intent-0001",
            INTENT,
            StatusCode::UNAUTHORIZED,
            "SESSION_REVOKED",
        ),
    ] {
        let data = post(&router, actor, workspace, key, body, status).await;
        assert_eq!(data["error"]["code"], code);
    }
}
