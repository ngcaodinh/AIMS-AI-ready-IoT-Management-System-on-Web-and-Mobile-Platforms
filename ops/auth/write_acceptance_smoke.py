"""HTTP và PostgreSQL observer cho lát nghiệm thu template tổng hợp FEAT-TN-005."""

import hashlib
import json
import re
import threading
from concurrent.futures import ThreadPoolExecutor
import urllib.error
import urllib.request
from uuid import UUID, uuid4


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
DEVICE_DETAIL_BASE_FIELDS = frozenset((
    "id", "workspaceId", "ownerId", "templateVersionId", "serial", "name", "model",
    "room", "tags", "lifecycle", "connectivity", "lastSeen", "firmwareVersion",
    "firmwareDigest", "hardwareRevision", "credentialStatus", "maintenance", "capabilities",
    "revision", "createdAt", "updatedAt",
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


DEVICE_PROJECTION_FIELDS = (
    "scopeCounts", "devices", "runtimes", "actuators", "capabilities", "auditEvents",
)
DEVICE_SERIAL_PATTERN = re.compile(r"INT0508-DEVICE-[0-9a-f]{16}")
READ_ONLY_DEVICE_PROJECTION_SQL = r"""BEGIN READ ONLY;
SELECT jsonb_build_object(
    'database', current_database(),
    'role', current_user,
    'transactionReadOnly', current_setting('transaction_read_only'),
    'scopeCounts', jsonb_build_array(
        jsonb_build_object(
            'workspaceId', :'workspace_id'::uuid,
            'deviceCount', (SELECT count(*) FROM public.devices AS d
                            WHERE d.workspace_id = :'workspace_id'::uuid
                              AND d.serial_number = :'device_serial')
        ),
        jsonb_build_object(
            'workspaceId', :'secondary_workspace_id'::uuid,
            'deviceCount', (SELECT count(*) FROM public.devices AS d
                            WHERE d.workspace_id = :'secondary_workspace_id'::uuid
                              AND d.serial_number = :'device_serial')
        )
    ),
    'devices', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'deviceId', d.device_id::text,
            'workspaceId', d.workspace_id::text,
            'templateVersionId', d.template_version_id::text,
            'ownerUserId', d.owner_user_id::text,
            'serial', d.serial_number,
            'name', d.name,
            'model', d.model,
            'lifecycle', d.lifecycle_status,
            'revision', d.revision,
            'hardwareRevision', d.hardware_revision,
            'firmwareVersion', d.firmware_version,
            'firmwareDigest', CASE WHEN d.firmware_digest IS NULL THEN NULL ELSE encode(d.firmware_digest, 'hex') END,
            'createdAt', d.created_at,
            'updatedAt', d.updated_at
        ) ORDER BY d.device_id)
        FROM public.devices AS d
        WHERE d.serial_number = :'device_serial'
    ), '[]'::jsonb),
    'runtimes', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'workspaceId', r.workspace_id::text,
            'deviceId', r.device_id::text,
            'presenceState', r.presence_state,
            'ingestionSequence', r.ingestion_sequence,
            'connectionGeneration', r.connection_generation,
            'maintenanceEpoch', r.maintenance_epoch,
            'maintenance', r.maintenance,
            'lastSeenAt', r.last_seen_at,
            'currentBootId', r.current_boot_id
        ) ORDER BY r.workspace_id, r.device_id)
        FROM public.device_runtime AS r
        WHERE r.device_id IN (
            SELECT d.device_id FROM public.devices AS d WHERE d.serial_number = :'device_serial'
        )
    ), '[]'::jsonb),
    'actuators', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'workspaceId', s.workspace_id::text,
            'deviceId', s.device_id::text,
            'streamKey', s.stream_key,
            'templateVersionId', s.pinned_template_version_id::text,
            'manualEpoch', s.manual_epoch,
            'lastReportedValue', s.last_reported_value,
            'lastReportedAt', s.last_reported_at,
            'reportedSource', s.reported_source,
            'unresolvedCommandId', s.unresolved_command_id::text
        ) ORDER BY s.workspace_id, s.device_id, s.stream_key)
        FROM public.actuator_states AS s
        WHERE s.device_id IN (
            SELECT d.device_id FROM public.devices AS d WHERE d.serial_number = :'device_serial'
        )
    ), '[]'::jsonb),
    'capabilities', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'streamKey', c.stream_key,
            'commandType', c.command_type,
            'safeValue', c.safe_value
        ) ORDER BY c.stream_key, c.command_type)
        FROM public.datastream_capabilities AS c
        WHERE c.workspace_id = :'workspace_id'::uuid
          AND c.template_version_id = :'template_version_id'::uuid
          AND c.command_type = 'SET_VALUE'
    ), '[]'::jsonb),
    'auditEvents', COALESCE((
        -- Audit được chọn độc lập theo actor/action, không phụ thuộc resource đang còn tồn tại.
        SELECT jsonb_agg(jsonb_build_object(
            'eventId', a.audit_event_id::text,
            'workspaceId', a.workspace_id::text,
            'actorId', a.actor_user_id::text,
            'eventType', a.event_type,
            'resourceType', a.resource_type,
            'resourceId', a.resource_id,
            'outcome', a.outcome,
            'reasonCode', a.reason_code,
            'redactedDiff', a.redacted_diff
        ) ORDER BY a.audit_event_id)
        FROM public.audit_events AS a
        WHERE a.actor_user_id = :'actor_id'::uuid
          AND a.event_type = 'DEVICE_REGISTERED'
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


def read_device_database_projection(database, database_name, workspace_id,
                                    secondary_workspace_id, actor_id,
                                    template_version_id, serial):
    """Đọc device/runtime/actuator/capability/audit bằng owner trong transaction chỉ đọc.

    Input
    Param: database, database_name — DB disposable và owner handle do runner sở hữu.
    Param: workspace_id, secondary_workspace_id, actor_id, template_version_id — UUID run-owned.
    Param: serial — serial tổng hợp có prefix và entropy cố định của lượt.
    Output: projection các row serial trên toàn DB và audit registration theo actor.
    Errors: RuntimeError cố định nếu principal, DB, transaction hoặc hình dạng projection sai.
    Side effects: chỉ gọi psql qua socket local bằng owner, không cấp quyền hoặc ghi dữ liệu.
    """
    try:
        workspace = str(UUID(str(workspace_id)))
        secondary_workspace = str(UUID(str(secondary_workspace_id)))
        actor = str(UUID(str(actor_id)))
        version = str(UUID(str(template_version_id)))
        if (workspace == secondary_workspace or not isinstance(serial, str)
                or DEVICE_SERIAL_PATTERN.fullmatch(serial) is None):
            raise ValueError
        container = database.CONTAINER
        if (not re.fullmatch(r"[0-9a-f]{64}", container)
                or database_name != "iot_platform_lab"):
            raise ValueError
        arguments = (
            "exec", "-i", container, "psql", "-X", "-q", "-A", "-t", "-w",
            "-v", "ON_ERROR_STOP=1",
            "--set", f"workspace_id={workspace}",
            "--set", f"secondary_workspace_id={secondary_workspace}",
            "--set", f"actor_id={actor}",
            "--set", f"template_version_id={version}",
            "--set", f"device_serial={serial}",
            "-h", "/tmp", "-U", database.ADMIN, "-d", database_name,
        )
        result = database.docker(
            *arguments, input_text=READ_ONLY_DEVICE_PROJECTION_SQL, check=False,
        )
        if result.returncode:
            raise ValueError
        value = json.loads(result.stdout)
        expected_fields = {
            "database", "role", "transactionReadOnly", *DEVICE_PROJECTION_FIELDS,
        }
        if (not isinstance(value, dict) or set(value) != expected_fields
                or value["database"] != database_name
                or value["role"] != database.ADMIN
                or value["transactionReadOnly"] != "on"
                or any(not isinstance(value[field], list) for field in DEVICE_PROJECTION_FIELDS)
                or any(not isinstance(row, dict) for field in DEVICE_PROJECTION_FIELDS
                       for row in value[field])):
            raise ValueError
        projection = {field: value[field] for field in DEVICE_PROJECTION_FIELDS}
        _validate_device_audit_rows(projection["auditEvents"])
    except (AttributeError, KeyError, TypeError, ValueError, OSError, RuntimeError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DB_ORACLE") from None
    return projection


def device_projection_receipt(projection):
    """Tạo receipt DB chỉ gồm số row và hash JSON type-aware, không phát serial hay ID.

    Input
    Param: projection — kết quả đã xác minh từ observer owner chỉ đọc.
    Output: counts từng relation và SHA-256 của projection canonical trong RAM.
    Errors: RuntimeError cố định nếu projection thiếu hoặc không thể serialize.
    """
    if not isinstance(projection, dict) or set(projection) != set(DEVICE_PROJECTION_FIELDS):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DB_PROJECTION")
    try:
        encoded = _canonical_json_bytes(projection)
        counts = {field: len(projection[field]) for field in DEVICE_PROJECTION_FIELDS}
    except (TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DB_PROJECTION") from None
    return {"counts": counts, "sha256": hashlib.sha256(encoded).hexdigest()}


def assert_device_projection_unchanged(before, after):
    """Từ chối mọi thay đổi candidate row, capability hoặc actor audit sau HTTP âm tính."""
    if not _json_bytes_equal(before, after):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_SCOPE_DB_CHANGED")


def _validate_device_audit_rows(rows):
    """Kiểm tra shape/identity của audit registration được chọn độc lập theo actor/action."""
    fields = {
        "eventId", "workspaceId", "actorId", "eventType", "resourceType", "resourceId",
        "outcome", "reasonCode", "redactedDiff",
    }
    event_ids = set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != fields:
            raise ValueError
        if (row["eventType"] != "DEVICE_REGISTERED"
                or row["resourceType"] != "DEVICE"
                or row["outcome"] not in ("SUCCESS", "DENIED", "FAILURE")
                or row["reasonCode"] is not None and not isinstance(row["reasonCode"], str)
                or row["redactedDiff"] is not None and not isinstance(row["redactedDiff"], dict)):
            raise ValueError
        try:
            event_id = str(UUID(row["eventId"]))
            workspace_id = str(UUID(row["workspaceId"]))
            actor_id = str(UUID(row["actorId"]))
        except (TypeError, ValueError):
            raise ValueError from None
        if (event_id != row["eventId"] or workspace_id != row["workspaceId"]
                or actor_id != row["actorId"] or event_id in event_ids):
            raise ValueError
        if row["resourceId"] is not None:
            try:
                if str(UUID(row["resourceId"])) != row["resourceId"]:
                    raise ValueError
            except (TypeError, ValueError):
                raise ValueError from None
        event_ids.add(event_id)


def _validate_device_conflict(status, value):
    """Chỉ nhận error envelope 409 DEVICE_EXISTS với correlation ID string UUID."""
    try:
        error = value["error"]
        if (status != 409 or set(value) != {"error"}
                or not isinstance(error, dict)
                or set(error) != {"code", "message", "details", "correlationId"}
                or error["code"] != "DEVICE_EXISTS"
                or not isinstance(error["message"], str) or not error["message"]
                or error["details"] != {}
                or type(error["correlationId"]) is not str):
            raise ValueError
        UUID(error["correlationId"])
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CONFLICT") from None


def _validate_registered_device(value, workspace_id, owner_id, template_version_id,
                                serial, expected_capabilities, include_next_step):
    """Kiểm DTO register/recovery và từ chối ID sai kiểu trước khi parse UUID.

    Input
    Param: value — DTO HTTP cần xác thực đầy đủ trước khi dùng trong oracle.
    Param: workspace_id — workspace run-owned dùng để kiểm tra cô lập.
    Param: owner_id — actor run-owned phải là chủ sở hữu thiết bị.
    Param: template_version_id — version run-owned được pin trên response.
    Param: serial — serial synthetic đã chọn cho request hiện hành.
    Param: expected_capabilities — tập capability đã đọc từ fixture PostgreSQL.
    Param: include_next_step — yêu cầu trường đăng ký chỉ có trong response tạo mới.
    Output: UUID thiết bị canonical sau khi mọi ID response là chuỗi hợp lệ.
    Errors: RuntimeError marker cố định khi shape, kiểu, identity hoặc trạng thái sai.
    """
    fields = {
        "id", "workspaceId", "ownerId", "templateVersionId", "serial", "name", "model",
        "room", "tags", "lifecycle", "connectivity", "lastSeen", "firmwareVersion",
        "firmwareDigest", "hardwareRevision", "credentialStatus", "maintenance",
        "capabilities", "revision", "createdAt", "updatedAt",
    }
    if include_next_step:
        fields.add("nextStep")
    try:
        if not isinstance(value, dict) or set(value) != fields:
            raise ValueError
        identity_fields = ("id", "workspaceId", "ownerId", "templateVersionId")
        if any(type(value[key]) is not str for key in identity_fields):
            raise ValueError
        identities = {key: str(UUID(value[key])) for key in identity_fields}
        if any(identities[key] != value[key] for key in identity_fields):
            raise ValueError
        device_id = identities["id"]
        if (identities["workspaceId"] != str(UUID(str(workspace_id)))
                or identities["ownerId"] != str(UUID(str(owner_id)))
                or identities["templateVersionId"] != str(UUID(str(template_version_id)) )
                or value["serial"] != serial
                or value["name"] != "Synthetic device acceptance race"
                or value["model"] != "G1_TEST_MODEL"
                or value["room"] is not None or value["tags"] != []
                or value["lifecycle"] != "REGISTERED"
                or value["connectivity"] != "UNKNOWN"
                or value["lastSeen"] is not None
                or value["firmwareVersion"] is not None
                or value["firmwareDigest"] is not None
                or value["hardwareRevision"] is not None
                or value["credentialStatus"] != "PROVISIONING"
                or value["maintenance"] != "NONE"
                or type(value["revision"]) is not int or value["revision"] != 1
                or not isinstance(value["createdAt"], str) or not value["createdAt"]
                or not isinstance(value["updatedAt"], str) or not value["updatedAt"]
                or not _json_bytes_equal(value["capabilities"], expected_capabilities)):
            raise ValueError
        if include_next_step and not _json_bytes_equal(value["nextStep"], {
                "type": "SELECT_SETUP_METHOD", "methods": ["USB", "QR_BLE"],
        }):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_DTO") from None
    return device_id


def _assert_device_race_projection(projection, workspace_id, secondary_workspace_id,
                                   actor_id, template_version_id, serial, device_id):
    """Chứng minh đúng một winner và trạng thái atomically khớp pin, runtime, actuator, audit."""
    try:
        workspace = str(UUID(str(workspace_id)))
        secondary = str(UUID(str(secondary_workspace_id)))
        actor = str(UUID(str(actor_id)))
        version = str(UUID(str(template_version_id)))
        if not _json_bytes_equal(projection["scopeCounts"], [
                {"workspaceId": workspace, "deviceCount": 1},
                {"workspaceId": secondary, "deviceCount": 0},
        ]):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_SCOPE_COUNTS")
        capabilities = projection["capabilities"]
        if (not capabilities or any(not isinstance(row, dict)
                                    or set(row) != {"streamKey", "commandType", "safeValue"}
                                    or row["commandType"] != "SET_VALUE"
                                    for row in capabilities)
                or len({row["streamKey"] for row in capabilities}) != len(capabilities)):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_CAPABILITY_SIGNATURE")
        expected_capabilities = [
            {"type": row["commandType"], "stream": row["streamKey"],
             "safeValue": row["safeValue"]}
            for row in capabilities
        ]
        devices = projection["devices"]
        if len(devices) != 1:
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_DEVICE_COUNT")
        device = devices[0]
        expected_device_fields = {
            "deviceId", "workspaceId", "templateVersionId", "ownerUserId", "serial", "name",
            "model", "lifecycle", "revision", "hardwareRevision", "firmwareVersion",
            "firmwareDigest", "createdAt", "updatedAt",
        }
        if (set(device) != expected_device_fields or device["deviceId"] != device_id
                or device["workspaceId"] != workspace or device["workspaceId"] == secondary
                or device["templateVersionId"] != version or device["ownerUserId"] != actor
                or device["serial"] != serial
                or device["name"] != "Synthetic device acceptance race"
                or device["model"] != "G1_TEST_MODEL" or device["lifecycle"] != "REGISTERED"
                or type(device["revision"]) is not int or device["revision"] != 1):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_DEVICE_IDENTITY_OR_STATE")
        if len(projection["runtimes"]) != 1:
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_RUNTIME_COUNT")
        runtime = projection["runtimes"][0]
        if (set(runtime) != {
                "workspaceId", "deviceId", "presenceState", "ingestionSequence",
                "connectionGeneration", "maintenanceEpoch", "maintenance", "lastSeenAt",
                "currentBootId",
        } or runtime["workspaceId"] != workspace or runtime["deviceId"] != device_id
                or runtime["presenceState"] != "UNKNOWN"
                or type(runtime["ingestionSequence"]) is not int or runtime["ingestionSequence"] != 0
                or type(runtime["connectionGeneration"]) is not int or runtime["connectionGeneration"] != 0
                or type(runtime["maintenanceEpoch"]) is not int or runtime["maintenanceEpoch"] != 0
                or runtime["maintenance"] != "NONE" or runtime["lastSeenAt"] is not None
                or runtime["currentBootId"] is not None):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_RUNTIME_SCOPE_OR_STATE")
        actuators = projection["actuators"]
        expected_actuator_keys = {row["streamKey"] for row in capabilities}
        if (len(actuators) != len(capabilities)
                or {row.get("streamKey") for row in actuators} != expected_actuator_keys):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_ACTUATOR_COUNT_OR_KEYS")
        for actuator in actuators:
            if (set(actuator) != {
                    "workspaceId", "deviceId", "streamKey", "templateVersionId", "manualEpoch",
                    "lastReportedValue", "lastReportedAt", "reportedSource", "unresolvedCommandId",
            } or actuator["workspaceId"] != workspace or actuator["deviceId"] != device_id
                    or actuator["templateVersionId"] != version
                    or type(actuator["manualEpoch"]) is not int or actuator["manualEpoch"] != 0
                    or actuator["lastReportedValue"] is not None
                    or actuator["lastReportedAt"] is not None
                    or actuator["reportedSource"] != "NONE"
                    or actuator["unresolvedCommandId"] is not None):
                raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_ACTUATOR_SCOPE_PIN_OR_STATE")
        audits = projection["auditEvents"]
        if len(audits) != 1:
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_COUNT")
        audit = audits[0]
        if (audit["workspaceId"] != workspace or audit["actorId"] != actor
                or audit["eventType"] != "DEVICE_REGISTERED"
                or audit["resourceType"] != "DEVICE" or audit["resourceId"] != device_id
                or audit["outcome"] != "SUCCESS"
                or audit["reasonCode"] != "DEVICE_REGISTRY_CREATED"):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_IDENTITY_OR_OUTCOME")
        if not _json_bytes_equal(audit["redactedDiff"], {
                "schema_version": 1,
                "phase": "MUTATION",
                "result": "COMMITTED",
                "actor_type": "USER",
                "template_version_id": version,
                "actuator_count": len(capabilities),
        }):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_DIFF_SIGNATURE")
        return expected_capabilities
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_SHAPE") from None


def validate_error_response(status, value, expected_path, expected_code, scenario,
                            expected_error_code="STREAM_INVALID"):
    """Chỉ nhận HTTP 422 có field lỗi đúng và correlation ID là chuỗi UUID.

    Input
    Param: status, value — response HTTP đã được đọc có giới hạn và parse JSON.
    Param: expected_path, expected_code, expected_error_code — lỗi field và envelope do scenario xác định.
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
                or error["code"] != expected_error_code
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
        "code": expected_error_code,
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


def _device_detail_request(opener, backend_url, device_id, token, workspace_id, stage):
    """Gửi GET detail loopback và giữ Cache-Control cạnh JSON để kiểm tra private, no-store."""
    request = urllib.request.Request(
        backend_url + "/api/v1/devices/" + str(UUID(str(device_id))),
        headers={
            "Authorization": "Bearer " + token,
            "X-Workspace-Id": str(UUID(str(workspace_id))),
        },
        method="GET",
    )
    body = b""
    try:
        with opener.open(request, timeout=15) as response:
            status = response.getcode()
            cache_control = response.headers.get("Cache-Control")
            body = response.read(65_537)
    except urllib.error.HTTPError as error:
        status = error.code
        cache_control = error.headers.get("Cache-Control") if error.headers else None
        try:
            body = error.read(65_537)
        except (OSError, TimeoutError):
            raise RuntimeError(stage + "_UNAVAILABLE") from None
        finally:
            error.close()
    except (urllib.error.URLError, OSError, TimeoutError):
        raise RuntimeError(stage + "_UNAVAILABLE") from None
    if len(body) > 65_536:
        raise RuntimeError(stage + "_BODY_LIMIT")
    try:
        value = json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise RuntimeError(stage + "_BODY") from None
    if not isinstance(value, dict):
        raise RuntimeError(stage + "_BODY")
    return status, value, cache_control


def _device_detail_404_signature(status, value, stage):
    """Kiểm tra envelope 404 và trả signature bỏ qua duy nhất correlation UUID."""
    error = value.get("error") if isinstance(value, dict) else None
    error_code = error.get("code") if isinstance(error, dict) else None
    if error_code not in {
            "AUTH_CONTEXT_MISMATCH", "FORBIDDEN", "PASSWORD_CHANGE_REQUIRED",
            "RESOURCE_NOT_FOUND", "SERVICE_UNAVAILABLE", "SESSION_EXPIRED",
            "SESSION_REVOKED", "VALIDATION_ERROR"}:
        error_code = "UNKNOWN"
    if status != 404:
        raise RuntimeError(f"{stage}_STATUS_{status}_{error_code}")
    if set(value) != {"error"} or not isinstance(error, dict):
        raise RuntimeError(f"{stage}_ENVELOPE")
    if set(error) != {"code", "message", "details", "correlationId"}:
        raise RuntimeError(f"{stage}_FIELDS")
    if error["code"] != "RESOURCE_NOT_FOUND":
        raise RuntimeError(f"{stage}_CODE_{error_code}")
    if not isinstance(error["message"], str) or error["details"] != {}:
        raise RuntimeError(f"{stage}_DETAILS")
    try:
        UUID(error["correlationId"])
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(stage + "_CORRELATION") from None
    return error["code"], error["message"], json.dumps(
        error["details"], sort_keys=True, separators=(",", ":")
    )


def _seed_device_detail_nonowner(database, database_name, workspace_id, admin_email):
    """Thêm USER run-owned vào workspace test để kiểm tra same-workspace owner guard thật."""
    match = re.fullmatch(r"integrated-([0-9a-fA-F-]{36})-0@example\.invalid", admin_email)
    if match is None:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_FIXTURE")
    try:
        run_id = str(UUID(match.group(1)))
        workspace = str(UUID(str(workspace_id)))
    except (TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_FIXTURE") from None
    emails = [f"integrated-{run_id}-{index}@example.invalid" for index in range(1, 5)]
    email_list = ",".join("'" + email + "'" for email in emails)
    lookup = database.sql(
        "SELECT account.user_id::text || '|' || account.email_normalized "
        "FROM public.users AS account "
        f"WHERE account.email_normalized IN ({email_list}) AND account.account_status='ACTIVE' "
        "AND NOT account.must_change_password "
        "AND NOT EXISTS (SELECT 1 FROM public.memberships AS member "
        f"WHERE member.workspace_id='{workspace}'::uuid AND member.user_id=account.user_id) "
        "ORDER BY account.email_normalized LIMIT 1;",
        role=database.ADMIN,
        database=database_name,
        check=False,
    )
    if lookup.returncode:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_FIXTURE")
    try:
        user_id_text, email = lookup.stdout.strip().split("|", 1)
        user_id = str(UUID(user_id_text))
        if email not in emails:
            raise ValueError
    except (AttributeError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_FIXTURE") from None
    seeded = database.sql(
        "BEGIN;"
        "INSERT INTO public.memberships(workspace_id,user_id,role,current_grant_generation) "
        f"VALUES('{workspace}'::uuid,'{user_id}'::uuid,'USER',1);"
        "INSERT INTO public.membership_grants(workspace_id,user_id,grant_generation) "
        f"VALUES('{workspace}'::uuid,'{user_id}'::uuid,1);"
        "COMMIT;",
        role=database.ADMIN,
        database=database_name,
        check=False,
    )
    if seeded.returncode:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_FIXTURE")
    return email, user_id


def _validate_device_detail(value, workspace_id, owner_id, template_version_id, serial,
                            expected_capabilities):
    """Kiểm tra exact base DTO, exact pin, stream/command projection và read timestamp."""
    try:
        if not isinstance(value, dict) or set(value) != DEVICE_DETAIL_BASE_FIELDS | {
                "templateSnapshot", "snapshotAt"}:
            raise ValueError
        if (str(UUID(value["id"])) != value["id"]
                or str(UUID(value["workspaceId"])) != str(UUID(str(workspace_id)))
                or str(UUID(value["ownerId"])) != str(UUID(str(owner_id)))
                or str(UUID(value["templateVersionId"])) != str(UUID(str(template_version_id)))
                or value["serial"] != serial or value["name"] != "Synthetic device acceptance race"
                or value["model"] != "G1_TEST_MODEL" or value["room"] is not None
                or value["tags"] != [] or value["lifecycle"] != "REGISTERED"
                or value["connectivity"] != "UNKNOWN" or value["lastSeen"] is not None
                or value["firmwareVersion"] is not None or value["firmwareDigest"] is not None
                or value["hardwareRevision"] is not None
                or value["credentialStatus"] != "PROVISIONING" or value["maintenance"] != "NONE"
                or type(value["revision"]) is not int or value["revision"] != 1
                or not isinstance(value["createdAt"], str) or not value["createdAt"]
                or not isinstance(value["updatedAt"], str) or not value["updatedAt"]
                or not _json_bytes_equal(value["capabilities"], expected_capabilities)):
            raise ValueError
        snapshot = value["templateSnapshot"]
        if (not isinstance(snapshot, dict)
                or set(snapshot) != {"id", "schemaVersion", "model", "streams", "commands"}
                or str(UUID(snapshot["id"])) != str(UUID(str(template_version_id)))
                or type(snapshot["schemaVersion"]) is not int or snapshot["schemaVersion"] != 1
                or snapshot["model"] != value["model"]
                or not isinstance(snapshot["streams"], list) or len(snapshot["streams"]) != 1
                or not isinstance(snapshot["commands"], list)
                or not _json_bytes_equal(snapshot["commands"], expected_capabilities)):
            raise ValueError
        stream = snapshot["streams"][0]
        if (set(stream) != {"key", "type", "channelKind", "direction", "default"}
                or stream["key"] != "fan" or stream["type"] != "BOOLEAN"
                or stream["channelKind"] != "STATE" or stream["direction"] != "READ_WRITE"
                or stream["default"] is not True):
            raise ValueError
        if (not isinstance(value["snapshotAt"], str)
                or re.fullmatch(
                    r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z",
                    value["snapshotAt"],
                ) is None):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DETAIL_DTO") from None
    return str(UUID(value["id"]))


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


def run_device_acceptance_smoke(database, database_name, backend_url, opener,
                                fixture_password, fixture, login, http_json,
                                opener_factory=None):
    """Kiểm HTTP scope denial và race đăng ký serial trên fixture disposable đã pin.

    Input
    Param: database, database_name — PostgreSQL disposable và owner read-only observer.
    Param: backend_url, opener, opener_factory — API loopback và hai client tách biệt.
    Param: fixture_password, fixture — actor Admin, hai scope và version do run sở hữu.
    Param: login, http_json — helper đăng nhập và HTTP bounded dùng chung integrated runner.
    Output: status, field error, race outcomes, recovery và receipt counts/hash đã lọc.
    Errors: RuntimeError marker cố định sau snapshot nếu scope HTTP/DTO hoặc 201/409 sai.
    Side effects: chỉ gửi request tổng hợp tới disposable API; readback SQL luôn chỉ đọc.
    """
    try:
        workspace_id = str(UUID(str(fixture["workspaceId"])))
        secondary_workspace_id = str(UUID(str(fixture["userWorkspaceId"])))
        actor_id = str(UUID(str(fixture["adminUserId"])))
        template_version_id = str(UUID(str(fixture["templateVersionId"])))
        serial = fixture["deviceAcceptanceSerial"]
        if (workspace_id == secondary_workspace_id
                or DEVICE_SERIAL_PATTERN.fullmatch(serial) is None):
            raise ValueError
        if opener_factory is None:
            raise ValueError
        first_opener, second_opener = opener, opener_factory()
        if first_opener is second_opener:
            raise ValueError
        first_token = login(
            first_opener, backend_url, fixture["adminEmail"], fixture_password,
            actor_id, "WRITE_ACCEPTANCE_DEVICE_ADMIN_ONE",
        )
        second_token = login(
            second_opener, backend_url, fixture["adminEmail"], fixture_password,
            actor_id, "WRITE_ACCEPTANCE_DEVICE_ADMIN_TWO",
        )
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_FIXTURE") from None

    request_body = {
        "serial": serial,
        "name": "Synthetic device acceptance race",
        "model": "G1_TEST_MODEL",
        "templateVersionId": template_version_id,
        "ownerId": actor_id,
    }

    def read_projection():
        """Đọc lại projection owner chỉ đọc với selector thuộc run hiện hành."""
        return read_device_database_projection(
            database, database_name, workspace_id, secondary_workspace_id,
            actor_id, template_version_id, serial,
        )

    def assert_empty_fixture(projection):
        """Từ chối row cũ và pin fixture khác dự kiến trước mỗi request có tác động."""
        if (projection["devices"] or projection["runtimes"] or projection["actuators"]
                or projection["auditEvents"]
                or not _json_bytes_equal(projection["scopeCounts"], [
                    {"workspaceId": workspace_id, "deviceCount": 0},
                    {"workspaceId": secondary_workspace_id, "deviceCount": 0},
                ])
                or not _json_bytes_equal(projection["capabilities"], [{
                    "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
                }])):
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_BASELINE")

    before_scope = read_projection()
    assert_empty_fixture(before_scope)
    invalid_body = {**request_body, "workspaceId": secondary_workspace_id}
    scope_failure = None
    try:
        status, response = _request(
            http_json, first_opener, backend_url, "/api/v1/devices", "POST",
            first_token, workspace_id, "WRITE_ACCEPTANCE_DEVICE_SCOPE", invalid_body,
        )
        scope_error = validate_error_response(
            status, response, "/workspaceId", "UNKNOWN", "DEVICE_SCOPE",
            expected_error_code="VALIDATION_ERROR",
        )
    except RuntimeError as failure:
        # Giữ lỗi HTTP đã lọc lại đến khi observer xác nhận trạng thái DB sau request.
        scope_failure = failure
    after_scope = read_projection()
    assert_device_projection_unchanged(before_scope, after_scope)
    assert_empty_fixture(after_scope)
    if scope_failure is not None:
        raise scope_failure

    before_race = read_projection()
    assert_empty_fixture(before_race)
    barrier = threading.Barrier(2)

    def send_race_request(client, token, stage):
        """Chờ cả hai client độc lập trước khi gửi POST hợp lệ cùng serial."""
        try:
            barrier.wait(timeout=10)
        except threading.BrokenBarrierError:
            raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_BARRIER") from None
        return _request(
            http_json, client, backend_url, "/api/v1/devices", "POST", token,
            workspace_id, stage, request_body,
        )

    race_responses = []
    race_failure = None
    try:
        with ThreadPoolExecutor(max_workers=2, thread_name_prefix="device-acceptance") as executor:
            futures = (
                executor.submit(
                    send_race_request, first_opener, first_token,
                    "WRITE_ACCEPTANCE_DEVICE_RACE_ONE",
                ),
                executor.submit(
                    send_race_request, second_opener, second_token,
                    "WRITE_ACCEPTANCE_DEVICE_RACE_TWO",
                ),
            )
            for future in futures:
                race_responses.append(future.result(timeout=20))
    except (RuntimeError, OSError, TimeoutError, ValueError):
        race_failure = RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_TRANSPORT")
    after_race = read_projection()
    if race_failure is not None:
        raise race_failure

    try:
        if sorted(status for status, _ in race_responses) != [201, 409]:
            raise ValueError
        created = next(value for status, value in race_responses if status == 201)
        conflict = next(value for status, value in race_responses if status == 409)
        # Kiểm kiểu tại response boundary để UUID không phát AttributeError cho số/null.
        if not isinstance(created, dict) or type(created.get("id")) is not str:
            raise ValueError
        expected_capabilities = _assert_device_race_projection(
            after_race, workspace_id, secondary_workspace_id, actor_id,
            template_version_id, serial, str(UUID(created["id"])),
        )
        device_id = _validate_registered_device(
            created, workspace_id, actor_id, template_version_id, serial,
            expected_capabilities, include_next_step=True,
        )
        if after_race["devices"][0]["deviceId"] != device_id:
            raise ValueError
        _validate_device_conflict(409, conflict)
    except (KeyError, StopIteration, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RACE_OUTCOMES") from None

    status, recovery = _request(
        http_json, first_opener, backend_url,
        "/api/v1/devices?serial=" + serial, "GET", first_token,
        workspace_id, "WRITE_ACCEPTANCE_DEVICE_RECOVERY",
    )
    try:
        if (status != 200 or set(recovery) != {"items", "nextCursor"}
                or recovery["nextCursor"] is not None
                or not isinstance(recovery["items"], list) or len(recovery["items"]) != 1):
            raise ValueError
        recovered_id = _validate_registered_device(
            recovery["items"][0], workspace_id, actor_id, template_version_id,
            serial, expected_capabilities, include_next_step=False,
        )
        expected_recovery = {key: value for key, value in created.items() if key != "nextStep"}
        if recovered_id != device_id or not _json_bytes_equal(recovery["items"][0], expected_recovery):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_RECOVERY") from None

    detail_status, detail_body, cache_control = _device_detail_request(
        first_opener, backend_url, device_id, first_token, workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_DETAIL_OWNER",
    )
    if detail_status != 200:
        error = detail_body.get("error")
        error_code = error.get("code") if isinstance(error, dict) else None
        if error_code not in {
                "AUTH_INVALID", "AUTH_EXPIRED", "FORBIDDEN", "RESOURCE_NOT_FOUND",
                "UNAVAILABLE", "INTERNAL_ERROR"}:
            error_code = "UNKNOWN"
        raise RuntimeError(
            f"WRITE_ACCEPTANCE_DEVICE_DETAIL_OWNER_STATUS_{detail_status}_{error_code}"
        )
    if cache_control != "private, no-store":
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DETAIL_OWNER_CACHE_CONTROL")
    if _validate_device_detail(
            detail_body, workspace_id, actor_id, template_version_id, serial,
            expected_capabilities) != device_id:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DETAIL_OWNER_PIN")

    unknown_id = uuid4()
    while str(unknown_id) == device_id:
        unknown_id = uuid4()
    unknown_detail = _device_detail_request(
        first_opener, backend_url, unknown_id, first_token, workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_DETAIL_MISSING",
    )
    foreign_detail = _device_detail_request(
        first_opener, backend_url, device_id, first_token, secondary_workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_DETAIL_FOREIGN",
    )
    unknown_signature = _device_detail_404_signature(
        unknown_detail[0], unknown_detail[1], "WRITE_ACCEPTANCE_DEVICE_DETAIL_MISSING",
    )
    foreign_signature = _device_detail_404_signature(
        foreign_detail[0], foreign_detail[1], "WRITE_ACCEPTANCE_DEVICE_DETAIL_FOREIGN",
    )
    if foreign_signature != unknown_signature:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DETAIL_DENIALS")

    nonowner_email, nonowner_id = _seed_device_detail_nonowner(
        database, database_name, workspace_id, fixture["adminEmail"],
    )
    nonowner_opener = opener_factory()
    if nonowner_opener is first_opener or nonowner_opener is second_opener:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_NONOWNER_CLIENT")
    nonowner_token = login(
        nonowner_opener, backend_url, nonowner_email, fixture_password,
        nonowner_id, "WRITE_ACCEPTANCE_DEVICE_NONOWNER",
    )
    nonowner_detail = _device_detail_request(
        nonowner_opener, backend_url, device_id, nonowner_token, workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_DETAIL_NONOWNER",
    )
    nonowner_signature = _device_detail_404_signature(
        nonowner_detail[0], nonowner_detail[1], "WRITE_ACCEPTANCE_DEVICE_DETAIL_NONOWNER",
    )
    if nonowner_signature != unknown_signature:
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_DETAIL_DENIALS")

    return {
        "phase": "device",
        "scopeCase": {
            "scenario": "POST_UNSUPPORTED_WORKSPACE_FIELD",
            **scope_error,
            "databaseUnchanged": True,
            "databaseBefore": device_projection_receipt(before_scope),
            "databaseAfter": device_projection_receipt(after_scope),
        },
        "race": {
            "statuses": [201, 409],
            "sameSerial": True,
            "oneDeviceRuntimeActuatorSetAudit": True,
            "secondaryScopeEmpty": True,
            "recoveryMatchesWinner": True,
        },
        "detail": {
            "status": detail_status,
            "cacheControl": cache_control,
            "pinMatchesDevice": True,
            "capabilitiesMatchPinnedCommands": True,
        },
        "detailDenials": {
            "missingStatus": unknown_detail[0],
            "foreignStatus": foreign_detail[0],
            "sameWorkspaceNonOwnerStatus": nonowner_detail[0],
            "sameResourceNotFound": True,
        },
        "finalDatabase": device_projection_receipt(after_race),
        "observer": "independent_owner_read_only_transaction",
    }
