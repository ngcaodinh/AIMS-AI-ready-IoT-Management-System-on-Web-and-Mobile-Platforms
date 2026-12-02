#![cfg(feature = "integrated-lab")]

//! Provider-level route checks for startup availability and inactive 008/009 adapters.

use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode},
};
use iot_platform_backend::http::{HttpState, auth_router, integrated_lab_router};
use sqlx::postgres::PgPoolOptions;
use tower::ServiceExt;

/** Dựng state bằng pool lazy để các route gate phải trả kết quả trước mọi kết nối DB. */
async fn startup_state() -> HttpState {
    let pool = PgPoolOptions::new()
        .connect_lazy("postgres://localhost/iot_http_startup_contract_gates")
        .unwrap();
    HttpState::new(pool, [7; 32], "http://localhost:5173")
        .await
        .unwrap()
}

/** Gọi router thật và lấy status; request không kèm credential hoặc body nghiệp vụ. */
async fn response_status(router: &Router, method: Method, path: &str) -> StatusCode {
    let request = Request::builder()
        .method(method)
        .uri(path)
        .body(Body::empty())
        .unwrap();
    router.clone().oneshot(request).await.unwrap().status()
}

/** Default auth router giữ ticket/handshake availability, không nhận provisioning routes. */
#[tokio::test]
async fn auth_router_keeps_realtime_and_excludes_provisioning() {
    let state = startup_state().await;
    let router = auth_router(state);

    assert_eq!(
        response_status(&router, Method::POST, "/api/v1/realtime/tickets").await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        response_status(&router, Method::POST, "/api/v1/realtime").await,
        StatusCode::METHOD_NOT_ALLOWED
    );
    assert_eq!(
        response_status(
            &router,
            Method::GET,
            "/api/v1/provisioning-operations/00000000-0000-4000-8000-000000000301"
        )
        .await,
        StatusCode::UNAUTHORIZED
    );
}

/** Integrated lab giữ poll GET nhưng issue/claim POST không được mount hoặc ghi DB. */
#[tokio::test]
async fn integrated_lab_keeps_provisioning_posts_inactive() {
    let router = integrated_lab_router(startup_state().await);

    assert_eq!(
        response_status(
            &router,
            Method::GET,
            "/api/v1/provisioning-operations/00000000-0000-4000-8000-000000000301"
        )
        .await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        response_status(
            &router,
            Method::POST,
            "/api/v1/devices/00000000-0000-4000-8000-000000000201/credentials"
        )
        .await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        response_status(
            &router,
            Method::POST,
            "/api/v1/provisioning-operations/00000000-0000-4000-8000-000000000301/claim-credential"
        )
        .await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        response_status(&router, Method::POST, "/api/v1/realtime/tickets").await,
        StatusCode::UNAUTHORIZED
    );
}
