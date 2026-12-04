//! Nghiệm thu lịch sử và CSV FEAT-TN-014/015 theo scope trên PostgreSQL dùng một lần.

#![cfg(feature = "integrated-lab")]

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode, header},
    response::Response,
};
use chrono::{DateTime, SecondsFormat, TimeDelta, Utc};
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
    workspace: Uuid,
    other_workspace: Uuid,
    device: Uuid,
    owner_token: String,
    foreign_token: String,
    /// Đầu phút UTC có mẫu zero, tiếp theo là một phút có null rồi một phút rỗng.
    start: DateTime<Utc>,
}

/// Định dạng cận thời gian UTC dạng Z để gửi trực tiếp trong query kiểm thử.
fn utc(time: DateTime<Utc>) -> String {
    time.to_rfc3339_opts(SecondsFormat::Secs, true)
}

/// Gửi request qua router đã mount để kiểm cùng đường xác thực phiên của client.
async fn get(router: &Router, workspace: Uuid, token: &str, path: &str) -> Response {
    let request = Request::get(path)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header("x-workspace-id", workspace.to_string())
        .body(Body::empty())
        .unwrap_or_else(|_| panic!("TELEMETRY_REQUEST"));
    router.clone().oneshot(request).await.unwrap()
}

/// Kiểm HTTP status rồi giải mã JSON với giới hạn kích thước của fixture.
async fn json(response: Response, status: StatusCode) -> Value {
    assert_eq!(response.status(), status, "TELEMETRY_HTTP_STATUS");
    let bytes = to_bytes(response.into_body(), 64 * 1024).await.unwrap();
    serde_json::from_slice(&bytes).unwrap_or_else(|_| panic!("TELEMETRY_JSON"))
}

/// Kiểm role thật, phân trang raw theo scope, bucket số và nội dung CSV.
#[tokio::test]
#[ignore = "requires the assigned disposable PostgreSQL lab and private fixture on stdin"]
async fn scoped_history_and_audited_csv_export() {
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let mut fixture: Fixture =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("TELEMETRY_FIXTURE"));
    drop(line);
    assert_ne!(fixture.workspace, fixture.other_workspace);
    assert_eq!(fixture.start.timestamp().rem_euclid(60), 0);
    let password = SecretString::new(std::mem::take(&mut fixture.database_password));
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(fixture.database_port)
        .username("iot_runtime")
        .password(password.expose())
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("telemetry-history-export-acceptance")
        .disable_statement_logging();
    let pool = PgPoolOptions::new()
        .after_connect(|connection, _| {
            Box::pin(async move {
                let valid: bool = sqlx::query_scalar(
                    "SELECT current_database()='iot_platform_lab'
                       AND session_user='iot_runtime' AND current_user='iot_runtime'
                       AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb
                                OR r.rolreplication OR r.rolbypassrls)
                       AND NOT EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.member=r.oid)
                     FROM pg_roles r WHERE r.rolname=current_user",
                )
                .fetch_one(connection)
                .await?;
                if valid {
                    Ok(())
                } else {
                    Err(sqlx::Error::Protocol("TELEMETRY_ROLE_ATTESTATION".into()))
                }
            })
        })
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("TELEMETRY_RUNTIME_POOL"));
    drop(password);
    let state = HttpState::new(
        pool.clone(),
        fixture.signing_key,
        "https://g1.example.invalid",
    )
    .await
    .unwrap_or_else(|_| panic!("TELEMETRY_HTTP_STATE"));
    let router = integrated_lab_router(state);
    let root = format!("/api/v1/devices/{}/telemetry", fixture.device);
    let from = utc(fixture.start);
    let to = utc(fixture.start + TimeDelta::minutes(3));
    let query = format!("from={from}&to={to}&stream=temperature");
    let raw = format!("{root}?{query}&limit=1");
    let first = get(&router, fixture.workspace, &fixture.owner_token, &raw).await;
    assert_eq!(first.headers()[header::CACHE_CONTROL], "private, no-store");
    let first = json(first, StatusCode::OK).await;
    assert_eq!(first["totalItems"], 2);
    assert_eq!(first["items"].as_array().unwrap().len(), 1);
    assert_eq!(first["items"][0]["value"].as_f64(), Some(0.0));
    let cursor = first["nextCursor"].as_str().expect("TELEMETRY_CURSOR");
    let second_path = format!("{raw}&cursor={cursor}");
    let second = json(
        get(
            &router,
            fixture.workspace,
            &fixture.owner_token,
            &second_path,
        )
        .await,
        StatusCode::OK,
    )
    .await;
    assert_eq!(second["snapshotAt"], first["snapshotAt"]);
    assert_eq!(second["totalItems"], 2);
    assert_eq!(second["items"].as_array().unwrap().len(), 1);
    assert!(second["items"][0]["value"].is_null());
    assert_eq!(second["items"][0]["quality"], "NULL");
    assert_ne!(second["items"][0]["pointId"], first["items"][0]["pointId"]);
    assert!(second["nextCursor"].is_null());
    let tampered = json(
        get(
            &router,
            fixture.workspace,
            &fixture.owner_token,
            &format!("{second_path}x"),
        )
        .await,
        StatusCode::BAD_REQUEST,
    )
    .await;
    assert_eq!(tampered["error"]["code"], "CURSOR_INVALID");
    for path in [second_path, format!("{root}/export?{query}")] {
        let response = get(
            &router,
            fixture.other_workspace,
            &fixture.foreign_token,
            &path,
        )
        .await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }
    println!("TELEMETRY_STAGE_SCOPED_RAW");

    let buckets = json(
        get(
            &router,
            fixture.workspace,
            &fixture.owner_token,
            &format!("{root}?{query}&resolution=MINUTE"),
        )
        .await,
        StatusCode::OK,
    )
    .await;
    assert_eq!(buckets["items"].as_array().unwrap().len(), 3);
    assert_eq!(buckets["items"][0]["value"].as_f64(), Some(0.0));
    assert_eq!(buckets["items"][1]["nullCount"], 1);
    assert_eq!(buckets["items"][1]["gap"], false);
    assert_eq!(buckets["items"][2]["gap"], true);
    let beyond_chart_cap = utc(fixture.start - TimeDelta::minutes(1_001));
    let large_history = format!(
        "{root}?from={beyond_chart_cap}&to={from}&stream=temperature&resolution=MINUTE&limit=1"
    );
    let capped = json(
        get(
            &router,
            fixture.workspace,
            &fixture.owner_token,
            &large_history,
        )
        .await,
        StatusCode::UNPROCESSABLE_ENTITY,
    )
    .await;
    assert_eq!(capped["error"]["code"], "QUERY_TOO_LARGE");
    println!("TELEMETRY_STAGE_NUMERIC_BUCKETS");

    let unknown = format!("from={from}&to={to}&stream=unmapped");
    let history = get(
        &router,
        fixture.workspace,
        &fixture.owner_token,
        &format!("{root}?{unknown}"),
    )
    .await;
    assert_eq!(
        history.headers()[header::CACHE_CONTROL],
        "private, no-store"
    );
    let history = json(history, StatusCode::UNPROCESSABLE_ENTITY).await;
    assert_eq!(history["error"]["code"], "INVALID_STREAM");
    let denied = json(
        get(
            &router,
            fixture.other_workspace,
            &fixture.foreign_token,
            &format!("{root}?{unknown}"),
        )
        .await,
        StatusCode::NOT_FOUND,
    )
    .await;
    assert_eq!(denied["error"]["code"], "RESOURCE_NOT_FOUND");
    let export_error = json(
        get(
            &router,
            fixture.workspace,
            &fixture.owner_token,
            &format!("{root}/export?{unknown}"),
        )
        .await,
        StatusCode::UNPROCESSABLE_ENTITY,
    )
    .await;
    assert_eq!(export_error["error"]["code"], "VALIDATION_ERROR");
    assert_eq!(
        export_error["error"]["details"]["fieldErrors"][0]["path"],
        "/stream"
    );

    let export = get(
        &router,
        fixture.workspace,
        &fixture.owner_token,
        &format!("{root}/export?{query}"),
    )
    .await;
    assert_eq!(export.status(), StatusCode::OK);
    let headers = export.headers();
    assert_eq!(headers[header::CACHE_CONTROL], "private, no-store");
    assert_eq!(headers["x-export-row-count"], "2");
    assert_eq!(headers["x-export-retention-truncated"], "false");
    let expected_range = format!("{from}/{to}");
    assert_eq!(
        headers["x-export-requested-range"].to_str().unwrap(),
        expected_range
    );
    assert_eq!(
        headers["x-export-coverage-range"].to_str().unwrap(),
        expected_range
    );
    let length = headers[header::CONTENT_LENGTH]
        .to_str()
        .unwrap()
        .parse::<usize>()
        .unwrap();
    let body = to_bytes(export.into_body(), 64 * 1024).await.unwrap();
    assert_eq!(body.len(), length);
    let prefix = b"\xef\xbb\xbf\"deviceId\",\"streamKey\",\"observedAt\",\"receivedAt\",\"value\",";
    assert!(body.starts_with(prefix));
    assert_eq!(body.split(|byte| *byte == b'\n').count(), 4);
    for (start, truncated) in [
        (fixture.start - TimeDelta::hours(1), false),
        (fixture.start - TimeDelta::days(8), true),
    ] {
        let from = utc(start);
        let to = utc(start + TimeDelta::minutes(1));
        let url = format!("{root}/export?from={from}&to={to}&stream=temperature");
        let empty = get(&router, fixture.workspace, &fixture.owner_token, &url).await;
        assert_eq!(empty.status(), StatusCode::OK);
        assert_eq!(empty.headers()["x-export-row-count"], "0");
        assert_eq!(
            empty.headers()["x-export-retention-truncated"]
                .to_str()
                .unwrap(),
            if truncated { "true" } else { "false" },
        );
        let coverage = empty.headers()["x-export-coverage-range"].to_str().unwrap();
        let full_range = format!("{from}/{to}");
        assert_eq!(coverage, if truncated { "none" } else { &full_range });
        let bytes = to_bytes(empty.into_body(), 64 * 1024).await.unwrap();
        assert!(bytes.starts_with(prefix));
        assert_eq!(bytes.iter().filter(|byte| **byte == b'\n').count(), 1);
    }
    println!("TELEMETRY_STAGE_CSV");

    drop(router);
    pool.close().await;
    println!("TELEMETRY_STAGE_POOL_CLOSED");
}
