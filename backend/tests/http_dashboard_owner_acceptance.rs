//! FEAT-TN-020-B: nghiệm thu create/list/detail bằng router lab và role iot_runtime.
//! NOT RUN: cần slot lab, fixture từ runner qua stdin và ACL dashboard đã được duyệt.
//! Runner stage ba Android session trong hai workspace rỗng, chỉ nhận marker sau khi pool đóng
//! và tự xác minh process, bridge, role cùng container disposable đã được dọn.

#![cfg(feature = "integrated-lab")]

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Method, Request, StatusCode, header},
    response::Response,
};
use iot_platform_backend::{
    domain::identity::SecretString,
    http::{HttpState, integrated_lab_router},
};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{
    ConnectOptions, PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};
use std::io::BufRead;
use std::time::Duration;
use tower::ServiceExt;
use uuid::Uuid;

const COLLECTION: &str = "/api/v1/dashboards";
const CREATED_NAME: &str = "Batch 1 Café";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TestInput {
    database_port: u16,
    database_password: String,
    signing_key: [u8; 32],
    workspace_id: Uuid,
    other_workspace_id: Uuid,
    owner: ActorInput,
    same_workspace_admin: ActorInput,
    cross_workspace_admin: ActorInput,
    cas_device_id: Option<Uuid>,
    cas_foreign_device_id: Option<Uuid>,
    #[serde(default)]
    cas_malformed_storage: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ActorInput {
    user_id: Uuid,
    bearer_token: String,
}

/** Mở pool tới DB disposable bằng iot_runtime; mọi kết nối phải chứng minh đúng role và không có quyền nâng cấp. */
async fn runtime_pool(port: u16, password: &SecretString) -> PgPool {
    let options = PgConnectOptions::new_without_pgpass()
        .host("127.0.0.1")
        .port(port)
        .username("iot_runtime")
        .password(password.expose())
        .database("iot_platform_lab")
        .ssl_mode(PgSslMode::Disable)
        .application_name("dashboard-owner-acceptance")
        .disable_statement_logging();
    PgPoolOptions::new()
        .max_connections(4)
        .acquire_timeout(Duration::from_secs(5))
        // Kiểm cả session_user để kết nối privileged rồi SET ROLE không qua được attestation.
        .after_connect(|connection, _| {
            Box::pin(async move {
                let valid: bool = sqlx::query_scalar(
                    "SELECT current_database()='iot_platform_lab'
                         AND session_user='iot_runtime' AND current_user='iot_runtime'
                         AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
                         AND NOT EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.member=r.oid)
                     FROM pg_roles r WHERE r.rolname=current_user",
                )
                .fetch_one(connection)
                .await?;
                if valid {
                    Ok(())
                } else {
                    Err(sqlx::Error::Protocol("DASHBOARD_RUNTIME_ROLE_ATTESTATION".into()))
                }
            })
        })
        .connect_with(options)
        .await
        .unwrap_or_else(|_| panic!("DASHBOARD_RUNTIME_POOL"))
}

/** Đọc quyền cột cần thiết của 020-B; fixture chỉ chạy sau khi DBA đã cấp quyền tối thiểu cho run. */
async fn verify_dashboard_acl(pool: &PgPool) {
    // Danh sách cột là literal của test, không lấy tên bảng hoặc privilege từ stdin.
    let valid: bool = sqlx::query_scalar(
        "SELECT
           (SELECT bool_and(has_column_privilege(current_user,'public.dashboards',col,'SELECT'))
            FROM unnest(ARRAY['workspace_id','dashboard_id','owner_user_id','title','schema_version',
                              'revision','lifecycle_status','created_at','updated_at']) AS columns(col))
           AND
           (SELECT bool_and(has_column_privilege(current_user,'public.dashboards',col,'INSERT'))
            FROM unnest(ARRAY['workspace_id','dashboard_id','owner_user_id','title','created_at',
                              'updated_at']) AS columns(col))
           AND has_column_privilege(current_user,'public.dashboard_widgets','workspace_id','SELECT')
           AND has_column_privilege(current_user,'public.dashboard_widgets','dashboard_id','SELECT')",
    )
    .fetch_one(pool)
    .await
    .unwrap_or_else(|_| panic!("DASHBOARD_RUNTIME_ACL_QUERY"));
    assert!(valid, "DASHBOARD_RUNTIME_ACL_NOT_READY");
}

/** Đối soát workspace, thành viên và grant của fixture đã stage, không tạo actor hoặc role trong test. */
async fn verify_fixture(pool: &PgPool, input: &TestInput) {
    let a = input.workspace_id;
    let b = input.other_workspace_id;
    let owner = input.owner.user_id;
    let admin = input.same_workspace_admin.user_id;
    let foreign = input.cross_workspace_admin.user_id;
    assert_ne!(a, b, "DASHBOARD_FIXTURE_DISTINCT_WORKSPACES");
    assert!(
        owner != admin && admin != foreign && owner != foreign,
        "DASHBOARD_FIXTURE_DISTINCT_ACTORS"
    );
    // Bind UUID do run cấp; current grant phải còn hiệu lực và không có membership của actor B trong A.
    let valid: bool = sqlx::query_scalar(
        "WITH admitted AS (
             SELECT w.workspace_id,m.user_id,m.role FROM workspaces w
             JOIN memberships m ON m.workspace_id=w.workspace_id
             JOIN membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
                                      =(m.workspace_id,m.user_id,m.current_grant_generation)
             WHERE w.status='ACTIVE' AND m.status='ACTIVE' AND g.revoked_at IS NULL
               AND w.workspace_id IN ($1,$2)
         )
         SELECT EXISTS(SELECT 1 FROM admitted WHERE workspace_id=$1 AND user_id=$3 AND role='USER')
            AND EXISTS(SELECT 1 FROM admitted WHERE workspace_id=$1 AND user_id=$4 AND role='ADMIN')
            AND EXISTS(SELECT 1 FROM admitted WHERE workspace_id=$2 AND user_id=$5 AND role='ADMIN')
            AND NOT EXISTS(SELECT 1 FROM memberships WHERE workspace_id=$1 AND user_id=$5)",
    )
    .bind(a)
    .bind(b)
    .bind(owner)
    .bind(admin)
    .bind(foreign)
    .fetch_one(pool)
    .await
    .unwrap_or_else(|_| panic!("DASHBOARD_RUNTIME_FIXTURE_QUERY"));
    assert!(valid, "DASHBOARD_FIXTURE_AUTHORITY");
}

/** Gửi request thật qua tower router; bearer chỉ dùng trong request và không in lỗi gốc. */
async fn call(
    router: &Router,
    actor: &ActorInput,
    workspace_id: Uuid,
    method: Method,
    path: &str,
    body: Option<Value>,
) -> Response {
    call_with_revision(router, actor, workspace_id, method, path, body, None).await
}

/** Thêm precondition tùy chọn để quan sát retry cùng revision qua router thật. */
async fn call_with_revision(
    router: &Router,
    actor: &ActorInput,
    workspace_id: Uuid,
    method: Method,
    path: &str,
    body: Option<Value>,
    revision: Option<&str>,
) -> Response {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
        .header(
            header::AUTHORIZATION,
            format!("Bearer {}", actor.bearer_token),
        )
        .header("x-workspace-id", workspace_id.to_string());
    if let Some(revision) = revision {
        request = request.header(header::IF_MATCH, revision);
    }
    let body = if let Some(value) = body {
        request = request.header(header::CONTENT_TYPE, "application/json");
        Body::from(value.to_string())
    } else {
        Body::empty()
    };
    let request = request
        .body(body)
        .unwrap_or_else(|_| panic!("DASHBOARD_HTTP_REQUEST"));
    router
        .clone()
        .oneshot(request)
        .await
        .unwrap_or_else(|_| panic!("DASHBOARD_HTTP_CALL"))
}

/** Đọc JSON có giới hạn và kiểm status/cache; chỉ assert metadata đã được chọn từ response. */
async fn expect_json(response: Response, status: StatusCode, cache: &str) -> (HeaderMap, Value) {
    assert_eq!(response.status(), status, "DASHBOARD_HTTP_STATUS");
    let (parts, body) = response.into_parts();
    assert_eq!(parts.headers[header::CACHE_CONTROL], cache);
    assert!(
        parts.headers[header::CONTENT_TYPE]
            .to_str()
            .is_ok_and(|content| content.starts_with("application/json")),
        "DASHBOARD_HTTP_CONTENT_TYPE"
    );
    let bytes = to_bytes(body, 65_536)
        .await
        .unwrap_or_else(|_| panic!("DASHBOARD_HTTP_BODY"));
    let value = serde_json::from_slice(&bytes).unwrap_or_else(|_| panic!("DASHBOARD_HTTP_JSON"));
    (parts.headers, value)
}

/** Kiểm DTO revision 1, tên NFC và đúng owner; trả ID canonical để đọc lại. */
fn assert_created_dashboard(value: &Value, workspace: Uuid, owner: Uuid) -> Uuid {
    let id = value["id"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok())
        .unwrap_or_else(|| panic!("DASHBOARD_CREATED_ID"));
    let created = value["createdAt"]
        .as_str()
        .unwrap_or_else(|| panic!("DASHBOARD_CREATED_TIME"));
    assert!(created.ends_with('Z') && chrono::DateTime::parse_from_rfc3339(created).is_ok());
    assert_eq!(
        *value,
        json!({
            "id": id, "workspaceId": workspace, "ownerId": owner, "name": CREATED_NAME,
            "schemaVersion": 1, "revision": 1, "widgets": [],
            "createdAt": created, "updatedAt": created
        })
    );
    id
}

/** Kiểm list kết thúc và không mất field khi dùng metadata projection riêng. */
fn assert_list(value: &Value) -> &[Value] {
    let items = value["items"]
        .as_array()
        .unwrap_or_else(|| panic!("DASHBOARD_LIST_ITEMS"));
    assert_eq!(value.as_object().map(serde_json::Map::len), Some(2));
    assert!(value.get("nextCursor").is_some_and(Value::is_null));
    items
}

/** So sánh projection của list với detail, không lấy widgets từ route list. */
fn assert_metadata(item: &Value, detail: &Value) {
    let mut expected = detail.clone();
    expected.as_object_mut().unwrap().remove("widgets");
    assert_eq!(*item, expected);
}

/** Kiểm race và đối soát sau mất response, cùng rollback khi một binding không hợp lệ. */
async fn verify_dashboard_cas(router: &Router, input: &TestInput, path: &str, device_id: Uuid) {
    let owner = &input.owner;
    let workspace = input.workspace_id;
    let widget = json!({"id":"temperature_main","type":"VALUE","binding":{"deviceId":device_id,"stream":"temperature"},
        "layout":{"x":0,"y":0,"w":4,"h":2},"mobileOrder":2147483647});
    let patch = |body, revision| {
        call_with_revision(
            router,
            owner,
            workspace,
            Method::PATCH,
            path,
            Some(body),
            revision,
        )
    };
    for (revision, status, code) in [
        (
            None,
            StatusCode::PRECONDITION_REQUIRED,
            "PRECONDITION_REQUIRED",
        ),
        (Some("W/\"1\""), StatusCode::BAD_REQUEST, "INVALID_IF_MATCH"),
    ] {
        let (_, error) = expect_json(
            patch(json!({"widgets":[widget]}), revision).await,
            status,
            "no-store",
        )
        .await;
        assert_eq!(error["error"]["code"], code);
    }
    let denied = call_with_revision(
        router,
        &input.same_workspace_admin,
        workspace,
        Method::PATCH,
        path,
        Some(json!({"name":"Hidden"})),
        None,
    )
    .await;
    let (_, denied) = expect_json(denied, StatusCode::NOT_FOUND, "no-store").await;
    assert_eq!(denied["error"]["code"], "DASHBOARD_NOT_FOUND");
    let (first, second) = tokio::join!(
        patch(
            json!({"name":"First writer","widgets":[widget]}),
            Some("\"1\"")
        ),
        patch(
            json!({"name":"Second writer","widgets":[widget]}),
            Some("\"1\"")
        ),
    );
    let (winner, loser) = if first.status() == StatusCode::OK {
        (first, second)
    } else {
        (second, first)
    };
    let (headers, winner) = expect_json(winner, StatusCode::OK, "private, no-store").await;
    assert_eq!(headers[header::ETAG], "\"2\"");
    assert_eq!(winner["widgets"], json!([widget]));
    let (_, loser) = expect_json(loser, StatusCode::PRECONDITION_FAILED, "no-store").await;
    assert_eq!(loser["error"]["code"], "VERSION_CONFLICT");
    assert_eq!(loser["error"]["details"], json!({"currentRevision":2}));

    let mut invalid = widget.clone();
    invalid["id"] = json!("unavailable");
    invalid["mobileOrder"] = json!(5);
    invalid["layout"]["x"] = json!(4);
    invalid["binding"]["deviceId"] = json!(input.cas_foreign_device_id.unwrap_or_else(Uuid::nil));
    let (_, invalid) = expect_json(
        patch(
            json!({"name":"Must roll back","widgets":[widget,invalid]}),
            Some("\"2\""),
        )
        .await,
        StatusCode::UNPROCESSABLE_ENTITY,
        "no-store",
    )
    .await;
    assert_eq!(invalid["error"]["code"], "WIDGET_INVALID");
    assert_eq!(
        invalid["error"]["details"]["fieldErrors"][0],
        json!({"path":"/widgets/1/binding","code":"BINDING_UNAVAILABLE"})
    );
    let (_, reload) = expect_json(
        call(router, owner, workspace, Method::GET, path, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    assert_eq!(reload, winner);

    // Fixture PostgreSQL làm lỗi INSERT outbox sau UPDATE, buộc toàn giao dịch rollback.
    let forced = patch(json!({"name":"CAS forced outbox rollback"}), Some("\"2\"")).await;
    assert_eq!(forced.status(), StatusCode::SERVICE_UNAVAILABLE);
    let (_, reload) = expect_json(
        call(router, owner, workspace, Method::GET, path, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    assert_eq!(reload, winner);

    // Mất ACK của một no-op vẫn tiêu thụ revision; retry cùng base phải 412.
    let noop = json!({"name":winner["name"]});
    let response = patch(noop.clone(), Some("\"2\"")).await;
    assert_eq!(response.status(), StatusCode::OK);
    drop(response);
    let (_, retry) = expect_json(
        patch(noop, Some("\"2\"")).await,
        StatusCode::PRECONDITION_FAILED,
        "no-store",
    )
    .await;
    assert_eq!(retry["error"]["details"], json!({"currentRevision":3}));
    let (headers, reload) = expect_json(
        call(router, owner, workspace, Method::GET, path, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    assert_eq!(headers[header::ETAG], "\"3\"");
    assert_eq!(reload["widgets"], winner["widgets"]);

    // Fixture chuyển Device sang ARCHIVED sau no-op; PATCH toàn candidate vẫn phải kiểm binding.
    let (_, unavailable) = expect_json(
        patch(json!({"name":"Still carries old binding"}), Some("\"3\"")).await,
        StatusCode::UNPROCESSABLE_ENTITY,
        "no-store",
    )
    .await;
    assert_eq!(unavailable["error"]["code"], "WIDGET_INVALID");

    let delete = || {
        call_with_revision(
            router,
            owner,
            workspace,
            Method::DELETE,
            path,
            None,
            Some("\"3\""),
        )
    };
    let response = delete().await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert!(to_bytes(response.into_body(), 1).await.unwrap().is_empty());
    assert_eq!(delete().await.status(), StatusCode::NOT_FOUND);
    assert_eq!(
        patch(json!({"widgets":[]}), Some("\"3\"")).await.status(),
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        call(router, owner, workspace, Method::GET, path, None)
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    println!("DASHBOARD_022_STAGE_CAS_RELOAD_AND_TOMBSTONE");
}

/** Chạy nghiệm thu owner create/list/detail trên PostgreSQL disposable; runner sở hữu cleanup bên ngoài test. */
#[tokio::test]
#[ignore = "NOT RUN: requires assigned disposable lab, preseeded actors on stdin and approved iot_runtime grants"]
async fn dashboard_owner_create_read_and_lost_response_recovery() {
    let mut line = String::new();
    std::io::stdin()
        .read_line(&mut line)
        .unwrap_or_else(|_| panic!("DASHBOARD_TEST_STDIN"));
    let mut input: TestInput =
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("DASHBOARD_TEST_INPUT"));
    drop(line);
    let password = SecretString::new(std::mem::take(&mut input.database_password));
    let pool = runtime_pool(input.database_port, &password).await;
    drop(password);
    verify_dashboard_acl(&pool).await;
    verify_fixture(&pool, &input).await;
    println!("DASHBOARD_020B_STAGE_RUNTIME_ATTESTED");

    let state = HttpState::new(
        pool.clone(),
        input.signing_key,
        "https://g1.example.invalid",
    )
    .await
    .unwrap_or_else(|_| panic!("DASHBOARD_HTTP_STATE"));
    let router = integrated_lab_router(state);
    let a = input.workspace_id;
    let b = input.other_workspace_id;
    let owner = &input.owner;
    let admin = &input.same_workspace_admin;
    let foreign = &input.cross_workspace_admin;
    for (actor, workspace) in [(owner, a), (admin, a), (foreign, b)] {
        let (_, me) = expect_json(
            call(&router, actor, workspace, Method::GET, "/api/v1/me", None).await,
            StatusCode::OK,
            "no-store",
        )
        .await;
        assert_eq!(
            me["id"],
            actor.user_id.to_string(),
            "DASHBOARD_FIXTURE_SESSION_ACTOR"
        );
        let (_, list) = expect_json(
            call(&router, actor, workspace, Method::GET, COLLECTION, None).await,
            StatusCode::OK,
            "private, no-store",
        )
        .await;
        assert!(assert_list(&list).is_empty(), "DASHBOARD_FIXTURE_NOT_FRESH");
    }

    let create = json!({"name": "  Batch 1 Cafe\u{301}  ", "schemaVersion": 1, "widgets": []});
    let (_, created) = expect_json(
        call(
            &router,
            owner,
            a,
            Method::POST,
            COLLECTION,
            Some(create.clone()),
        )
        .await,
        StatusCode::CREATED,
        "private, no-store",
    )
    .await;
    let id = assert_created_dashboard(&created, a, owner.user_id);
    let path = format!("{COLLECTION}/{id}");
    let (headers, read) = expect_json(
        call(&router, owner, a, Method::GET, &path, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    assert_eq!(headers[header::ETAG], "\"1\"");
    assert_eq!(created, read);
    let (_, listed) = expect_json(
        call(&router, owner, a, Method::GET, COLLECTION, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    let list = assert_list(&listed);
    assert_eq!(list.len(), 1);
    assert_metadata(&list[0], &created);
    println!("DASHBOARD_020B_STAGE_CANONICAL_CREATE_READ");

    for (actor, workspace) in [(admin, a), (foreign, b)] {
        let (_, list) = expect_json(
            call(&router, actor, workspace, Method::GET, COLLECTION, None).await,
            StatusCode::OK,
            "private, no-store",
        )
        .await;
        assert!(assert_list(&list).is_empty());
        let (_, denied) = expect_json(
            call(&router, actor, workspace, Method::GET, &path, None).await,
            StatusCode::NOT_FOUND,
            "no-store",
        )
        .await;
        assert_eq!(denied["error"]["code"], "DASHBOARD_NOT_FOUND");
        assert_eq!(denied["error"]["details"], json!({}));
    }
    for foreign_path in [COLLECTION, path.as_str()] {
        let (_, denied) = expect_json(
            call(&router, foreign, a, Method::GET, foreign_path, None).await,
            StatusCode::FORBIDDEN,
            "no-store",
        )
        .await;
        assert_eq!(denied["error"]["code"], "FORBIDDEN");
    }
    println!("DASHBOARD_020B_STAGE_OWNER_AND_WORKSPACE_ISOLATION");

    // Cùng tên là một ý định mới. Bỏ toàn bộ response sau khi handler hoàn tất để mô phỏng mất ACK HTTP.
    drop(call(&router, owner, a, Method::POST, COLLECTION, Some(create)).await);
    let (_, recovery) = expect_json(
        call(&router, owner, a, Method::GET, COLLECTION, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    let items = assert_list(&recovery);
    assert_eq!(items.len(), 2);
    assert!(items.iter().all(|item| item["name"] == CREATED_NAME));
    let original = items
        .iter()
        .find(|item| item["id"] == id.to_string())
        .unwrap();
    let recovered = items
        .iter()
        .find(|item| item["id"] != id.to_string())
        .unwrap();
    assert_metadata(original, &created);
    let recovered_id = recovered["id"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok())
        .unwrap_or_else(|| panic!("DASHBOARD_RECOVERED_ID"));
    let recovered_path = format!("{COLLECTION}/{recovered_id}");
    let (headers, detail) = expect_json(
        call(&router, owner, a, Method::GET, &recovered_path, None).await,
        StatusCode::OK,
        "private, no-store",
    )
    .await;
    assert_eq!(headers[header::ETAG], "\"1\"");
    assert_eq!(
        assert_created_dashboard(&detail, a, owner.user_id),
        recovered_id
    );
    assert_metadata(recovered, &detail);
    println!("DASHBOARD_020B_STAGE_LOST_POST_RECOVERED");

    if let Some(device_id) = input.cas_device_id {
        verify_dashboard_cas(&router, &input, &path, device_id).await;
    }
    if input.cas_malformed_storage {
        // Fixture đặt widget dạng mảng vị trí vào JSONB của dashboard thứ hai sau khi xóa dashboard đầu.
        let (_, error) = expect_json(
            call(&router, owner, a, Method::GET, &recovered_path, None).await,
            StatusCode::SERVICE_UNAVAILABLE,
            "no-store",
        )
        .await;
        assert_eq!(error["error"]["code"], "SERVICE_UNAVAILABLE");
        assert_eq!(error["error"]["details"], json!({}));
        println!("DASHBOARD_022_STAGE_MALFORMED_JSONB_DENIED");
    }

    drop(router);
    pool.close().await;
    assert!(pool.is_closed());
    println!("DASHBOARD_020B_STAGE_POOL_CLOSED");
}
