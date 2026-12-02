#![cfg(feature = "integrated-lab")]

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode},
};
use iot_platform_backend::{
    adapters::security::{CryptoService, PasswordService},
    application::identity::IdentityService,
    domain::identity::ClientType,
    http::{HttpState, integrated_lab_router},
    postgres::PgIdentityStore,
};
use serde::Deserialize;
use serde_json::Value;
use sqlx::{
    ConnectOptions,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use std::io::BufRead;
use std::time::Duration;
use tower::ServiceExt;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TestInput {
    database_port: u16,
    database_password: String,
    signing_key: [u8; 32],
    run_id: Uuid,
    admin_email: String,
    fixture_password: String,
    workspace_id: Uuid,
    device_id: Uuid,
    template_version_id: Uuid,
}

/**
 * Gửi GET detail qua router lab và giữ cờ header chính xác cùng JSON để kiểm tra mọi nhánh response.
 *
 * # Input
 * Param: router — router tích hợp đang dùng cùng database fixture.
 * Param: path — đường dẫn detail, gồm cả UUID hợp lệ hoặc segment lỗi.
 * Param: token — session tùy chọn để kiểm tra thứ tự xác thực.
 * Param: workspace_id — selector workspace tùy chọn để kiểm tra admission.
 *
 * # Output
 * Status, cờ `private, no-store`, cờ content type JSON và body đã parse.
 *
 * # Errors
 * Request không thể chạy hoặc response không phải JSON làm bài kiểm thử thất bại.
 */
async fn call(
    router: &Router,
    path: &str,
    token: Option<&str>,
    workspace_id: Option<Uuid>,
) -> (StatusCode, bool, bool, Value) {
    let mut request = Request::builder().method("GET").uri(path);
    if let Some(token) = token {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    if let Some(workspace_id) = workspace_id {
        request = request.header("x-workspace-id", workspace_id.to_string());
    }
    let response = router
        .clone()
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let private_no_store = response
        .headers()
        .get("cache-control")
        .is_some_and(|value| value == "private, no-store");
    let json_content_type = response
        .headers()
        .get("content-type")
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.starts_with("application/json"));
    let status = response.status();
    let body = to_bytes(response.into_body(), 65_536).await.unwrap();
    let value = serde_json::from_slice(&body).expect("device detail JSON response");
    (status, private_no_store, json_content_type, value)
}

/**
 * Kiểm tra bằng PostgreSQL thật thứ tự auth/scope, giải mã path và cache policy trên mọi JSON response.
 *
 * # Side effects
 * Đọc cấu hình fixture từ stdin và kết nối bridge PostgreSQL disposable do integrated-lab sở hữu.
 */
#[tokio::test]
#[ignore = "requires the run-owned disposable PostgreSQL bridge and fixture on stdin"]
async fn device_detail_path_errors_preserve_auth_scope_precedence_and_valid_read() {
    println!("DEVICE_DETAIL_PATH_STAGE_TEST_STARTED");
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).unwrap();
    let mut input: TestInput = serde_json::from_str(&input).expect("integrated-lab test input");
    println!("DEVICE_DETAIL_PATH_STAGE_INPUT_READY");
    let database_password = std::mem::take(&mut input.database_password);
    println!("DEVICE_DETAIL_PATH_STAGE_DB_CONNECTING");
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(input.database_port)
        .username("iot_repository_probe")
        .password(&database_password)
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("device-detail-path-test")
        .disable_statement_logging();
    let pool = PgPoolOptions::new()
        .max_connections(8)
        .acquire_timeout(Duration::from_secs(5))
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_DETAIL_PATH_DATABASE_CONNECT"));
    drop(database_password);
    println!("DEVICE_DETAIL_PATH_STAGE_POOL_CONNECTED");
    let database: String = sqlx::query_scalar("SELECT current_database()")
        .fetch_one(&pool)
        .await
        .unwrap_or_else(|_| panic!("DEVICE_DETAIL_PATH_DATABASE_IDENTITY"));
    assert_eq!(database, "iot_platform_lab");
    println!("DEVICE_DETAIL_PATH_STAGE_DATABASE_READY");

    let store = PgIdentityStore::new(pool.clone());
    let crypto = CryptoService::new(PasswordService::default(), input.signing_key)
        .await
        .unwrap();
    let identity = IdentityService::new(store, crypto);
    let session = identity
        .login(
            &input.admin_email,
            input.fixture_password,
            ClientType::Android,
            input.run_id,
        )
        .await
        .unwrap();
    let token = session.token;
    println!("DEVICE_DETAIL_PATH_STAGE_SESSION_READY");
    let state = HttpState::new(pool, input.signing_key, "http://localhost:5173")
        .await
        .unwrap();
    let router = integrated_lab_router(state);

    let malformed_path = "/api/v1/devices/%FF";
    let anonymous = call(&router, malformed_path, None, None).await;
    assert_eq!(anonymous.0, StatusCode::UNAUTHORIZED);
    assert!(anonymous.1 && anonymous.2);
    assert_eq!(anonymous.3["error"]["code"], "SESSION_EXPIRED");
    println!("DEVICE_DETAIL_PATH_STAGE_AUTH_PRECEDENCE");

    let missing_workspace = call(&router, malformed_path, Some(token.expose()), None).await;
    assert_eq!(missing_workspace.0, StatusCode::BAD_REQUEST);
    assert!(missing_workspace.1 && missing_workspace.2);
    assert_eq!(missing_workspace.3["error"]["code"], "WORKSPACE_REQUIRED");
    println!("DEVICE_DETAIL_PATH_STAGE_SCOPE_PRECEDENCE");

    let invalid_utf8 = call(
        &router,
        malformed_path,
        Some(token.expose()),
        Some(input.workspace_id),
    )
    .await;
    assert_eq!(invalid_utf8.0, StatusCode::BAD_REQUEST);
    assert!(invalid_utf8.1 && invalid_utf8.2);
    assert_eq!(invalid_utf8.3["error"]["code"], "VALIDATION_ERROR");
    assert_eq!(
        invalid_utf8.3["error"]["details"]["fieldErrors"],
        serde_json::json!([{"path":"/id","code":"FORMAT"}]),
    );
    assert!(
        !serde_json::to_string(&invalid_utf8.3)
            .unwrap()
            .contains("%FF")
    );
    println!("DEVICE_DETAIL_PATH_STAGE_MALFORMED_PATH");

    let valid_path = format!("/api/v1/devices/{}", input.device_id);
    let valid = call(
        &router,
        &valid_path,
        Some(token.expose()),
        Some(input.workspace_id),
    )
    .await;
    assert_eq!(valid.0, StatusCode::OK);
    assert!(valid.1 && valid.2);
    assert_eq!(valid.3["id"], input.device_id.to_string());
    assert_eq!(
        valid.3["templateVersionId"],
        input.template_version_id.to_string()
    );
    assert_eq!(
        valid.3["templateSnapshot"]["id"],
        input.template_version_id.to_string()
    );
    println!("DEVICE_DETAIL_PATH_STAGE_VALID_PINNED_READ");
}
