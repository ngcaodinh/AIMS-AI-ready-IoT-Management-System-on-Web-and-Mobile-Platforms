"""HTTP và PostgreSQL observer cho lát nghiệm thu template tổng hợp FEAT-TN-005."""

import hashlib
import json
import re
import urllib.request
from uuid import UUID


PROJECTION_FIELDS = (
    "templates", "streams", "enumValues", "capabilities", "versions", "auditSuccess",
)
AUDIT_SUCCESS_RESOURCE_BY_ACTION = {
    "TEMPLATE_CREATED": "TEMPLATE",
    "TEMPLATE_DRAFT_CHANGED": "TEMPLATE",
    "TEMPLATE_PUBLISHED": "TEMPLATE_VERSION",
}
CREATE_STATUS_ALLOWLIST = frozenset((
    400, 401, 403, 404, 409, 412, 413, 415, 422, 428, 429, 500, 503,
))
CREATE_ERROR_CODE_ALLOWLIST = frozenset((
    "AUTH_CONTEXT_MISMATCH", "AUTH_INVALID", "CSRF_INVALID", "DRAFT_EXISTS",
    "FORBIDDEN", "IMMUTABLE_SCHEMA", "PASSWORD_CHANGE_REQUIRED", "RATE_LIMITED",
    "RESOURCE_NOT_FOUND", "SESSION_EXPIRED", "SESSION_REVOKED", "SERVICE_UNAVAILABLE",
    "STREAM_INVALID", "VALIDATION_ERROR", "VERSION_CONFLICT", "WORKSPACE_REQUIRED",
))
# Oracle độc lập chỉ đọc các bảng cần đối soát; biến psql nhận UUID đã chuẩn hóa và mọi mảng có thứ tự ổn định.
READ_ONLY_PROJECTION_SQL = r"""BEGIN READ ONLY;
SELECT jsonb_build_object(
    'database', current_database(),
    'role', current_user,
    'transactionReadOnly', current_setting('transaction_read_only'),
    'templates', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'templateId', t.template_id::text,
            'name', t.name,
            'model', t.model,
            'description', t.description,
            'status', t.lifecycle_status,
            'createdByUserId', t.created_by_user_id::text,
            'revision', t.revision,
            'createdAt', t.created_at,
            'updatedAt', t.updated_at
        ) ORDER BY t.template_id)
        FROM public.templates AS t
        WHERE t.workspace_id = :'workspace_id'::uuid
          AND t.created_by_user_id = :'actor_id'::uuid
    ), '[]'::jsonb),
    'streams', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'templateId', s.template_id::text,
            'key', s.stream_key,
            'displayName', s.display_name,
            'type', s.data_type,
            'direction', s.direction,
            'channelKind', s.channel_kind,
            'unit', s.unit,
            'min', s.min_value,
            'max', s.max_value,
            'stringMaxLength', s.string_max_length,
            'defaultValue', s.default_value,
            'revision', s.revision
        ) ORDER BY s.template_id, s.stream_key)
        FROM public.template_draft_streams AS s
        WHERE s.workspace_id = :'workspace_id'::uuid
          AND EXISTS (
              SELECT 1 FROM public.templates AS t
              WHERE t.workspace_id = s.workspace_id
                AND t.template_id = s.template_id
                AND t.created_by_user_id = :'actor_id'::uuid
          )
    ), '[]'::jsonb),
    'enumValues', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'templateId', e.template_id::text,
            'key', e.stream_key,
            'value', e.enum_value
        ) ORDER BY e.template_id, e.stream_key, e.enum_value)
        FROM public.template_draft_enum_values AS e
        WHERE e.workspace_id = :'workspace_id'::uuid
          AND EXISTS (
              SELECT 1 FROM public.templates AS t
              WHERE t.workspace_id = e.workspace_id
                AND t.template_id = e.template_id
                AND t.created_by_user_id = :'actor_id'::uuid
          )
    ), '[]'::jsonb),
    'capabilities', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'templateId', c.template_id::text,
            'key', c.stream_key,
            'commandType', c.command_type,
            'safeValue', c.safe_value
        ) ORDER BY c.template_id, c.stream_key, c.command_type)
        FROM public.template_draft_capabilities AS c
        WHERE c.workspace_id = :'workspace_id'::uuid
          AND EXISTS (
              SELECT 1 FROM public.templates AS t
              WHERE t.workspace_id = c.workspace_id
                AND t.template_id = c.template_id
                AND t.created_by_user_id = :'actor_id'::uuid
          )
    ), '[]'::jsonb),
    'versions', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'templateId', v.template_id::text,
            'versionId', v.template_version_id::text,
            'version', v.version_number,
            'name', v.name,
            'model', v.model,
            'publishedByUserId', v.published_by_user_id::text,
            'contentDigest', encode(v.content_digest, 'hex'),
            'publishedAt', v.published_at
        ) ORDER BY v.template_id, v.version_number, v.template_version_id)
        FROM public.template_versions AS v
        WHERE v.workspace_id = :'workspace_id'::uuid
          AND EXISTS (
              SELECT 1 FROM public.templates AS t
              WHERE t.workspace_id = v.workspace_id
                AND t.template_id = v.template_id
                AND t.created_by_user_id = :'actor_id'::uuid
          )
    ), '[]'::jsonb),
    'auditSuccess', COALESCE((
        -- Resource identity là snapshot lịch sử, nên lọc theo tenant/actor/action, không tra bảng resource đang tồn tại.
        SELECT jsonb_agg(jsonb_build_object(
            'eventId', a.audit_event_id::text,
            'eventType', a.event_type,
            'resourceType', a.resource_type,
            'resourceId', a.resource_id,
            'outcome', a.outcome,
            'reasonCode', a.reason_code
        ) ORDER BY a.audit_event_id)
        FROM public.audit_events AS a
        WHERE a.workspace_id = :'workspace_id'::uuid
          AND a.actor_user_id = :'actor_id'::uuid
          AND a.outcome = 'SUCCESS'
          AND a.event_type IN ('TEMPLATE_CREATED', 'TEMPLATE_DRAFT_CHANGED', 'TEMPLATE_PUBLISHED')
    ), '[]'::jsonb)
)::text;
COMMIT;"""


def _canonical_json_bytes(value):
    """Tuần tự hóa JSON ổn định để phép so sánh không gộp boolean với số.

    Input
    Param: value — JSON-compatible DTO or database projection held in memory.
    Output: UTF-8 canonical bytes with sorted object keys and preserved array order.
    Errors: TypeError or ValueError if the value cannot be represented as strict JSON.
    """
    return json.dumps(
        value,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
        allow_nan=False,
    ).encode("utf-8")


def _json_bytes_equal(left, right):
    """So sánh hai giá trị JSON theo bytes để giữ nguyên khác biệt kiểu và thứ tự mảng.

    Input
    Param: left, right — giá trị JSON cần đối chiếu sau chuẩn hóa key object.
    Output: true chỉ khi serialization JSON xác định giống hệt nhau.
    Errors: Giá trị không biểu diễn được thành JSON hợp lệ trả false để caller fail-closed.
    """
    try:
        return _canonical_json_bytes(left) == _canonical_json_bytes(right)
    except (TypeError, ValueError):
        return False


def _validate_audit_success_rows(rows):
    """Kiểm action, resource và identity của audit success sau truy vấn scoped.

    Input
    Param: rows — hàng audit đã chọn theo workspace, actor, outcome và action allowlist.
    Errors: ValueError khi action/resource lệch writer hoặc identity không phải UUID chuẩn.
    """
    expected_fields = {
        "eventId", "eventType", "resourceType", "resourceId", "outcome", "reasonCode",
    }
    event_ids = set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != expected_fields:
            raise ValueError
        event_type = row["eventType"]
        if (not isinstance(event_type, str)
                or AUDIT_SUCCESS_RESOURCE_BY_ACTION.get(event_type) != row["resourceType"]
                or row["outcome"] != "SUCCESS"
                or row["reasonCode"] is not None and not isinstance(row["reasonCode"], str)):
            raise ValueError
        try:
            event_id = str(UUID(row["eventId"]))
            resource_id = str(UUID(row["resourceId"]))
        except (TypeError, ValueError):
            raise ValueError from None
        if (event_id != row["eventId"] or resource_id != row["resourceId"]
                or event_id in event_ids):
            raise ValueError
        event_ids.add(event_id)


def _assert_create_audit_present(projection, template_id):
    """Xác minh audit CREATE dương làm đối chứng cho observer trước ca 422 đầu tiên.

    Input
    Param: projection — snapshot DB read-only ngay trước request âm đầu tiên.
    Param: template_id — root UUID nhận từ DTO POST 201 đã được kiểm hợp đồng.
    Errors: RuntimeError cố định nếu observer không thấy audit CREATE tương ứng.
    """
    try:
        expected_id = str(UUID(str(template_id)))
        audit_rows = projection["auditSuccess"]
        if not any(
                row["eventType"] == "TEMPLATE_CREATED"
                and row["resourceType"] == "TEMPLATE"
                and row["resourceId"] == expected_id
                for row in audit_rows):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_AUDIT_BASELINE") from None


def read_database_projection(database, database_name, workspace_id, actor_id):
    """Đọc projection theo workspace/actor bằng psql riêng và transaction chỉ đọc.

    Input
    Param: database — handle owner của đúng container PostgreSQL disposable.
    Param: database_name — tên DB integrated lab đã cố định bởi runner, không lấy từ request.
    Param: workspace_id, actor_id — UUID synthetic dùng scope membership và root do run sở hữu.
    Output: projection chuẩn hóa của root, child, version và các action audit success trong RAM.
    Errors: RuntimeError cố định nếu container, database, role, transaction, action/resource audit hoặc projection sai.
    Side effects: chỉ mở psql local qua Unix socket; không ghi dữ liệu hay cấp quyền mới.
    """
    try:
        workspace = str(UUID(str(workspace_id)))
        actor = str(UUID(str(actor_id)))
        container = database.CONTAINER
        if (not re.fullmatch(r"[0-9a-f]{64}", container)
                or database_name != "iot_platform_lab"):
            raise ValueError
        arguments = (
            "exec", "-i", container, "psql", "-X", "-q", "-A", "-t", "-w",
            "-v", "ON_ERROR_STOP=1",
            "--set", f"workspace_id={workspace}",
            "--set", f"actor_id={actor}",
            "-h", "/tmp", "-U", database.ADMIN, "-d", database_name,
        )
        result = database.docker(
            *arguments, input_text=READ_ONLY_PROJECTION_SQL, check=False,
        )
        if result.returncode:
            raise ValueError
        value = json.loads(result.stdout)
        expected_fields = {"database", "role", "transactionReadOnly", *PROJECTION_FIELDS}
        if (not isinstance(value, dict) or set(value) != expected_fields
                or value["database"] != database_name
                or value["role"] != database.ADMIN
                or value["transactionReadOnly"] != "on"
                or any(not isinstance(value[field], list) for field in PROJECTION_FIELDS)
                or any(not isinstance(row, dict) for field in PROJECTION_FIELDS for row in value[field])):
            raise ValueError
        _validate_audit_success_rows(value["auditSuccess"])
    except (AttributeError, KeyError, TypeError, ValueError, OSError, RuntimeError):
        raise RuntimeError("WRITE_ACCEPTANCE_DB_ORACLE") from None
    return {field: value[field] for field in PROJECTION_FIELDS}


def projection_receipt(projection):
    """Tạo evidence ổn định chỉ gồm số hàng theo bảng và hash projection đầy đủ.

    Input
    Param: projection — các hàng đã được observer kiểm role/database/read-only.
    Output: counts theo relation và SHA-256 của JSON bytes chuẩn hóa có phân biệt type; không chứa ID hay schema thô.
    Errors: RuntimeError nếu thiếu relation hoặc projection không serialize được.
    """
    if not isinstance(projection, dict) or set(projection) != set(PROJECTION_FIELDS):
        raise RuntimeError("WRITE_ACCEPTANCE_DB_PROJECTION")
    try:
        encoded = _canonical_json_bytes(projection)
        counts = {field: len(projection[field]) for field in PROJECTION_FIELDS}
    except (TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DB_PROJECTION") from None
    return {"counts": counts, "sha256": hashlib.sha256(encoded).hexdigest()}


def assert_projection_unchanged(before, after):
    """Từ chối kết quả âm tính nếu bất kỳ root, child, revision, version hoặc audit nào đổi.

    Input
    Param: before, after — hai projection đầy đủ từ các psql read-only độc lập.
    Errors: RuntimeError nếu JSON bytes khác nhau, kể cả boolean/số, rows, normalized schema, revision hoặc audit success.
    """
    if not _json_bytes_equal(before, after):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_DB_CHANGED")


def validate_error_response(status, value, expected_path, expected_code, scenario):
    """Chỉ nhận HTTP 422 có field lỗi đúng và correlation ID là chuỗi UUID.

    Input
    Param: status, value — response HTTP đã được đọc có giới hạn và parse JSON.
    Param: expected_path, expected_code — field lỗi contract do scenario tổng hợp xác định.
    Param: scenario — nhãn cố định của ca kiểm, không lấy từ response.
    Output: receipt an toàn gồm status, path/code và trạng thái correlation UUID.
    Errors: RuntimeError theo nhãn scenario nếu status, envelope, path hoặc code lệch.
    """
    stage = re.sub(r"[^A-Z0-9_]", "", scenario)
    marker = f"WRITE_ACCEPTANCE_{stage}_HTTP"
    try:
        if status != 422 or not isinstance(value, dict) or set(value) != {"error"}:
            raise ValueError
        error = value["error"]
        if (not isinstance(error, dict)
                or set(error) != {"code", "message", "details", "correlationId"}
                or error["code"] != "STREAM_INVALID"
                or not isinstance(error["message"], str)
                or type(error["correlationId"]) is not str
                or not error["message"]
                or not isinstance(error["details"], dict)
                or set(error["details"]) != {"fieldErrors"}
                or not isinstance(error["details"]["fieldErrors"], list)
                or len(error["details"]["fieldErrors"]) != 1):
            raise ValueError
        field_error = error["details"]["fieldErrors"][0]
        if (not isinstance(field_error, dict) or set(field_error) != {"path", "code"}
                or field_error["path"] != expected_path
                or field_error["code"] != expected_code):
            raise ValueError
        UUID(error["correlationId"])
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(marker) from None
    return {
        "status": 422,
        "code": "STREAM_INVALID",
        "field": expected_path,
        "fieldCode": expected_code,
        "correlationIdValid": True,
    }


def _request(http_json, opener, backend_url, path, method, token, workspace_id,
             stage, body=None, revision=None):
    """Gửi request tới route loopback với bearer, scope và body synthetic đã chọn.

    Input
    Param: http_json, opener — reader giới hạn response và opener chặn proxy/redirect.
    Param: backend_url, path, method — origin loopback cùng route nội bộ cố định.
    Param: token, workspace_id — actor synthetic đã đăng nhập và tenant đang kiểm.
    Param: stage — nhãn cố định cho lỗi transport đã lọc.
    Param: body, revision — payload JSON tổng hợp và revision dùng cho If-Match nếu có.
    Output: status và object JSON; Errors: reader chuyển lỗi transport sang marker cố định.
    Side effects: request chỉ tới API listener loopback do runner sở hữu.
    """
    headers = {
        "Authorization": "Bearer " + token,
        "X-Workspace-Id": str(UUID(str(workspace_id))),
    }
    data = None
    if body is not None:
        data = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if revision is not None:
        headers["If-Match"] = f'"{revision}"'
    request = urllib.request.Request(
        backend_url + path, data=data, headers=headers, method=method,
    )
    return http_json(opener, request, stage)


def _validate_draft(value, workspace_id, expected_name, expected_streams=None,
                    expected_commands=None, stage="DRAFT"):
    """Kiểm tra chuỗi UUID và JSON types trong root DTO, rồi xác nhận PATCH read-back.

    Input
    Param: value — DTO JSON từ POST hoặc GET thật.
    Param: workspace_id — tenant synthetic đã chọn từ Admin run-owned.
    Param: expected_name, expected_streams, expected_commands — phần schema baseline cần giữ.
    Param: stage — nhãn lỗi nội bộ cố định.
    Output: UUID root và revision dương của draft DRAFT trong workspace đã chọn.
    Errors: RuntimeError nếu status shape, metadata, schemaVersion hoặc typed schema lệch contract.
    """
    marker = "WRITE_ACCEPTANCE_TEMPLATE_" + re.sub(r"[^A-Z0-9_]", "", stage)
    try:
        if not isinstance(value, dict):
            raise ValueError
        if type(value["id"]) is not str or type(value["workspaceId"]) is not str:
            raise ValueError
        template_id = str(UUID(value["id"]))
        if (str(UUID(value["workspaceId"])) != str(UUID(str(workspace_id)))
                or value["status"] != "DRAFT"
                or type(value["schemaVersion"]) is not int
                or value["schemaVersion"] != 1
                or not isinstance(value["revision"], int)
                or isinstance(value["revision"], bool)
                or value["revision"] < 1
                or value["name"] != expected_name
                or value["model"] != "G1_TEST_MODEL"
                or not isinstance(value["streams"], list)
                or not isinstance(value["commands"], list)):
            raise ValueError
        if (expected_streams is not None
                and not _json_bytes_equal(value["streams"], expected_streams)):
            raise ValueError
        if (expected_commands is not None
                and not _json_bytes_equal(value["commands"], expected_commands)):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(marker) from None
    return template_id, value["revision"]


def _create_failure_marker(status, value):
    """Dựng marker CREATE từ status/code allowlist khi correlation ID là chuỗi UUID hợp lệ."""
    safe_status = status if type(status) is int and status in CREATE_STATUS_ALLOWLIST else "OTHER"
    error_code = "UNKNOWN"
    if isinstance(value, dict) and set(value) == {"error"}:
        error = value["error"]
        if (isinstance(error, dict)
                and set(error) == {"code", "message", "details", "correlationId"}
                and isinstance(error["code"], str)
                and isinstance(error["message"], str)
                and isinstance(error["details"], dict)
                and type(error["correlationId"]) is str
                and error["code"] in CREATE_ERROR_CODE_ALLOWLIST):
            try:
                UUID(error["correlationId"])
            except (KeyError, TypeError, ValueError):
                pass
            else:
                error_code = error["code"]
    return f"WRITE_ACCEPTANCE_TEMPLATE_CREATE_STATUS_{safe_status}_{error_code}"


def _is_stream_order_only_mismatch(value, expected_streams):
    """Nhận diện permutation chính xác để tách lỗi thứ tự khỏi sai field DTO."""
    if not isinstance(value, dict):
        return False
    actual_streams = value.get("streams")
    if (not isinstance(actual_streams, list) or len(actual_streams) != len(expected_streams)
            or not all(isinstance(stream, dict) for stream in actual_streams)):
        return False
    try:
        actual = sorted(_canonical_json_bytes(stream) for stream in actual_streams)
        expected = sorted(_canonical_json_bytes(stream) for stream in expected_streams)
    except (TypeError, ValueError):
        return False
    return actual == expected and actual_streams != expected_streams


def run_template_acceptance_smoke(database, database_name, backend_url, opener, fixture_password,
                                 fixture, login, http_json):
    """Chạy ba ca HTTP 422 với observer độc lập, audit CREATE đối chứng và receipt đã loại dữ liệu.

    Input
    Param: database — container DB disposable có owner chỉ dùng cho psql read-only observer.
    Param: database_name — tên DB integrated lab cố định; không nhắm DB canonical.
    Param: backend_url, opener — API loopback do integrated runner sở hữu, không qua proxy.
    Param: fixture_password, fixture — actor/workspace synthetic đã được seed bởi Auth Lab.
    Param: login, http_json — login/session và decoder HTTP dùng chung của integrated runner.
    Output: status/path/code, revision bất biến, counts và hash; không chứa token, ID hoặc body.
    Errors: RuntimeError cố định nếu API contract, audit đối chứng, read-back hay projection atomicity lệch.
    Side effects: tạo một draft hợp lệ để làm baseline trong DB disposable; container bị xóa ở caller.
    """
    try:
        workspace_id = str(UUID(str(fixture["workspaceId"])))
        actor_id = str(UUID(str(fixture["adminUserId"])))
        token = login(
            opener, backend_url, fixture["adminEmail"], fixture_password,
            actor_id, "WRITE_ACCEPTANCE_TEMPLATE_ADMIN",
        )
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_FIXTURE") from None

    baseline_name = "Synthetic 005 acceptance draft"
    fan_stream = {
        "key": "fan", "type": "BOOLEAN", "channelKind": "STATE",
        "direction": "READ_WRITE", "default": True,
    }
    reported_stream = {
        "key": "reported", "type": "BOOLEAN", "channelKind": "STATE",
        "direction": "READ",
    }
    temperature_stream = {
        "key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
        "direction": "READ", "unit": "C", "min": -20, "max": 100,
    }
    # GET sắp child theo stream_key; gửi baseline cùng thứ tự để DTO giữ phép so sánh list chính xác.
    baseline_streams = [fan_stream, reported_stream, temperature_stream]
    baseline_commands = [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}]
    baseline_body = {
        "name": baseline_name,
        "model": "G1_TEST_MODEL",
        "streams": baseline_streams,
        "commands": baseline_commands,
    }
    status, created = _request(
        http_json, opener, backend_url, "/api/v1/templates", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_CREATE", baseline_body,
    )
    if status != 201:
        raise RuntimeError(_create_failure_marker(status, created))
    if _is_stream_order_only_mismatch(created, baseline_streams):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_CREATE_DTO_STREAM_ORDER")
    template_id, revision = _validate_draft(
        created, workspace_id, baseline_name, baseline_streams,
        baseline_commands, "CREATE_DTO",
    )
    template_path = "/api/v1/templates/" + template_id
    status, before_draft = _request(
        http_json, opener, backend_url, template_path, "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_READ_BEFORE",
    )
    _validate_draft(
        before_draft, workspace_id, baseline_name, baseline_streams,
        baseline_commands, "READ_BEFORE",
    )
    if status != 200 or not _json_bytes_equal(before_draft, created):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_CREATE_READBACK")

    cases = []
    cases_to_run = (
        (
            "POST_DUPLICATE_KEY",
            {
                "name": "Synthetic duplicate key candidate",
                "model": "G1_TEST_MODEL",
                "streams": [
                    {"key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
                     "direction": "READ", "min": 0, "max": 40},
                    {"key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
                     "direction": "READ", "min": 0, "max": 50},
                ],
                "commands": [],
            },
            "/streams/1/key", "DUPLICATE", "/api/v1/templates",
        ),
        (
            "POST_READ_SET_VALUE",
            {
                "name": "Synthetic read only candidate",
                "model": "G1_TEST_MODEL",
                "streams": [
                    {"key": "status", "type": "BOOLEAN", "channelKind": "STATE",
                     "direction": "READ"},
                ],
                "commands": [{"type": "SET_VALUE", "stream": "status", "safeValue": True}],
            },
            "/commands/0/stream", "INCOMPATIBLE", "/api/v1/templates",
        ),
    )
    for scenario, body, path, field_code, route in cases_to_run:
        before = read_database_projection(database, database_name, workspace_id, actor_id)
        if not cases:
            _assert_create_audit_present(before, template_id)
        http_failure = None
        try:
            status, response = _request(
                http_json, opener, backend_url, route, "POST", token,
                workspace_id, "WRITE_ACCEPTANCE_" + scenario, body,
            )
            error = validate_error_response(status, response, path, field_code, scenario)
        except RuntimeError as failure:
            http_failure = failure
        after = read_database_projection(database, database_name, workspace_id, actor_id)
        assert_projection_unchanged(before, after)
        if http_failure is not None:
            raise http_failure
        cases.append({
            "scenario": scenario,
            **error,
            "databaseUnchanged": True,
            "databaseBefore": projection_receipt(before),
            "databaseAfter": projection_receipt(after),
        })

    before_projection = read_database_projection(database, database_name, workspace_id, actor_id)
    status, current_draft = _request(
        http_json, opener, backend_url, template_path, "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PATCH_READ_BEFORE",
    )
    _, current_revision = _validate_draft(
        current_draft, workspace_id, baseline_name, baseline_streams,
        baseline_commands, "PATCH_READ_BEFORE",
    )
    if status != 200 or current_revision != revision:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PATCH_BASELINE")
    patch_body = {
        "name": "Synthetic 005 patch candidate",
        "streams": [
            {**fan_stream, "direction": "READ"},
            reported_stream,
            temperature_stream,
        ],
    }
    patch_failure = None
    try:
        status, response = _request(
            http_json, opener, backend_url, template_path, "PATCH", token,
            workspace_id, "WRITE_ACCEPTANCE_PATCH_MATCHING_REVISION", patch_body,
            current_revision,
        )
        patch_error = validate_error_response(
            status, response, "/commands/0/stream", "INCOMPATIBLE", "PATCH_MATCHING_REVISION",
        )
    except RuntimeError as failure:
        patch_failure = failure
    readback_failure = None
    after_draft = None
    try:
        status, after_draft = _request(
            http_json, opener, backend_url, template_path, "GET", token,
            workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PATCH_READ_AFTER",
        )
    except RuntimeError as failure:
        readback_failure = failure
    after_projection = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_projection, after_projection)
    if patch_failure is not None:
        raise patch_failure
    if readback_failure is not None:
        raise readback_failure
    _validate_draft(
        after_draft, workspace_id, baseline_name, baseline_streams,
        baseline_commands, "PATCH_READ_AFTER",
    )
    if status != 200 or not _json_bytes_equal(after_draft, current_draft):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PATCH_READBACK")
    cases.append({
        "scenario": "PATCH_MATCHING_REVISION",
        **patch_error,
        "revision": current_revision,
        "revisionUnchanged": True,
        "schemaUnchanged": True,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_projection),
        "databaseAfter": projection_receipt(after_projection),
    })
    return {
        "phase": "template",
        "cases": cases,
        "finalDatabase": projection_receipt(after_projection),
        "observer": "independent_owner_read_only_transaction",
    }
