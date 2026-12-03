"""HTTP và PostgreSQL observer cho lát nghiệm thu template tổng hợp FEAT-TN-005."""

import hashlib
import json
import re
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from urllib.parse import urlencode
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
# Chỉ nhận thêm mã cố định mà handler publish có thể trả về; không ghi nội dung lỗi.
PUBLISH_ERROR_CODE_ALLOWLIST = CREATE_ERROR_CODE_ALLOWLIST | frozenset((
    "INVALID_TRANSITION", "PRECONDITION_REQUIRED",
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
            'sourceRevision', v.source_revision,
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


def _device_detail_request(opener, backend_url, device_id, token, workspace_id, stage,
                           *, patch=None, revision=None):
    """Gửi GET detail hoặc PATCH fixture với revision, giữ cache policy cạnh JSON."""
    headers = {
        "Authorization": "Bearer " + token,
        "X-Workspace-Id": str(UUID(str(workspace_id))),
    }
    data = None
    if patch is not None:
        headers["Content-Type"] = "application/json"
        headers["If-Match"] = f'"{revision}"'
        data = json.dumps(patch, separators=(",", ":")).encode("utf-8")
    request = urllib.request.Request(
        backend_url + "/api/v1/devices/" + str(UUID(str(device_id))),
        data=data, headers=headers, method="PATCH" if patch is not None else "GET",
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


def _validate_template_http_error(status, value, expected_status, expected_code, scenario):
    """Match one real API error envelope and return only a safe receipt."""
    stage = re.sub(r"[^A-Z0-9_]", "", scenario)
    marker = f"WRITE_ACCEPTANCE_{stage}_HTTP"
    try:
        if status != expected_status or not isinstance(value, dict) or set(value) != {"error"}:
            raise ValueError
        error = value["error"]
        if (not isinstance(error, dict)
                or set(error) != {"code", "message", "details", "correlationId"}
                or error["code"] != expected_code
                or not isinstance(error["message"], str) or not error["message"]
                or not isinstance(error["details"], dict)
                or type(error["correlationId"]) is not str):
            raise ValueError
        UUID(error["correlationId"])
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(marker) from None
    return {"status": expected_status, "code": expected_code, "correlationIdValid": True}


def _validate_version_dto(value, workspace_id, template_id, expected_name,
                          expected_streams, expected_commands, source_revision,
                          version_number, stage):
    """Validate the complete immutable wire DTO, including persisted provenance."""
    marker = "WRITE_ACCEPTANCE_TEMPLATE_" + re.sub(r"[^A-Z0-9_]", "", stage)
    expected_fields = {
        "id", "workspaceId", "templateId", "version", "schemaVersion", "status",
        "name", "model", "streams", "commands", "sourceRevision", "publishedAt",
    }
    try:
        if not isinstance(value, dict) or set(value) != expected_fields:
            raise ValueError
        if any(type(value[field]) is not str for field in ("id", "workspaceId", "templateId")):
            raise ValueError
        version_id = str(UUID(value["id"]))
        if (value["id"] != version_id
                or str(UUID(value["workspaceId"])) != str(UUID(str(workspace_id)))
                or str(UUID(value["templateId"])) != str(UUID(str(template_id)))
                or type(value["version"]) is not int or value["version"] != version_number
                or type(value["schemaVersion"]) is not int or value["schemaVersion"] != 1
                or value["status"] != "PUBLISHED"
                or value["name"] != expected_name or value["model"] != "G1_TEST_MODEL"
                or not _json_bytes_equal(value["streams"], expected_streams)
                or not _json_bytes_equal(value["commands"], expected_commands)
                or value["sourceRevision"] != source_revision
                or (source_revision is not None
                    and (type(value["sourceRevision"]) is not int or source_revision < 1))
                or not isinstance(value["publishedAt"], str) or not value["publishedAt"]):
            raise ValueError
        published_at = datetime.fromisoformat(value["publishedAt"].replace("Z", "+00:00"))
        if published_at.tzinfo is None:
            raise ValueError
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError):
        raise RuntimeError(marker) from None
    return version_id


def _validate_template_published(value, workspace_id, template_id, expected_revision,
                                 expected_name, expected_streams, expected_commands,
                                 source_revision, version_number, stage):
    marker = "WRITE_ACCEPTANCE_TEMPLATE_" + re.sub(r"[^A-Z0-9_]", "", stage)
    try:
        if (not isinstance(value, dict) or set(value) != {"templateId", "revision", "version"}
                or type(value["templateId"]) is not str
                or str(UUID(value["templateId"])) != str(UUID(str(template_id)))
                or type(value["revision"]) is not int or value["revision"] != expected_revision):
            raise ValueError
        version_id = _validate_version_dto(
            value["version"], workspace_id, template_id, expected_name,
            expected_streams, expected_commands, source_revision, version_number, stage,
        )
    except (AttributeError, KeyError, TypeError, ValueError):
        raise RuntimeError(marker) from None
    return version_id


def _sibling_publish_failure_marker(status, value):
    """Tạo marker chẩn đoán publish chỉ từ status và mã lỗi HTTP đã cho phép.

    Input
    Param: status — status HTTP thật do reader bounded trả về.
    Param: value — JSON đã parse; chỉ mã lỗi cố định được giữ sau khi kiểm shape.
    Output: marker gồm status/mã lỗi allowlist hoặc nhãn UNKNOWN, không gồm body.
    """
    safe_status = status if type(status) is int and status in CREATE_STATUS_ALLOWLIST else "OTHER"
    safe_code = "UNKNOWN"
    if isinstance(value, dict) and set(value) == {"error"}:
        error = value["error"]
        if (isinstance(error, dict)
                and set(error) == {"code", "message", "details", "correlationId"}
                and isinstance(error["code"], str)
                and error["code"] in PUBLISH_ERROR_CODE_ALLOWLIST
                and isinstance(error["message"], str)
                and isinstance(error["details"], dict)
                and isinstance(error["correlationId"], str)):
            try:
                UUID(error["correlationId"])
            except (TypeError, ValueError):
                pass
            else:
                safe_code = error["code"]
    return (
        "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH_STATUS_"
        f"{safe_status}_{safe_code}"
    )


def _validate_version_page(status, value, workspace_id, template_id, expected_name,
                           expected_streams, expected_commands, expected_versions, stage):
    marker = "WRITE_ACCEPTANCE_TEMPLATE_" + re.sub(r"[^A-Z0-9_]", "", stage)
    try:
        if (status != 200 or not isinstance(value, dict)
                or set(value) != {"items", "nextCursor"}
                or value["nextCursor"] is not None or not isinstance(value["items"], list)):
            raise ValueError
        expected_by_id = {
            version_id: (number, source_revision)
            for version_id, number, source_revision in expected_versions
        }
        observed = set()
        for item in value["items"]:
            try:
                if not isinstance(item, dict) or type(item.get("id")) is not str:
                    raise ValueError
                version_id = str(UUID(item["id"]))
                number, source_revision = expected_by_id[version_id]
            except (AttributeError, KeyError, TypeError, ValueError):
                raise ValueError from None
            _validate_version_dto(
                item, workspace_id, template_id, expected_name, expected_streams,
                expected_commands, source_revision, number, stage,
            )
            observed.add(version_id)
        if observed != set(expected_by_id) or len(value["items"]) != len(expected_by_id):
            raise ValueError
    except (AttributeError, KeyError, TypeError, ValueError):
        raise RuntimeError(marker + "_PAGE") from None
    return {"status": 200, "items": len(value["items"]), "nextCursor": False}


def _assert_template_projection(projection, actor_id, template_id, name,
                                root_status, root_revision, expected_versions,
                                expected_audit_ids, stage):
    """Check root, immutable snapshots, source_revision and publish audit from owner readback."""
    marker = "WRITE_ACCEPTANCE_TEMPLATE_" + re.sub(r"[^A-Z0-9_]", "", stage)
    try:
        roots = [row for row in projection["templates"] if row["templateId"] == template_id]
        versions = [row for row in projection["versions"] if row["templateId"] == template_id]
        expected_by_id = {version_id: (number, source_revision)
                          for version_id, number, source_revision in expected_versions}
        if (len(roots) != 1 or roots[0]["name"] != name
                or roots[0]["model"] != "G1_TEST_MODEL"
                or roots[0]["status"] != root_status
                or type(roots[0]["revision"]) is not int
                or roots[0]["revision"] != root_revision
                or len(versions) != len(expected_by_id)
                or {row["versionId"] for row in versions} != set(expected_by_id)):
            raise ValueError
        for row in versions:
            number, source_revision = expected_by_id[row["versionId"]]
            if (type(row["version"]) is not int or row["version"] != number
                    or row["sourceRevision"] != source_revision
                    or (source_revision is not None
                        and (type(row["sourceRevision"]) is not int or source_revision < 1))
                    or row["publishedByUserId"] != actor_id
                    or re.fullmatch(r"[0-9a-f]{64}", row["contentDigest"]) is None
                    or not isinstance(row["publishedAt"], str) or not row["publishedAt"]):
                raise ValueError
        expected_audits = sorted(expected_audit_ids)
        actual_audits = sorted(
            row["resourceId"] for row in projection["auditSuccess"]
            if row["eventType"] == "TEMPLATE_PUBLISHED"
            and row["resourceType"] == "TEMPLATE_VERSION"
            and row["resourceId"] in expected_by_id
        )
        if actual_audits != expected_audits:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(marker + "_DB_READBACK") from None


def _seed_legacy_template_snapshot(database, database_name, workspace_id,
                                   template_id, source_version_id, actor_id):
    """Copy one genuine historical snapshot in the disposable DB with provenance omitted."""
    try:
        workspace = str(UUID(str(workspace_id)))
        template = str(UUID(str(template_id)))
        source_version = str(UUID(str(source_version_id)))
        actor = str(UUID(str(actor_id)))
        version_id = str(uuid4())
        if (database_name != "iot_platform_lab"
                or re.fullmatch(r"[0-9a-f]{64}", database.CONTAINER) is None):
            raise ValueError
        statement = f"""BEGIN;
INSERT INTO public.template_versions
    (workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
SELECT workspace_id,'{version_id}',template_id,coalesce(max(version_number),0)+1,
       name,model,'{actor}',content_digest
FROM public.template_versions
WHERE workspace_id='{workspace}' AND template_id='{template}'
  AND template_version_id='{source_version}'
GROUP BY workspace_id,template_id,name,model,content_digest;
INSERT INTO public.datastream_definitions
    (workspace_id,template_version_id,stream_key,display_name,data_type,direction,unit,min_value,max_value,
     string_max_length,channel_kind,default_value)
SELECT workspace_id,'{version_id}',stream_key,display_name,data_type,direction,unit,min_value,max_value,
       string_max_length,channel_kind,default_value
FROM public.datastream_definitions
WHERE workspace_id='{workspace}' AND template_version_id='{source_version}';
INSERT INTO public.datastream_enum_values
    (workspace_id,template_version_id,stream_key,enum_value)
SELECT workspace_id,'{version_id}',stream_key,enum_value
FROM public.datastream_enum_values
WHERE workspace_id='{workspace}' AND template_version_id='{source_version}';
INSERT INTO public.datastream_capabilities
    (workspace_id,template_version_id,stream_key,command_type,safe_value)
SELECT workspace_id,'{version_id}',stream_key,command_type,safe_value
FROM public.datastream_capabilities
WHERE workspace_id='{workspace}' AND template_version_id='{source_version}';
DO $$ BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM public.template_versions
        WHERE workspace_id='{workspace}' AND template_id='{template}'
          AND template_version_id='{version_id}' AND source_revision IS NULL
    ) OR (SELECT count(*) FROM public.datastream_definitions
          WHERE workspace_id='{workspace}' AND template_version_id='{version_id}')
       <> (SELECT count(*) FROM public.datastream_definitions
           WHERE workspace_id='{workspace}' AND template_version_id='{source_version}')
       OR (SELECT count(*) FROM public.datastream_enum_values
           WHERE workspace_id='{workspace}' AND template_version_id='{version_id}')
       <> (SELECT count(*) FROM public.datastream_enum_values
           WHERE workspace_id='{workspace}' AND template_version_id='{source_version}')
       OR (SELECT count(*) FROM public.datastream_capabilities
           WHERE workspace_id='{workspace}' AND template_version_id='{version_id}')
       <> (SELECT count(*) FROM public.datastream_capabilities
           WHERE workspace_id='{workspace}' AND template_version_id='{source_version}') THEN
        RAISE EXCEPTION 'legacy template snapshot seed mismatch';
    END IF;
END $$;
COMMIT;"""
        result = database.sql(
            statement, role=database.ADMIN, database=database_name, check=False,
        )
        if result.returncode:
            raise ValueError
    except (AttributeError, KeyError, TypeError, ValueError, OSError,
            RuntimeError, subprocess.SubprocessError):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_SEED") from None
    return version_id


def run_template_acceptance_smoke(database, database_name, backend_url, opener, fixture_password,
                                 fixture, login, http_json):
    """Run real template API acceptance against the runner-owned disposable database.

    Receipts contain fixed scenario labels, status/code, counts, and hashes only.
    Owner SQL is limited to read-only projection and the genuine legacy snapshot seed.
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
    try:
        secondary_workspace_id = str(UUID(str(fixture["userWorkspaceId"])))
        if secondary_workspace_id == workspace_id:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_USER_SCOPE_FIXTURE") from None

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

    published_name = "Synthetic 006 acceptance publish"
    before_valid_patch = read_database_projection(database, database_name, workspace_id, actor_id)
    status, patched_draft = _request(
        http_json, opener, backend_url, template_path, "PATCH", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_DRAFT_PATCH",
        {"name": published_name}, current_revision,
    )
    _, publish_source_revision = _validate_draft(
        patched_draft, workspace_id, published_name, baseline_streams,
        baseline_commands, "PUBLISH_DRAFT_PATCH",
    )
    if status != 200 or publish_source_revision != current_revision + 1:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_DRAFT_PATCH")
    after_valid_patch = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_valid_patch, actor_id, template_id, published_name, "DRAFT",
        publish_source_revision, [], [], "PUBLISH_DRAFT_PATCH",
    )
    cases.append({
        "scenario": "PUBLISH_DRAFT_PATCH",
        "status": status,
        "revision": publish_source_revision,
        "databaseBefore": projection_receipt(before_valid_patch),
        "databaseAfter": projection_receipt(after_valid_patch),
    })

    sibling_name = "Synthetic 006 wrong family"
    sibling_body = {
        "name": sibling_name,
        "model": "G1_TEST_MODEL",
        "streams": baseline_streams,
        "commands": baseline_commands,
    }
    before_sibling = read_database_projection(database, database_name, workspace_id, actor_id)
    status, sibling_draft = _request(
        http_json, opener, backend_url, "/api/v1/templates", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_CREATE", sibling_body,
    )
    sibling_template_id, sibling_revision = _validate_draft(
        sibling_draft, workspace_id, sibling_name, baseline_streams,
        baseline_commands, "SIBLING_CREATE",
    )
    if status != 201 or sibling_revision != 1 or sibling_template_id == template_id:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_SIBLING_CREATE")
    sibling_path = "/api/v1/templates/" + sibling_template_id
    status, sibling_published = _request(
        http_json, opener, backend_url, sibling_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH", revision=sibling_revision,
    )
    # Phân loại status trước DTO để lỗi HTTP không bị hiểu nhầm thành payload publish sai.
    if status != 200:
        raise RuntimeError(_sibling_publish_failure_marker(status, sibling_published))
    sibling_version_id = _validate_template_published(
        sibling_published, workspace_id, sibling_template_id, sibling_revision + 1,
        sibling_name, baseline_streams, baseline_commands, sibling_revision, 1,
        "SIBLING_PUBLISH",
    )
    after_sibling = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_sibling, actor_id, sibling_template_id, sibling_name, "PUBLISHED",
        sibling_revision + 1, [(sibling_version_id, 1, sibling_revision)],
        [sibling_version_id], "SIBLING_PUBLISH",
    )
    cases.append({
        "scenario": "SIBLING_SOURCE_REVISION_FIXTURE",
        "status": status,
        "sourceRevision": sibling_revision,
        "databaseBefore": projection_receipt(before_sibling),
        "databaseAfter": projection_receipt(after_sibling),
    })

    before_missing_precondition = read_database_projection(
        database, database_name, workspace_id, actor_id,
    )
    status, response = _request(
        http_json, opener, backend_url, template_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_NO_IF_MATCH",
    )
    missing_precondition = _validate_template_http_error(
        status, response, 428, "PRECONDITION_REQUIRED", "PUBLISH_NO_IF_MATCH",
    )
    after_missing_precondition = read_database_projection(
        database, database_name, workspace_id, actor_id,
    )
    assert_projection_unchanged(before_missing_precondition, after_missing_precondition)
    cases.append({
        "scenario": "PUBLISH_NO_IF_MATCH",
        **missing_precondition,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_missing_precondition),
        "databaseAfter": projection_receipt(after_missing_precondition),
    })

    before_body_rejection = read_database_projection(database, database_name, workspace_id, actor_id)
    status, response = _request(
        http_json, opener, backend_url, template_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_BODY_REJECTED", {},
        publish_source_revision,
    )
    body_rejection = _validate_template_http_error(
        status, response, 422, "VALIDATION_ERROR", "PUBLISH_BODY_REJECTED",
    )
    after_body_rejection = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_body_rejection, after_body_rejection)
    cases.append({
        "scenario": "PUBLISH_BODY_REJECTED",
        **body_rejection,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_body_rejection),
        "databaseAfter": projection_receipt(after_body_rejection),
    })

    before_race = read_database_projection(database, database_name, workspace_id, actor_id)
    publish_barrier = threading.Barrier(2)

    def publish_same_revision(stage):
        publish_barrier.wait(timeout=10)
        return _request(
            http_json, opener, backend_url, template_path + "/publish", "POST", token,
            workspace_id, stage, revision=publish_source_revision,
        )

    with ThreadPoolExecutor(max_workers=2) as executor:
        attempts = [
            executor.submit(publish_same_revision, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_A"),
            executor.submit(publish_same_revision, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_B"),
        ]
        outcomes = [attempt.result() for attempt in attempts]
    winners = [outcome for outcome in outcomes if outcome[0] == 200]
    losers = [outcome for outcome in outcomes if outcome[0] == 412]
    if len(winners) != 1 or len(losers) != 1:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_OUTCOME")
    published_revision = publish_source_revision + 1
    version_id = _validate_template_published(
        winners[0][1], workspace_id, template_id, published_revision,
        published_name, baseline_streams, baseline_commands,
        publish_source_revision, 1, "PUBLISH_RACE_WINNER",
    )
    race_loser = _validate_template_http_error(
        losers[0][0], losers[0][1], 412, "VERSION_CONFLICT", "PUBLISH_RACE_LOSER",
    )
    after_race = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_race, actor_id, template_id, published_name, "PUBLISHED",
        published_revision, [(version_id, 1, publish_source_revision)],
        [version_id], "PUBLISH_RACE",
    )
    before_publish_audit_ids = {row["eventId"] for row in before_race["auditSuccess"]}
    new_publish_successes = [
        row for row in after_race["auditSuccess"]
        if row["eventId"] not in before_publish_audit_ids
        and row["eventType"] == "TEMPLATE_PUBLISHED"
    ]
    if (len(new_publish_successes) != 1
            or new_publish_successes[0]["resourceId"] != version_id):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_AUDIT")
    first_version_rows = [
        row for row in after_race["versions"] if row["versionId"] == version_id
    ]
    if (len(first_version_rows) != 1
            or first_version_rows[0]["sourceRevision"] != publish_source_revision):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_VERSION_ROW")
    first_version_row = first_version_rows[0]
    cases.append({
        "scenario": "PUBLISH_SAME_REVISION_RACE",
        "winnerStatus": 200,
        "winnerSourceRevision": publish_source_revision,
        "publishSuccessAudits": len(new_publish_successes),
        "loserSuccessAudits": 0,
        "loser": race_loser,
        "databaseBefore": projection_receipt(before_race),
        "databaseAfter": projection_receipt(after_race),
    })

    device_serial = "INT0508-DEVICE-" + uuid4().hex[:16]
    before_device_registration = read_device_database_projection(
        database, database_name, workspace_id, secondary_workspace_id,
        actor_id, version_id, device_serial,
    )
    expected_db_capabilities = [
        {"streamKey": command["stream"], "commandType": command["type"],
         "safeValue": command["safeValue"]}
        for command in baseline_commands
    ]
    if (before_device_registration["devices"]
            or before_device_registration["runtimes"]
            or before_device_registration["actuators"]
            or before_device_registration["auditEvents"]
            or not _json_bytes_equal(before_device_registration["scopeCounts"], [
                {"workspaceId": workspace_id, "deviceCount": 0},
                {"workspaceId": secondary_workspace_id, "deviceCount": 0},
            ])
            or not _json_bytes_equal(
                before_device_registration["capabilities"], expected_db_capabilities,
            )):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_DEVICE_BASELINE")
    expected_device_capabilities = [
        {"type": command["type"], "stream": command["stream"],
         "safeValue": command["safeValue"]}
        for command in baseline_commands
    ]
    status, registered_device = _request(
        http_json, opener, backend_url, "/api/v1/devices", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_REGISTER_DEVICE_PINNED_TO_V1",
        {
            "serial": device_serial,
            "name": "Synthetic device acceptance race",
            "model": "G1_TEST_MODEL",
            "templateVersionId": version_id,
            "ownerId": actor_id,
        },
    )
    device_id = _validate_registered_device(
        registered_device, workspace_id, actor_id, version_id, device_serial,
        expected_device_capabilities, include_next_step=True,
    )
    if status != 201:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_REGISTER_DEVICE_PINNED_TO_V1")
    registered_device_projection = read_device_database_projection(
        database, database_name, workspace_id, secondary_workspace_id,
        actor_id, version_id, device_serial,
    )
    _assert_device_race_projection(
        registered_device_projection, workspace_id, secondary_workspace_id,
        actor_id, version_id, device_serial, device_id,
    )

    before_stale_retry = read_database_projection(database, database_name, workspace_id, actor_id)
    status, response = _request(
        http_json, opener, backend_url, template_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_STALE_RETRY",
        revision=publish_source_revision,
    )
    stale_retry = _validate_template_http_error(
        status, response, 412, "VERSION_CONFLICT", "PUBLISH_STALE_RETRY",
    )
    after_stale_retry = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_stale_retry, after_stale_retry)
    cases.append({
        "scenario": "PUBLISH_STALE_RETRY",
        **stale_retry,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_stale_retry),
        "databaseAfter": projection_receipt(after_stale_retry),
    })

    before_immutable_retry = read_database_projection(database, database_name, workspace_id, actor_id)
    status, response = _request(
        http_json, opener, backend_url, template_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_IMMUTABLE_RETRY",
        revision=published_revision,
    )
    immutable_retry = _validate_template_http_error(
        status, response, 409, "IMMUTABLE_SCHEMA", "PUBLISH_IMMUTABLE_RETRY",
    )
    after_immutable_retry = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_immutable_retry, after_immutable_retry)
    cases.append({
        "scenario": "PUBLISH_IMMUTABLE_RETRY",
        **immutable_retry,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_immutable_retry),
        "databaseAfter": projection_receipt(after_immutable_retry),
    })

    before_reader_checks = read_database_projection(database, database_name, workspace_id, actor_id)
    status, exact_version = _request(
        http_json, opener, backend_url,
        template_path + "/versions/" + version_id, "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_VERSION_EXACT_READ",
    )
    exact_version_id = _validate_version_dto(
        exact_version, workspace_id, template_id, published_name, baseline_streams,
        baseline_commands, publish_source_revision, 1, "VERSION_EXACT_READ",
    )
    if status != 200 or exact_version_id != version_id:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_VERSION_EXACT_READ")
    status, exact_recovery = _request(
        http_json, opener, backend_url,
        template_path + "/versions?sourceRevision=" + str(publish_source_revision),
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_EXACT",
    )
    exact_recovery_receipt = _validate_version_page(
        status, exact_recovery, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands,
        [(version_id, 1, publish_source_revision)], "RECOVERY_EXACT",
    )
    status, wrong_family_recovery = _request(
        http_json, opener, backend_url,
        template_path + "/versions?sourceRevision=" + str(sibling_revision),
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_WRONG_FAMILY",
    )
    wrong_family_page = _validate_version_page(
        status, wrong_family_recovery, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands, [], "RECOVERY_WRONG_FAMILY",
    )
    status, missing_recovery = _request(
        http_json, opener, backend_url, template_path + "/versions?sourceRevision=99",
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_MISSING",
    )
    missing_page = _validate_version_page(
        status, missing_recovery, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands, [], "RECOVERY_MISSING",
    )
    status, response = _request(
        http_json, opener, backend_url,
        template_path + "/versions/" + sibling_version_id, "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_VERSION_WRONG_FAMILY",
    )
    wrong_family_exact = _validate_template_http_error(
        status, response, 404, "RESOURCE_NOT_FOUND", "VERSION_WRONG_FAMILY",
    )
    after_reader_checks = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_reader_checks, after_reader_checks)
    cases.extend((
        {"scenario": "VERSION_EXACT_READ", "status": 200,
         "sourceRevision": publish_source_revision},
        {"scenario": "RECOVERY_EXACT", **exact_recovery_receipt,
         "sourceRevision": publish_source_revision},
        {"scenario": "RECOVERY_WRONG_FAMILY_EMPTY", **wrong_family_page,
         "sourceRevision": sibling_revision},
        {"scenario": "RECOVERY_MISSING_EMPTY", **missing_page, "sourceRevision": 99},
        {"scenario": "VERSION_WRONG_FAMILY_DENIED", **wrong_family_exact},
    ))

    user_workspace_id = secondary_workspace_id
    before_user_denials = read_database_projection(database, database_name, workspace_id, actor_id)
    user_denial_receipts = []
    for path, method, request_revision, stage in (
            (template_path + "/versions", "GET", None,
             "WRITE_ACCEPTANCE_TEMPLATE_USER_LIST_DENIED"),
            (template_path + "/versions/" + version_id, "GET", None,
             "WRITE_ACCEPTANCE_TEMPLATE_USER_EXACT_DENIED"),
            (template_path + "/publish", "POST", published_revision,
             "WRITE_ACCEPTANCE_TEMPLATE_USER_PUBLISH_DENIED")):
        status, response = _request(
            http_json, opener, backend_url, path, method, token,
            user_workspace_id, stage, revision=request_revision,
        )
        scenario = stage.removeprefix("WRITE_ACCEPTANCE_TEMPLATE_")
        user_denial_receipts.append(_validate_template_http_error(
            status, response, 403, "FORBIDDEN", scenario,
        ))
    after_user_denials = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_user_denials, after_user_denials)
    cases.append({
        "scenario": "USER_LIBRARY_AND_PUBLISH_DENIED",
        "requests": user_denial_receipts,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_user_denials),
        "databaseAfter": projection_receipt(after_user_denials),
    })

    before_clone = read_database_projection(database, database_name, workspace_id, actor_id)
    status, cloned_draft = _request(
        http_json, opener, backend_url, template_path + "/draft", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_CLONE_PUBLISHED_VERSION",
        {"sourceVersionId": version_id}, published_revision,
    )
    _, second_source_revision = _validate_draft(
        cloned_draft, workspace_id, published_name, baseline_streams,
        baseline_commands, "CLONE_PUBLISHED_VERSION",
    )
    if (status != 200 or second_source_revision != published_revision + 1
            or cloned_draft.get("latestPublishedVersionId") != version_id):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_CLONE_PUBLISHED_VERSION")
    after_clone = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_clone, actor_id, template_id, published_name, "DRAFT",
        second_source_revision, [(version_id, 1, publish_source_revision)],
        [version_id], "CLONE_PUBLISHED_VERSION",
    )
    cases.append({
        "scenario": "CLONE_PUBLISHED_VERSION",
        "status": status,
        "revision": second_source_revision,
        "databaseBefore": projection_receipt(before_clone),
        "databaseAfter": projection_receipt(after_clone),
    })

    before_second_publish = read_database_projection(database, database_name, workspace_id, actor_id)
    status, second_published = _request(
        http_json, opener, backend_url, template_path + "/publish", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_SECOND", revision=second_source_revision,
    )
    second_version_id = _validate_template_published(
        second_published, workspace_id, template_id, second_source_revision + 1,
        published_name, baseline_streams, baseline_commands,
        second_source_revision, 2, "PUBLISH_SECOND",
    )
    if status != 200:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_SECOND")
    after_second_publish = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_second_publish, actor_id, template_id, published_name, "PUBLISHED",
        second_source_revision + 1,
        [(version_id, 1, publish_source_revision),
         (second_version_id, 2, second_source_revision)],
        [version_id, second_version_id], "PUBLISH_SECOND",
    )
    later_first_version_rows = [
        row for row in after_second_publish["versions"] if row["versionId"] == version_id
    ]
    if (len(later_first_version_rows) != 1
            or later_first_version_rows[0]["sourceRevision"] != publish_source_revision
            or later_first_version_rows[0]["contentDigest"] != first_version_row["contentDigest"]
            or not _json_bytes_equal(later_first_version_rows[0], first_version_row)):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_FIRST_SNAPSHOT_CHANGED")
    later_device_projection = read_device_database_projection(
        database, database_name, workspace_id, secondary_workspace_id,
        actor_id, version_id, device_serial,
    )
    assert_device_projection_unchanged(registered_device_projection, later_device_projection)
    _assert_device_race_projection(
        later_device_projection, workspace_id, secondary_workspace_id,
        actor_id, version_id, device_serial, device_id,
    )
    cases.append({
        "scenario": "PUBLISH_SECOND_RESPONSE",
        "status": status,
        "sourceRevision": second_source_revision,
        "databaseBefore": projection_receipt(before_second_publish),
        "databaseAfter": projection_receipt(after_second_publish),
    })
    cases.append({
        "scenario": "DEVICE_PIN_AND_SNAPSHOT_STABLE_AFTER_LATER_PUBLISH",
        "registeredStatus": 201,
        "devicePinStable": True,
        "snapshotUuidStable": True,
        "snapshotSourceRevisionStable": True,
        "snapshotDigestStable": True,
        "snapshotSourceRevision": publish_source_revision,
        "snapshotDigest": first_version_row["contentDigest"],
        "deviceObserverBefore": device_projection_receipt(before_device_registration),
        "deviceObserverRegistered": device_projection_receipt(registered_device_projection),
        "deviceObserverAfterSecondPublish": device_projection_receipt(later_device_projection),
    })

    before_later_recovery = read_database_projection(database, database_name, workspace_id, actor_id)
    status, second_recovery = _request(
        http_json, opener, backend_url,
        template_path + "/versions?sourceRevision=" + str(second_source_revision),
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_SECOND",
    )
    second_recovery_receipt = _validate_version_page(
        status, second_recovery, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands,
        [(second_version_id, 2, second_source_revision)], "RECOVERY_SECOND",
    )
    status, first_recovery = _request(
        http_json, opener, backend_url,
        template_path + "/versions?sourceRevision=" + str(publish_source_revision),
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_FIRST_AFTER_LATER_PUBLISH",
    )
    first_recovery_receipt = _validate_version_page(
        status, first_recovery, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands,
        [(version_id, 1, publish_source_revision)], "RECOVERY_FIRST_AFTER_LATER_PUBLISH",
    )
    after_later_recovery = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_later_recovery, after_later_recovery)
    cases.extend((
        {"scenario": "RECOVERY_SECOND", **second_recovery_receipt,
         "sourceRevision": second_source_revision},
        {"scenario": "RECOVERY_FIRST_AFTER_LATER_PUBLISH", **first_recovery_receipt,
         "sourceRevision": publish_source_revision},
    ))

    status, unfiltered_versions = _request(
        http_json, opener, backend_url, template_path + "/versions?limit=1", "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_VERSIONS_FIRST_PAGE",
    )
    try:
        if (status != 200 or not isinstance(unfiltered_versions, dict)
                or set(unfiltered_versions) != {"items", "nextCursor"}
                or not isinstance(unfiltered_versions["items"], list)
                or len(unfiltered_versions["items"]) != 1
                or not isinstance(unfiltered_versions["nextCursor"], str)
                or not unfiltered_versions["nextCursor"]):
            raise ValueError
        first_page_item = unfiltered_versions["items"][0]
        page_version_id = str(UUID(first_page_item["id"]))
        page_expected = {
            version_id: (1, publish_source_revision),
            second_version_id: (2, second_source_revision),
        }[page_version_id]
        _validate_version_dto(
            first_page_item, workspace_id, template_id, published_name,
            baseline_streams, baseline_commands, page_expected[1],
            page_expected[0], "VERSIONS_FIRST_PAGE",
        )
        borrowed_cursor = unfiltered_versions["nextCursor"]
    except (KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_VERSIONS_FIRST_PAGE") from None
    cursor_query = urlencode({
        "sourceRevision": str(publish_source_revision),
        "limit": "1",
        "cursor": borrowed_cursor,
    })
    before_cursor_denial = read_database_projection(database, database_name, workspace_id, actor_id)
    status, response = _request(
        http_json, opener, backend_url, template_path + "/versions?" + cursor_query,
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_CURSOR_FILTER_MISMATCH",
    )
    cursor_denial = _validate_template_http_error(
        status, response, 422, "CURSOR_INVALID", "CURSOR_FILTER_MISMATCH",
    )
    after_cursor_denial = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(before_cursor_denial, after_cursor_denial)
    cases.append({
        "scenario": "CURSOR_FILTER_MISMATCH_DENIED",
        **cursor_denial,
        "databaseUnchanged": True,
        "databaseBefore": projection_receipt(before_cursor_denial),
        "databaseAfter": projection_receipt(after_cursor_denial),
    })

    before_legacy_clone = read_database_projection(database, database_name, workspace_id, actor_id)
    status, legacy_source_draft = _request(
        http_json, opener, backend_url, template_path + "/draft", "POST", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_LEGACY_SOURCE_CLONE",
        {"sourceVersionId": second_version_id}, second_source_revision + 1,
    )
    _, legacy_root_revision = _validate_draft(
        legacy_source_draft, workspace_id, published_name, baseline_streams,
        baseline_commands, "LEGACY_SOURCE_CLONE",
    )
    if (status != 200 or legacy_root_revision != second_source_revision + 2
            or legacy_source_draft.get("latestPublishedVersionId") != second_version_id):
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_SOURCE_CLONE")
    after_legacy_clone = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_legacy_clone, actor_id, template_id, published_name, "DRAFT",
        legacy_root_revision,
        [(version_id, 1, publish_source_revision),
         (second_version_id, 2, second_source_revision)],
        [version_id, second_version_id], "LEGACY_SOURCE_CLONE",
    )
    legacy_version_id = _seed_legacy_template_snapshot(
        database, database_name, workspace_id, template_id, second_version_id, actor_id,
    )
    after_legacy_seed = read_database_projection(database, database_name, workspace_id, actor_id)
    _assert_template_projection(
        after_legacy_seed, actor_id, template_id, published_name, "DRAFT",
        legacy_root_revision,
        [(version_id, 1, publish_source_revision),
         (second_version_id, 2, second_source_revision), (legacy_version_id, 3, None)],
        [version_id, second_version_id], "LEGACY_NULL_SEED",
    )
    cases.append({
        "scenario": "LEGACY_NULL_SOURCE_REVISION_SEEDED",
        "version": 3,
        "sourceRevision": None,
        "databaseBefore": projection_receipt(after_legacy_clone),
        "databaseAfter": projection_receipt(after_legacy_seed),
    })

    status, legacy_version = _request(
        http_json, opener, backend_url,
        template_path + "/versions/" + legacy_version_id, "GET", token,
        workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_LEGACY_EXACT_READ",
    )
    legacy_read_id = _validate_version_dto(
        legacy_version, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands, None, 3, "LEGACY_EXACT_READ",
    )
    if status != 200 or legacy_read_id != legacy_version_id:
        raise RuntimeError("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_EXACT_READ")
    status, legacy_filter = _request(
        http_json, opener, backend_url,
        template_path + "/versions?sourceRevision=" + str(legacy_root_revision),
        "GET", token, workspace_id, "WRITE_ACCEPTANCE_TEMPLATE_LEGACY_FILTER_EMPTY",
    )
    legacy_empty_page = _validate_version_page(
        status, legacy_filter, workspace_id, template_id, published_name,
        baseline_streams, baseline_commands, [], "LEGACY_FILTER_EMPTY",
    )
    after_legacy_reads = read_database_projection(database, database_name, workspace_id, actor_id)
    assert_projection_unchanged(after_legacy_seed, after_legacy_reads)
    cases.extend((
        {"scenario": "LEGACY_EXACT_READ_NULL_SOURCE_REVISION", "status": 200,
         "sourceRevision": None},
        {"scenario": "LEGACY_SOURCE_REVISION_FILTER_EMPTY", **legacy_empty_page,
         "sourceRevision": legacy_root_revision},
    ))

    return {
        "phase": "template",
        "cases": cases,
        "finalDatabase": projection_receipt(after_legacy_reads),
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

    # Dùng Admin và revision đọc từ fixture của chính run để chứng minh role stock ghi CAS được.
    patch = {"room": "Synthetic metadata room", "tags": ["stock-cas"]}
    patch_status, patched, patch_cache = _device_detail_request(
        first_opener, backend_url, device_id, first_token, workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_METADATA_PATCH", patch=patch, revision=detail_body["revision"],
    )
    expected_patch = {
        **expected_recovery, **patch, "revision": detail_body["revision"] + 1,
        "updatedAt": patched.get("updatedAt"),
    }
    if (patch_status != 200 or patch_cache != "private, no-store"
            or not isinstance(expected_patch["updatedAt"], str)
            or expected_patch["updatedAt"] == detail_body["updatedAt"]
            or not _json_bytes_equal(patched, expected_patch)):
        raise RuntimeError(f"WRITE_ACCEPTANCE_DEVICE_METADATA_PATCH_STATUS_{patch_status}")
    read_status, readback, read_cache = _device_detail_request(
        first_opener, backend_url, device_id, first_token, workspace_id,
        "WRITE_ACCEPTANCE_DEVICE_METADATA_READBACK",
    )
    if (read_status != 200 or read_cache != "private, no-store"
            or not _json_bytes_equal(readback, {
                **patched, "templateSnapshot": detail_body["templateSnapshot"],
                "snapshotAt": readback.get("snapshotAt"),
            })
            or not isinstance(readback.get("snapshotAt"), str)):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_METADATA_READBACK")
    final_projection = read_projection()
    try:
        # PostgreSQL JSONB và DTO dùng cách ghi UTC khác nhau; so timestamp theo cùng thời điểm.
        stored_timestamp = final_projection["devices"][0]["updatedAt"]
        if (datetime.fromisoformat(stored_timestamp) != datetime.fromisoformat(patched["updatedAt"])
                or not _json_bytes_equal(final_projection, {
                    **after_race, "devices": [{
                        **after_race["devices"][0], "revision": patched["revision"],
                        "updatedAt": stored_timestamp,
                    }],
                })):
            raise ValueError
    except (IndexError, KeyError, TypeError, ValueError):
        raise RuntimeError("WRITE_ACCEPTANCE_DEVICE_METADATA_PROJECTION") from None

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
        "metadataCas": {"status": patch_status, "cacheControl": patch_cache,
                        "revisionIncremented": True, "pinnedReadback": True},
        "finalDatabase": device_projection_receipt(final_projection),
        "observer": "independent_owner_read_only_transaction",
    }
