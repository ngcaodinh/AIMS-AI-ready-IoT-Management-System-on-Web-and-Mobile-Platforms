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

/// Kiểm session Admin/owner, foreign/no access, kết quả chưa định dạng và GET không settle TTL.
#[tokio::test]
#[ignore = "requires owned PostgreSQL command read fixture"]
async fn normal_router_reads_scoped_command_ledger() {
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
    let exact_acl:bool=sqlx::query_scalar(
        "SELECT session_user='iot_repository_probe'
            AND NOT has_column_privilege(session_user,'public.commands','state','UPDATE')
            AND NOT has_column_privilege(session_user,'public.command_result_receipts','result_snapshot','SELECT')
            AND NOT has_column_privilege(session_user,'public.command_evidence','sanitized_payload','SELECT')
            AND NOT has_column_privilege(session_user,'public.command_resolutions','manual_observation','SELECT')",
    ).fetch_one(&pool).await.unwrap();
    assert!(exact_acl);
    let router = integrated_lab_router(
        HttpState::new(pool, fixture.signing_key, "https://g1.example.invalid")
            .await
            .unwrap(),
    );
    let [admin, owner, other, foreign, revoked, removed_admin] =
        fixture.tokens.map(SecretString::new);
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
