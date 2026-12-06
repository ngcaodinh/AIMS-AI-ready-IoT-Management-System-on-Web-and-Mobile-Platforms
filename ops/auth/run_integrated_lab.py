"""Runner PostgreSQL disposable cho Auth Lab template/device khi opt-in."""

import argparse
import errno
from contextlib import contextmanager, nullcontext
import getpass
import hashlib
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from urllib.parse import urlencode
from pathlib import Path
from uuid import UUID, uuid4

import run_local as launcher


ROOT = launcher.ROOT
ROLE = launcher.ROLE
DATABASE = launcher.DATABASE
TEMPLATE_PUBLISH_DIAGNOSTIC_PREFIX = 'TEMPLATE_PUBLISH_DIAGNOSTIC|'
TEMPLATE_PUBLISH_DIAGNOSTIC_STAGES = frozenset((
    'ADMISSION', 'VERSION_ALLOCATION', 'PARENT_INSERT', 'DEFINITION_INSERT',
    'ENUM_INSERT', 'CAPABILITY_INSERT', 'ROOT_CAS', 'SNAPSHOT_READ',
    'SNAPSHOT_VERIFY', 'SNAPSHOT_COMPARE', 'AUDIT', 'COMMIT',
))
TEMPLATE_PUBLISH_DIAGNOSTIC_SQLSTATE_CLASSES = {
    '23502': '23', '23503': '23', '23505': '23', '23514': '23',
    '40001': '40', '40P01': '40', '25P02': '25', '42501': '42',
    'P0001': 'P0',
}
MAX_TEMPLATE_PUBLISH_DIAGNOSTIC_CHARS = 4096
RUN_LABEL = 'com.iot.integrated-lab-run'
CONTAINER_PREFIX = 'iot-integrated-lab-'
FIXTURE_CONTENT_DIGEST = 'a71f5eb9a300535bdea7b8261896ae285f9117dc69e6725707ff5d8398dbc591'
# Cổng và deadline của smoke browser được cố định để khớp Vite proxy và giới hạn QA.
PICKER_WEB_PORT = 5173
PICKER_CHILD_TIMEOUT_SECONDS = 120
PICKER_CLEANUP_TIMEOUT_SECONDS = 15
PICKER_MAX_OUTPUT_BYTES = 1024
PICKER_OWNER_MARKER = '.auth-lab-picker-owner'
# Backend bind IPv4 localhost; Vite dùng localhost nên browser có thể tới cả hai family.
PICKER_API_PROBE_ADDRESSES = ((socket.AF_INET, '127.0.0.1'),)
PICKER_WEB_PROBE_ADDRESSES = (
    (socket.AF_INET, '127.0.0.1'),
    (socket.AF_INET6, '::1'),
)
PICKER_ADDRESS_IN_USE_CODES = frozenset((errno.EADDRINUSE, 10048))
FEATURE_TABLES = (
    'templates', 'template_versions', 'template_draft_streams',
    'template_draft_enum_values', 'template_draft_capabilities',
    'datastream_definitions', 'datastream_enum_values', 'datastream_capabilities',
    'devices', 'device_runtime', 'actuator_states', 'device_credentials',
    'provisioning_operations',
    'audit_events',
    'rules', 'rule_drafts', 'rule_draft_actions', 'rule_draft_references',
    'rule_versions', 'schedule_occurrences',
)
# Chỉ cho qua marker cố định của projection race; không phản chiếu dữ liệu hay exception.
DEVICE_RACE_PROJECTION_MARKERS = frozenset((
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_SCOPE_COUNTS',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_CAPABILITY_SIGNATURE',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_DEVICE_COUNT',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_DEVICE_IDENTITY_OR_STATE',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_RUNTIME_COUNT',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_RUNTIME_SCOPE_OR_STATE',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_ACTUATOR_COUNT_OR_KEYS',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_ACTUATOR_SCOPE_PIN_OR_STATE',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_COUNT',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_IDENTITY_OR_OUTCOME',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_DIFF_SIGNATURE',
    'WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_SHAPE',
))


def _columns(*values):
    """Chuẩn hóa allowlist tên cột cố định dùng trong ACL lab."""
    return tuple(values)


# Chỉ cấp cột đúng theo SQL Workbench/recovery/poll đã mount và được duyệt.
COLUMN_PRIVILEGES = {
    'templates': {
        'SELECT': _columns('workspace_id', 'template_id', 'name', 'model', 'description',
                            'lifecycle_status', 'revision', 'created_at', 'updated_at'),
        'INSERT': _columns('workspace_id', 'template_id', 'name', 'model', 'description',
                           'created_by_user_id', 'created_at', 'updated_at'),
        'UPDATE': _columns('name', 'model', 'description', 'lifecycle_status', 'revision', 'updated_at'),
    },
    'template_draft_streams': {
        'SELECT': _columns('workspace_id', 'template_id', 'stream_key', 'display_name', 'data_type',
                           'direction', 'channel_kind', 'unit', 'min_value', 'max_value',
                           'string_max_length', 'default_value', 'revision'),
        'INSERT': _columns('workspace_id', 'template_id', 'stream_key', 'display_name', 'data_type',
                           'direction', 'channel_kind', 'unit', 'min_value', 'max_value',
                           'string_max_length', 'default_value'),
        'UPDATE': _columns('display_name', 'data_type', 'direction', 'channel_kind', 'unit',
                           'min_value', 'max_value', 'string_max_length', 'default_value', 'revision'),
    },
    'template_draft_enum_values': {
        'SELECT': _columns('workspace_id', 'template_id', 'stream_key', 'enum_value'),
        'INSERT': _columns('workspace_id', 'template_id', 'stream_key', 'enum_value'),
    },
    'template_draft_capabilities': {
        'SELECT': _columns('workspace_id', 'template_id', 'stream_key', 'command_type', 'safe_value'),
        'INSERT': _columns('workspace_id', 'template_id', 'stream_key', 'command_type', 'safe_value'),
    },
    'template_versions': {
        'SELECT': _columns('workspace_id', 'template_version_id', 'template_id', 'version_number',
                           'name', 'model', 'published_at', 'published_by_user_id', 'content_digest',
                           'source_revision'),
        'INSERT': _columns('workspace_id', 'template_version_id', 'template_id', 'version_number',
                           'name', 'model', 'published_at', 'published_by_user_id', 'content_digest',
                           'source_revision'),
    },
    'datastream_definitions': {
        'SELECT': _columns('workspace_id', 'template_version_id', 'stream_key', 'display_name',
                           'data_type', 'direction', 'channel_kind', 'unit', 'min_value', 'max_value',
                           'string_max_length', 'default_value'),
        'INSERT': _columns('workspace_id', 'template_version_id', 'stream_key', 'display_name',
                           'data_type', 'direction', 'channel_kind', 'unit', 'min_value', 'max_value',
                           'string_max_length', 'default_value'),
    },
    'datastream_enum_values': {
        'SELECT': _columns('workspace_id', 'template_version_id', 'stream_key', 'enum_value'),
        'INSERT': _columns('workspace_id', 'template_version_id', 'stream_key', 'enum_value'),
    },
    'datastream_capabilities': {
        'SELECT': _columns('workspace_id', 'template_version_id', 'stream_key', 'command_type', 'safe_value'),
        'INSERT': _columns('workspace_id', 'template_version_id', 'stream_key', 'command_type', 'safe_value'),
    },
    'devices': {
        'SELECT': _columns('workspace_id', 'device_id', 'owner_user_id', 'template_version_id',
                           'serial_number', 'name', 'model', 'lifecycle_status', 'hardware_revision',
                           'firmware_version', 'firmware_digest', 'revision', 'created_at', 'updated_at',
                           'room', 'tags'),
        'INSERT': _columns('device_id', 'workspace_id', 'serial_number', 'template_version_id',
                           'owner_user_id', 'name', 'model', 'lifecycle_status', 'created_at', 'updated_at'),
        'UPDATE': _columns('name', 'room', 'tags', 'revision', 'updated_at'),
    },
    'device_runtime': {
        'SELECT': _columns('workspace_id', 'device_id', 'presence_state', 'last_seen_at', 'maintenance'),
        'INSERT': _columns('workspace_id', 'device_id', 'presence_state', 'maintenance'),
    },
    'device_credentials': {
        'SELECT': _columns('workspace_id', 'device_id', 'credential_generation', 'credential_state'),
    },
    'actuator_states': {
        'INSERT': _columns('workspace_id', 'device_id', 'stream_key', 'pinned_template_version_id',
                           'manual_epoch', 'reported_source'),
    },
    'provisioning_operations': {
        'SELECT': _columns('workspace_id', 'actor_user_id', 'provisioning_operation_id', 'device_id',
                           'delivery_channel', 'state', 'delivery_status', 'expires_at', 'claimed_at',
                           'error_code', 'retry_count'),
    },
    'audit_events': {
        'SELECT': _columns('audit_event_id', 'workspace_id', 'actor_user_id', 'event_type', 'outcome',
                           'occurred_at', 'created_at', 'resource_type', 'resource_id', 'correlation_id',
                           'reason_code', 'redacted_diff'),
        'INSERT': _columns('audit_event_id', 'workspace_id', 'actor_user_id', 'session_id', 'event_type',
                           'outcome', 'occurred_at', 'resource_type', 'resource_id', 'correlation_id',
                           'reason_code', 'redacted_diff', 'client_type'),
    },
    # Lưu draft theo CAS và đọc lịch hiện hành để dựng Rule summary cho owner.
    'rules': {
        'SELECT': _columns('workspace_id', 'rule_id', 'owner_user_id', 'name', 'lifecycle_status',
                           'published_rule_version_id', 'active_rule_version_id', 'revision',
                           'draft_revision', 'created_at', 'updated_at'),
        'INSERT': _columns('workspace_id', 'rule_id', 'owner_user_id', 'name', 'created_at', 'updated_at'),
        'UPDATE': _columns('name', 'revision', 'draft_revision', 'updated_at'),
    },
    'rule_drafts': {
        'SELECT': _columns('workspace_id', 'rule_id', 'schema_version', 'trigger_type', 'trigger_config',
                           'condition_ast', 'priority', 'cooldown_seconds', 'on_failure'),
        'INSERT': _columns('workspace_id', 'rule_id', 'schema_version', 'trigger_type', 'trigger_config',
                           'condition_ast', 'priority', 'cooldown_seconds', 'on_failure'),
        'UPDATE': _columns('schema_version', 'trigger_type', 'trigger_config', 'condition_ast',
                           'priority', 'cooldown_seconds', 'on_failure'),
    },
    'rule_draft_actions': {
        'SELECT': _columns('workspace_id', 'rule_id', 'action_position', 'action_definition_id',
                           'action_type', 'wait_seconds', 'target_device_id', 'target_stream_key',
                           'target_value', 'notification_config'),
        'INSERT': _columns('workspace_id', 'rule_id', 'action_position', 'action_definition_id',
                           'action_type', 'wait_seconds', 'target_device_id', 'target_template_version_id',
                           'target_stream_key', 'target_value', 'notification_config'),
    },
    'rule_draft_references': {
        'SELECT': _columns('workspace_id', 'rule_id'),
        'INSERT': _columns('workspace_id', 'rule_id', 'reference_path', 'device_id',
                           'template_version_id', 'stream_key', 'reference_kind'),
    },
    'rule_versions': {'SELECT': _columns('workspace_id', 'rule_version_id', 'trigger_type')},
    'schedule_occurrences': {'SELECT': _columns('workspace_id', 'rule_version_id', 'scheduled_at', 'state')},
}
DRAFT_DELETE_TABLES = frozenset((
    'template_draft_streams', 'template_draft_enum_values', 'template_draft_capabilities',
    'rule_draft_actions', 'rule_draft_references',
))
REALTIME_OUTBOX_READER = 'public.read_realtime_outbox_v1(uuid,uuid)'
RULE_OUTBOX_READER = 'public.read_rule_realtime_outbox_v1(uuid,uuid)'
RULE_PUBLICATION_READER = 'public.read_rule_publication_outbox_v2(uuid,uuid)'
BATCH_ONE_ACL_MIGRATION = 'platform-0031-realtime-outbox'

# Cột cho seed workspace hiện hành, CAS Dashboard 0030, projection WS 0031 và lịch sử 014/015.
BATCH_ONE_COLUMN_PRIVILEGES = {
    'workspace_runtime_quotas': {'INSERT': _columns('workspace_id')},
    'workspace_notification_preferences': {
        'INSERT': _columns('workspace_id', 'user_id', 'enabled', 'minimum_severity'),
    },
    'dashboards': {
        'SELECT': _columns('workspace_id', 'dashboard_id', 'owner_user_id', 'title',
                           'schema_version', 'revision', 'lifecycle_status', 'created_at',
                           'updated_at', 'widget_config'),
        'INSERT': _columns('workspace_id', 'dashboard_id', 'owner_user_id', 'title',
                           'created_at', 'updated_at'),
        'UPDATE': _columns('title', 'revision', 'lifecycle_status', 'updated_at', 'widget_config'),
    },
    'dashboard_widgets': {'SELECT': _columns('workspace_id', 'dashboard_id')},
    'commands': {'SELECT': _columns('workspace_id', 'command_id', 'device_id', 'stream_key',
                                    'origin_type', 'state', 'outcome', 'numeric_value', 'boolean_value',
                                    'text_value', 'admitted_at', 'deadline_at', 'terminal_at', 'revision')},
    'command_result_receipts': {'SELECT': _columns('workspace_id', 'command_id')},
    'command_evidence': {'SELECT': _columns('workspace_id', 'command_id')},
    'command_resolutions': {'SELECT': _columns('workspace_id', 'command_id')},
    'outbox_events': {
        'INSERT': _columns('outbox_event_id', 'workspace_id', 'event_key', 'event_type',
                           'payload_schema_version', 'payload', 'created_at'),
    },
    'telemetry_receipts': {'SELECT': _columns('workspace_id', 'device_id', 'ingestion_sequence')},
    'telemetry_envelopes': {
        'SELECT': _columns('workspace_id', 'device_id', 'envelope_id', 'observed_at',
                           'received_at', 'time_basis', 'ingestion_sequence'),
    },
    'telemetry_points': {
        'SELECT': _columns('workspace_id', 'device_id', 'envelope_id', 'point_index', 'stream_key',
                           'event_at', 'quality', 'value_type', 'numeric_value',
                           'boolean_value', 'text_value'),
    },
}

# Writer 0045/0046 tạo version và pin một lần; chỉ aggregate pointer có UPDATE.
RULE_PUBLICATION_COLUMN_PRIVILEGES = {
    'rules': COLUMN_PRIVILEGES['rules'] | {
        'UPDATE': COLUMN_PRIVILEGES['rules']['UPDATE'] + ('published_rule_version_id', 'lifecycle_status'),
    },
    'rule_versions': {
        'SELECT': COLUMN_PRIVILEGES['rule_versions']['SELECT'] + ('rule_id', 'version_number', 'published_at'),
        'INSERT': _columns('workspace_id', 'rule_id', 'rule_version_id', 'version_number', 'trigger_type',
                           'trigger_config', 'condition_ast', 'schema_version', 'cooldown_seconds',
                           'priority', 'on_failure', 'content_digest', 'published_at',
                           'source_draft_revision', 'name_snapshot', 'calendar_policy_version',
                           'tzdb_version', 'tzdb_artifact_sha256'),
    },
    'rule_version_actions': {
        'SELECT': _columns('workspace_id', 'rule_version_id', 'action_position', 'wait_seconds'),
        'INSERT': _columns('workspace_id', 'rule_version_id', 'action_position', 'action_definition_id',
                           'action_type', 'wait_seconds', 'target_device_id', 'target_template_version_id',
                           'target_stream_key', 'target_value', 'notification_config'),
    },
    'rule_version_references': {
        'SELECT': _columns('workspace_id', 'rule_version_id', 'reference_path', 'template_version_id'),
        'INSERT': _columns('workspace_id', 'rule_version_id', 'reference_path', 'device_id',
                           'template_version_id', 'stream_key', 'reference_kind'),
    },
}


def batch_one_acl_available(database):
    """Kiểm ledger và capability 0031 trên DB do runner sở hữu.

    Param: database — PostgreSQL disposable vừa áp và đối chiếu ledger.
    Output: true khi có cả migration và reader; false ở baseline trước 0031.
    Errors: không cấp quyền khi chỉ có một trong hai bằng chứng.
    """
    status = database.sql(
        "SELECT EXISTS(SELECT 1 FROM migration_control.applied_migrations "
        f"WHERE version='{BATCH_ONE_ACL_MIGRATION}'),"
        f"to_regprocedure('{REALTIME_OUTBOX_READER}') IS NOT NULL;",
        role=database.ADMIN, database=DATABASE,
    ).stdout.strip()
    if status not in ('t|t', 'f|f'):
        raise RuntimeError('INTEGRATED_LAB_BATCH_ONE_SCHEMA')
    return status == 't|t'


class _LoopbackRedirectBlocker(urllib.request.HTTPRedirectHandler):
    """Chặn redirect để Authorization không bị gửi ra ngoài listener loopback."""

    def redirect_request(self, request, response, code, message, headers, new_url):
        """Từ chối mọi Location; không chuyển bearer token sang URL khác."""
        return None


def integrated_grants_sql(batch_one=False, rule_realtime=False, rule_publication=False):
    """Dựng overlay ACL từ allowlist literal đã duyệt, không nhận identifier bên ngoài.

    Param: batch_one — bật ACL projection sau khi kiểm migration 0031.
    Param: rule_realtime — cấp quyền gọi projection owner-only của migration 0038.
    Param: rule_publication — cấp cột writer bất biến và projection v2 của 0045.
    Output: script SQL dùng đúng role, bảng và cột cố định của integrated lab.
    Side effects: không tự chạy; caller thực thi script bằng owner của DB disposable.
    """
    # Raw SQL chỉ nội suy hằng số module; không đưa input người dùng hoặc fixture vào quyền.
    statements = ['BEGIN;', f'REVOKE SELECT, INSERT ON TABLE public.audit_events FROM {ROLE};']
    columns_by_table = COLUMN_PRIVILEGES
    if batch_one:
        # Producer IAM/Device/CAS chỉ INSERT; WebSocket đọc projection, không đọc payload thô.
        statements.append(f'REVOKE SELECT, INSERT ON TABLE public.outbox_events FROM {ROLE};')
        columns_by_table = COLUMN_PRIVILEGES | BATCH_ONE_COLUMN_PRIVILEGES
    if rule_publication:
        columns_by_table = columns_by_table | RULE_PUBLICATION_COLUMN_PRIVILEGES
    for table, grants in columns_by_table.items():
        for privilege, columns in grants.items():
            names = ', '.join(columns)
            statements.append(
                f'GRANT {privilege} ({names}) ON TABLE public.{table} TO {ROLE};'
            )
    for table in sorted(DRAFT_DELETE_TABLES):
        statements.append(f'GRANT DELETE ON TABLE public.{table} TO {ROLE};')
    # The invoker-context capability trigger calls this pure value validator.
    statements.append(
        f'GRANT EXECUTE ON FUNCTION public.assert_stream_value('
        f'public.datastream_definitions,jsonb,boolean) TO {ROLE};'
    )
    if batch_one:
        statements.append(f'GRANT EXECUTE ON FUNCTION {REALTIME_OUTBOX_READER} TO {ROLE};')
    if rule_realtime:
        statements.append(f'GRANT EXECUTE ON FUNCTION {RULE_OUTBOX_READER} TO {ROLE};')
    if rule_publication:
        statements.append(f'GRANT EXECUTE ON FUNCTION {RULE_PUBLICATION_READER} TO {ROLE};')
    statements.append('COMMIT;')
    return '\n'.join(statements)


def verify_effective_acl(database, batch_one=False, rule_realtime=False, rule_publication=False):
    """Đọc lại từng column/table privilege và mọi boundary của role runtime.

    Param: database — DB disposable, lệnh catalog chỉ đọc chạy bằng admin.
    Param: batch_one — kiểm cả quyền đọc projection và history khi đã áp 0031.
    Param: rule_realtime — kiểm quyền gọi đúng routine Rule qua runtime role.
    Param: rule_publication — kiểm đúng cột và routine của publisher đã bật.
    Output: evidence không chứa credential, hoặc lỗi cố định nếu ACL vượt allowlist.
    Errors: RuntimeError khi thiếu/thừa quyền, membership hoặc routine EXECUTE.
    """
    # Các identifier catalog chỉ đến từ allowlist module; truy vấn không ghép input bên ngoài.
    columns_by_table = COLUMN_PRIVILEGES | BATCH_ONE_COLUMN_PRIVILEGES if batch_one else COLUMN_PRIVILEGES
    if rule_publication:
        columns_by_table = columns_by_table | RULE_PUBLICATION_COLUMN_PRIVILEGES
    feature_tables = tuple(columns_by_table) if rule_publication else (
        FEATURE_TABLES + tuple(BATCH_ONE_COLUMN_PRIVILEGES) if batch_one else FEATURE_TABLES
    )
    table_names = ', '.join("'" + name + "'" for name in feature_tables)
    rows = database.sql(
        "SELECT c.relname,a.attname,"
        f"has_column_privilege('{ROLE}',c.oid,a.attnum,'SELECT'),"
        f"has_column_privilege('{ROLE}',c.oid,a.attnum,'INSERT'),"
        f"has_column_privilege('{ROLE}',c.oid,a.attnum,'UPDATE') "
        "FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
        "JOIN pg_attribute a ON a.attrelid=c.oid "
        f"WHERE n.nspname='public' AND c.relname IN ({table_names}) "
        "AND a.attnum>0 AND NOT a.attisdropped ORDER BY c.relname,a.attnum;",
        role=database.ADMIN, database=DATABASE,
    ).stdout.splitlines()

    observed = set()
    for row in rows:
        fields = row.split('|')
        if len(fields) != 5:
            raise RuntimeError('INTEGRATED_LAB_ACL_READBACK')
        table, column, *bits = fields
        key = (table, column)
        grants = columns_by_table.get(table)
        if grants is None or key in observed:
            raise RuntimeError('INTEGRATED_LAB_ACL_READBACK')
        observed.add(key)
        expected = frozenset(privilege for privilege, columns in grants.items() if column in columns)
        actual = frozenset(privilege for privilege, granted in zip(('SELECT', 'INSERT', 'UPDATE'), bits)
                           if granted == 't')
        if any(granted not in ('t', 'f') for granted in bits) or actual != expected:
            expected_label = ','.join(sorted(expected)) or 'NONE'
            actual_label = ','.join(sorted(actual)) or 'NONE'
            raise RuntimeError(
                f'INTEGRATED_LAB_ACL_MISMATCH:{table}.{column}:expected={expected_label}:actual={actual_label}'
            )
    granted_columns = {
        (table, column) for table, grants in columns_by_table.items()
        for columns in grants.values() for column in columns
    }
    if {table for table, _column in observed} != set(feature_tables) or not granted_columns <= observed:
        raise RuntimeError('INTEGRATED_LAB_ACL_READBACK')

    delete_bits = database.sql(
        "SELECT " + ','.join(
            f"has_table_privilege('{ROLE}','public.{table}','DELETE')"
            for table in feature_tables
        ) + " FROM (SELECT 1) AS one_row;",
        role=database.ADMIN, database=DATABASE,
    ).stdout.strip().split('|')
    if len(delete_bits) != len(feature_tables):
        raise RuntimeError('INTEGRATED_LAB_ACL_READBACK')
    for table, granted in zip(feature_tables, delete_bits):
        if granted != ('t' if table in DRAFT_DELETE_TABLES else 'f'):
            expected = 'DELETE' if table in DRAFT_DELETE_TABLES else 'NONE'
            actual = 'DELETE' if granted == 't' else 'NONE'
            raise RuntimeError(
                f'INTEGRATED_LAB_ACL_DELETE:{table}:expected={expected}:actual={actual}'
            )

    routine_names = (
        'public.assert_workspace_capable_admin(uuid)',
        'public.consume_websocket_ticket(bytea)',
        'public.assert_stream_value(public.datastream_definitions,jsonb,boolean)',
    ) + ((REALTIME_OUTBOX_READER,) if batch_one else ()) + ((RULE_OUTBOX_READER,) if rule_realtime else ())
    if rule_publication:
        routine_names += (RULE_PUBLICATION_READER,)
    approved_routine_oids = ','.join(f"to_regprocedure('{name}')" for name in routine_names)
    boundary_sql = "SELECT " + ','.join((
        f"has_schema_privilege('{ROLE}','public','USAGE')",
        f"has_schema_privilege('{ROLE}','public','CREATE')",
        f"has_database_privilege('{ROLE}','{DATABASE}','CONNECT')",
        f"has_database_privilege('{ROLE}','{DATABASE}','CREATE')",
        f"has_database_privilege('{ROLE}','{DATABASE}','TEMP')",
        f"(SELECT rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls "
        f"FROM pg_roles WHERE rolname='{ROLE}')",
        f"(SELECT rolcanlogin FROM pg_roles WHERE rolname='{ROLE}')",
        f"(SELECT rolconnlimit=16 AND rolvaliduntil>now() FROM pg_roles WHERE rolname='{ROLE}')",
        f"(SELECT count(*) FROM pg_auth_members WHERE member=(SELECT oid FROM pg_roles WHERE rolname='{ROLE}'))",
        f"(SELECT count(*) FROM pg_proc p CROSS JOIN LATERAL aclexplode("
        f"coalesce(p.proacl,acldefault('f',p.proowner))) acl "
        f"WHERE acl.grantee=(SELECT oid FROM pg_roles WHERE rolname='{ROLE}') "
        "AND acl.privilege_type='EXECUTE' "
        f"AND p.oid NOT IN ({approved_routine_oids}))",
        f"(SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
        f"WHERE n.nspname='public' AND c.relname IN ({table_names}) AND c.relkind IN ('r','p') "
        f"AND (has_table_privilege('{ROLE}',c.oid,'TRUNCATE') "
        f"OR has_table_privilege('{ROLE}',c.oid,'REFERENCES') "
        f"OR has_table_privilege('{ROLE}',c.oid,'TRIGGER')))",
        f"(SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
        f"WHERE n.nspname='public' AND c.relkind='S' "
        f"AND (has_sequence_privilege('{ROLE}',c.oid,'USAGE') "
        f"OR has_sequence_privilege('{ROLE}',c.oid,'SELECT') "
        f"OR has_sequence_privilege('{ROLE}',c.oid,'UPDATE')))",
        *(f"has_function_privilege('{ROLE}','{name}','EXECUTE')" for name in routine_names),
    )) + ';'
    boundaries = database.sql(boundary_sql, role=database.ADMIN, database=DATABASE).stdout.strip()
    if boundaries != 't|f|t|f|f|f|t|t|0|0|0|0' + '|t' * len(routine_names):
        raise RuntimeError('INTEGRATED_LAB_ACL_BOUNDARY:actual=' + boundaries.replace('|', ','))
    return {
        'principal': ROLE,
        'database': DATABASE,
        'connect': True,
        'schemaUsage': True,
        'columnPrivilegesReadBack': len(observed),
        'deletePrivilegesReadBack': len(feature_tables),
        'schemaCreate': False,
        'databaseCreate': False,
        'databaseTemp': False,
        'superuserOrRoleAdmin': False,
        'roleMemberships': 0,
        'unapprovedRoutineExecute': 0,
    }


def verify_batch_one_projection(database, password):
    """Đăng nhập role app của đúng lab để kiểm projection và từ chối payload thô.

    Param: database — container PostgreSQL disposable đã xác minh.
    Param: password — mật khẩu tạm; chỉ chuyển stdin, không đưa vào argv hoặc receipt.
    Output: marker boolean sau khi thực thi SELECT được phép và SELECT bị DB từ chối.
    """
    # Python text mode trên Windows gửi CRLF vào Docker stdin; bỏ CR trước SCRAM.
    command = (
        'IFS= read -r PGPASSWORD && PGPASSWORD=$(printf "%s" "$PGPASSWORD" | tr -d "\\r") && '
        'export PGPASSWORD && '
        f'exec psql -XqAtw -v ON_ERROR_STOP=1 -v VERBOSITY=verbose '
        f'-h /tmp -U {ROLE} -d {DATABASE}'
    )
    args = ('exec', '-i', database.CONTAINER, '/bin/sh', '-c', command)
    nil = '00000000-0000-0000-0000-000000000000'
    projected = database.docker(
        *args,
        input_text=password + '\n'
        f"SELECT session_user='{ROLE}' AND current_user='{ROLE}';\n"
        f"SELECT count(*)=0 FROM public.read_realtime_outbox_v1('{nil}','{nil}');\n",
        check=False,
    )
    denied = database.docker(
        *args, input_text=password + '\nSELECT payload FROM public.outbox_events WHERE false;\n',
        check=False,
    )
    if (projected.returncode != 0 or projected.stdout.splitlines() != ['t', 't']
            or denied.returncode != 3 or not re.search(r'ERROR:\s+42501:', denied.stderr)):
        raise RuntimeError('INTEGRATED_LAB_BATCH_ONE_PROJECTION_ACL')
    return {'realtimeProjectionCallable': True, 'rawOutboxPayloadDenied': True}


def _sql_uuid(value):
    """Chuẩn hóa UUID thành literal PostgreSQL; từ chối text không parse được trước khi ghép SQL."""
    return "'" + str(UUID(str(value))) + "'"


def seed_published_fixture(database, run_id, admin_user_id, denial_smoke=False,
                           noninitiator_user_id=None):
    """Seed published version và cặp poll metadata bằng fixture owner riêng.

    Param: database — DB disposable; mọi INSERT chạy bằng admin, không runtime role.
    Param: run_id, admin_user_id — UUID do runner sinh và đã seed trong lab.
    Output: UUID fixture và trạng thái nonfunctional; không trả credential.
    Errors: lỗi cố định theo stage nếu workspace hoặc transaction seed thất bại.
    Side effects: một transaction tạo published snapshot và poll metadata, không broker/secret.
    """
    admin_user = UUID(str(admin_user_id))
    noninitiator_user = None
    if denial_smoke:
        if noninitiator_user_id is None:
            raise ValueError('Denial smoke requires the run-owned noninitiator actor')
        noninitiator_user = UUID(str(noninitiator_user_id))
    workspace_result = database.sql(
        "SELECT workspace_id::text FROM memberships WHERE user_id=" + _sql_uuid(admin_user)
        + " AND role='ADMIN' AND status='ACTIVE' ORDER BY workspace_id LIMIT 1;",
        role=database.ADMIN, database=DATABASE,
    ).stdout.strip()
    if not workspace_result:
        raise RuntimeError('INTEGRATED_LAB_FIXTURE_WORKSPACE')
    workspace_id = UUID(workspace_result)
    # Lấy membership USER ACTIVE của chính actor để kiểm tra đổi scope qua UI thật.
    user_workspace_result = database.sql(
        "SELECT workspace_id::text FROM memberships WHERE user_id=" + _sql_uuid(admin_user)
        + " AND role='USER' AND status='ACTIVE' ORDER BY workspace_id LIMIT 1;",
        role=database.ADMIN, database=DATABASE,
    ).stdout.strip()
    if not user_workspace_result:
        raise RuntimeError('INTEGRATED_LAB_FIXTURE_USER_WORKSPACE')
    user_workspace_id = UUID(user_workspace_result)
    if user_workspace_id == workspace_id:
        raise RuntimeError('INTEGRATED_LAB_FIXTURE_WORKSPACE_SCOPE')
    template_id, version_id, device_id, operation_id = (uuid4() for _ in range(4))
    serial = 'INT0508-POLL-' + run_id.hex[:16]
    credential_identifier = 'int0508-fixture-' + run_id.hex
    noninitiator_seed = ''
    if noninitiator_user is not None:
        # Chỉ denial-smoke thêm cặp membership/grant của actor run-owned trong transaction owner.
        noninitiator_seed = f"""\\echo INT0508_SEED_NONINITIATOR
INSERT INTO public.memberships(workspace_id,user_id,role,current_grant_generation)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(noninitiator_user)},'ADMIN',1);
INSERT INTO public.membership_grants(workspace_id,user_id,grant_generation)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(noninitiator_user)},1);
"""
    # Digest cố định được kiểm bằng Rust ValidatedTemplate::canonical_bytes() trong test auth_lab.
    # SQL literal chỉ ghép UUID đã parse, giá trị fixture cố định và digest hex allowlist.
    statement = f"""BEGIN;
\\echo INT0508_SEED_TEMPLATE
{noninitiator_seed}
INSERT INTO public.templates(workspace_id,template_id,name,model,description,lifecycle_status,created_by_user_id,revision)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(template_id)},'INT-0508 Published G1 Fixture','G1_TEST_MODEL','Disposable integrated-lab fixture','PUBLISHED',{_sql_uuid(admin_user)},1);
\\echo INT0508_SEED_TEMPLATE_VERSION
INSERT INTO public.template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(version_id)},{_sql_uuid(template_id)},1,'INT-0508 Published G1 Fixture','G1_TEST_MODEL',{_sql_uuid(admin_user)},decode('{FIXTURE_CONTENT_DIGEST}','hex'));
\\echo INT0508_SEED_DEFINITION
INSERT INTO public.datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,default_value)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(version_id)},'fan','Fan','BOOLEAN','READ_WRITE','STATE','true'::jsonb);
\\echo INT0508_SEED_CAPABILITY
INSERT INTO public.datastream_capabilities(workspace_id,template_version_id,stream_key,command_type,safe_value)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(version_id)},'fan','SET_VALUE','false'::jsonb);
\\echo INT0508_SEED_POLL_DEVICE
INSERT INTO public.devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,lifecycle_status)
VALUES({_sql_uuid(device_id)},{_sql_uuid(workspace_id)},'{serial}',{_sql_uuid(version_id)},{_sql_uuid(admin_user)},'INT-0508 poll fixture','G1_TEST_MODEL','REGISTERED');
\\echo INT0508_SEED_POLL_RUNTIME
INSERT INTO public.device_runtime(workspace_id,device_id,presence_state,maintenance)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(device_id)},'UNKNOWN','NONE');
\\echo INT0508_SEED_CREDENTIAL_GENERATION
INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(device_id)},1,'{credential_identifier}',decode(repeat('00',32),'hex'),'PROVISIONING');
\\echo INT0508_SEED_POLL_OPERATION
INSERT INTO public.provisioning_operations(workspace_id,provisioning_operation_id,device_id,credential_generation,delivery_channel,state,actor_user_id,intent_at,expires_at)
VALUES({_sql_uuid(workspace_id)},{_sql_uuid(operation_id)},{_sql_uuid(device_id)},1,'USB_ONE_TIME','PENDING',{_sql_uuid(admin_user)},transaction_timestamp(),transaction_timestamp()+interval '10 minutes');
\\echo INT0508_SEED_COMMIT
COMMIT;"""
    result = database.sql(statement, role=database.ADMIN, database=DATABASE, check=False)
    if result.returncode:
        stages = [line.strip() for line in result.stdout.splitlines()
                  if line.strip().startswith('INT0508_SEED_')]
        stage = stages[-1].removeprefix('INT0508_SEED_') if stages else 'UNKNOWN'
        raise RuntimeError('INTEGRATED_LAB_FIXTURE_SEED_' + stage)
    fixture = {
        'workspaceId': str(workspace_id),
        'userWorkspaceId': str(user_workspace_id),
        'templateId': str(template_id),
        'templateVersionId': str(version_id),
        'pollDeviceId': str(device_id),
        'pollDeviceSerial': serial,
        'pollOperationId': str(operation_id),
        'credentialGeneration': 1,
        'verifier': 'NONFUNCTIONAL_ZERO_DIGEST',
        'secretCiphertext': None,
        'encryptionKeyReference': None,
        'broker': 'NOT_CONFIGURED',
    }
    if noninitiator_user is not None:
        fixture['noninitiatorUserId'] = str(noninitiator_user)
    return fixture


def restrict_disposable_public_defaults(database):
    """Thu hồi default PUBLIC chỉ trong database disposable trước khi cấp role runtime.

    Param: database — container và DB do runner sở hữu.
    Side effects: đổi ACL database/schema/functions trong DB này; không chạm database dùng chung.
    """
    database.sql(
        f"REVOKE CONNECT, TEMPORARY ON DATABASE {DATABASE} FROM PUBLIC;\n"
        "REVOKE ALL ON SCHEMA public FROM PUBLIC;\n"
        "REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;",
        role=database.ADMIN, database=DATABASE,
    )


def _ownership_journal_path(run_id):
    """Trả về journal thuộc namespace integrated lab cho đúng UUID của lượt chạy."""
    return ROOT / 'ops/auth/ownership' / (str(run_id) + '.json')


def _retain_ownership_journal(run_id, custody):
    """Giữ lại identity container khi runner không chứng minh được cleanup an toàn.

    Param: run_id, custody — provenance UUID và ID container đã đọc từ Docker.
    Side effects: chỉ ghi journal trong ops/auth/ownership; không xóa tài nguyên chưa xác minh.
    """
    record = {
        'purpose': 'INT0508_INTEGRATED_LAB',
        'runId': str(run_id),
        'database': DATABASE,
        'containerId': custody.get('containerId'),
        'runLabel': RUN_LABEL,
        'runLabelValue': str(run_id),
        'backendPid': custody.get('backendPid'),
        'pickerChildPid': custody.get('pickerChildPid'),
        'pickerBrowserPid': custody.get('pickerBrowserPid'),
        'pickerRunDirectory': custody.get('pickerRunDirectory'),
        'pickerApiPort': custody.get('pickerApiPort'),
        'denialApiPort': custody.get('denialApiPort'),
        'pickerWebPort': PICKER_WEB_PORT,
        'state': 'CLEANUP_UNVERIFIED',
    }
    path = _ownership_journal_path(run_id)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(record, indent=2) + '\n', encoding='utf-8')


def _remove_owned_container(database, identity, run_id):
    """Xóa container sau khi kiểm tra full ID, nhãn, image, network, ports và user.

    Param: database, identity, run_id — handle và ownership do context manager giữ.
    Errors: RuntimeError nếu metadata sai hoặc container còn tồn tại sau lệnh rm.
    Side effects: chỉ xóa container khớp toàn bộ identity của lượt disposable hiện tại.
    """
    metadata = database.docker(
        'inspect', identity, '--format',
        '{{.Id}}|{{index .Config.Labels "com.iot.database-purpose"}}|{{index .Config.Labels "'
        + RUN_LABEL + '"}}|{{.HostConfig.NetworkMode}}|{{json .HostConfig.PortBindings}}|{{.Config.User}}'
    ).stdout.strip().split('|')
    expected_image = database.docker('image', 'inspect', database.IMAGE, '--format', '{{.Id}}').stdout.strip()
    inspected_image = database.docker('inspect', identity, '--format', '{{.Image}}').stdout.strip()
    if (len(metadata) != 6 or metadata[0] != identity or metadata[1] != database.PURPOSE
            or metadata[2] != str(run_id) or metadata[3] != 'none'
            or metadata[4] not in ('{}', '') or metadata[5] != 'postgres'
            or inspected_image != expected_image):
        raise RuntimeError('INTEGRATED_LAB_CONTAINER_OWNERSHIP')
    database.docker('rm', '--force', '--volumes', identity)
    remaining = database.docker(
        'ps', '-a', '--no-trunc', '--filter', 'id=' + identity, '--format', '{{.ID}}', check=False
    )
    if remaining.returncode or remaining.stdout.strip():
        raise RuntimeError('INTEGRATED_LAB_CONTAINER_REMOVAL')


@contextmanager
def disposable_database(run_id, custody, cancel_requested=None):
    """Tạo PostgreSQL mới, network-isolated và có nhãn; không kết nối/reset DB dùng chung.

    Param: run_id, custody — provenance và trạng thái cleanup thuộc runner.
    Param: cancel_requested — predicate trusted của owner; None giữ behavior cũ, chỉ kiểm tra giữa các phase đã settle.
    Output: database handle chỉ trong vòng đời context manager.
    Errors: dừng nếu startup, ownership hoặc cleanup verification thất bại; giữ journal khi cần.
    Side effects: tạo/xóa đúng container dùng tmpfs và network=none.
    """
    database = launcher.lab

    def ensure_not_cancelled():
        """Dừng trước phase kế tiếp sau khi STOP/EOF settle, để finally giữ quyền cleanup."""
        if cancel_requested is not None and cancel_requested():
            raise RuntimeError('INTEGRATED_LAB_CANCELLED')
    startup = (f'initdb -D {database.DATA_DIRECTORY} -U {database.ADMIN} --auth-local=trust '
               f'--auth-host=reject --locale=C --encoding=UTF8 && exec postgres -D {database.DATA_DIRECTORY} '
               '-c listen_addresses=\'\' -c unix_socket_directories=/tmp')
    arguments = [
        'create', '--pull=never', '--name', CONTAINER_PREFIX + str(run_id),
        '--network', 'none', '--user', 'postgres',
        '--label', f'com.iot.database-purpose={database.PURPOSE}',
        '--label', f'{RUN_LABEL}={run_id}',
        '--tmpfs', '/var/lib/postgresql/data',
        '--entrypoint', '/bin/sh', database.IMAGE, '-c', startup,
    ]
    ao_session_id = os.environ.get('AO_SESSION_ID', '')
    if re.fullmatch(r'[A-Za-z0-9._-]{1,100}', ao_session_id):
        arguments[1:1] = ['--label', 'ao.session=' + ao_session_id]
    ensure_not_cancelled()
    try:
        identity = database.docker(*arguments).stdout.strip()
    except (AttributeError, OSError, RuntimeError, subprocess.SubprocessError):
        _retain_ownership_journal(run_id, custody)
        raise RuntimeError('INTEGRATED_LAB_CREATE_UNCONFIRMED') from None
    if not re.fullmatch(r'[0-9a-f]{64}', identity):
        _retain_ownership_journal(run_id, custody)
        raise RuntimeError('INTEGRATED_LAB_CREATE_UNCONFIRMED')
    custody['containerId'] = identity
    database.CONTAINER = identity
    try:
        # Sau create, full ID đã được ghim và mọi lỗi tiếp theo đi qua finally có kiểm ownership.
        ensure_not_cancelled()
        database.inspect_lab()
        ensure_not_cancelled()
        ownership = database.docker(
            'inspect', identity, '--format', '{{index .Config.Labels "' + RUN_LABEL + '"}}'
        ).stdout.strip()
        if ownership != str(run_id):
            raise RuntimeError('INTEGRATED_LAB_CONTAINER_OWNERSHIP')
        ensure_not_cancelled()
        database.docker('start', identity)
        deadline = time.monotonic() + 45
        while True:
            ensure_not_cancelled()
            ready = database.docker(
                'exec', identity, 'pg_isready', '-q', '-h', '/tmp', '-U', database.ADMIN,
                check=False).returncode
            ensure_not_cancelled()
            if not ready:
                break
            if time.monotonic() >= deadline:
                raise RuntimeError('INTEGRATED_LAB_DATABASE_START')
            time.sleep(0.5)
            ensure_not_cancelled()
        ensure_not_cancelled()
        database.bootstrap_database(DATABASE)
        ensure_not_cancelled()
        launcher.repository.platform.apply()
        ensure_not_cancelled()
        restrict_disposable_public_defaults(database)
        ensure_not_cancelled()
        yield database
    finally:
        if custody.get('safeToRemove') or not custody.get('runtimeTouched'):
            try:
                _remove_owned_container(database, identity, run_id)
            except (OSError, RuntimeError, subprocess.SubprocessError):
                _retain_ownership_journal(run_id, custody)
                raise RuntimeError('INTEGRATED_LAB_CLEANUP_UNVERIFIED; ownership journal retained') from None
            journal = _ownership_journal_path(run_id)
            if journal.exists():
                journal.unlink()
        else:
            _retain_ownership_journal(run_id, custody)
            raise RuntimeError('INTEGRATED_LAB_CLEANUP_UNVERIFIED; ownership journal retained')


def _close_bridge(server):
    """Đóng inspection bridge và yêu cầu xác nhận worker thread đã kết thúc."""
    if not launcher.close_bridge(server):
        raise RuntimeError('INTEGRATED_LAB_BRIDGE_CLEANUP')


def _revoke_integrated_role(run_id):
    """Thu hồi quyền của role chỉ sau xác nhận role marker thuộc lượt hiện tại.

    Param: run_id — UUID provenance của role lab.
    Output: true khi role đã biến mất.
    Errors: truyền lỗi DB cố định nếu DROP OWNED hoặc revoke thất bại.
    """
    if not launcher.repository.owns_probe(run_id):
        return False
    # Role cố định của lab; ownership marker phải khớp trước khi chạy lệnh SQL destructive.
    launcher.lab.sql('DROP OWNED BY ' + ROLE + ';', role=launcher.lab.ADMIN, database=DATABASE)
    launcher.revoke(run_id)
    return launcher.repository.owns_probe(run_id)


def integrated_build_environment(target_dir):
    """Dựng env Cargo có allowlist, không chuyển tiếp biến môi trường ambient.

    Param: target_dir — cache Cargo riêng của session, nằm ngoài checkout.
    Output: chỉ các path/config cần cho Rustup, Cargo, linker Windows và temp directory.
    """
    cargo_home = Path(os.environ.get('CARGO_HOME') or (Path.home() / '.cargo')).resolve()
    rustup_home = Path(os.environ.get('RUSTUP_HOME') or (Path.home() / '.rustup')).resolve()
    system_root = os.environ.get('SystemRoot', r'C:\Windows')
    temp_dir = tempfile.gettempdir()
    linker_bin = Path(r'C:\msys64\ucrt64\bin')
    path = os.pathsep.join(map(str, (
        cargo_home / 'bin', linker_bin, Path(system_root) / 'System32', Path(system_root),
    )))
    return {
        'SystemRoot': system_root,
        'CARGO_HOME': str(cargo_home),
        'RUSTUP_HOME': str(rustup_home),
        'CARGO_TARGET_DIR': str(target_dir),
        'CARGO_BUILD_JOBS': '1',
        'CARGO_NET_OFFLINE': 'true',
        'TEMP': temp_dir,
        'TMP': temp_dir,
        'PATH': path,
    }


def _device_detail_path_smoke_selected(phase):
    """Run path admission coverage only for the explicitly selected device phase."""
    return phase == 'device'


def _device_detail_path_test_payload(config, fixture_evidence):
    """Encode this run's narrow fixture and role credentials for the test's private stdin pipe."""
    return json.dumps({
        'databasePort': config['databasePort'],
        'databasePassword': config['databasePassword'],
        'signingKey': config['signingKey'],
        'runId': config['runId'],
        'adminEmail': fixture_evidence['adminEmail'],
        'fixturePassword': config['fixturePassword'],
        'workspaceId': fixture_evidence['workspaceId'],
        'deviceId': fixture_evidence['pollDeviceId'],
        'templateVersionId': fixture_evidence['templateVersionId'],
    }, separators=(',', ':')).encode('utf-8') + b'\n'


def _device_detail_path_smoke_succeeded(return_code, output):
    """Chỉ chấp nhận path smoke khi tiến trình thành công và stage pin là marker cuối cùng.

    Param: return_code — mã thoát từ cargo test, phải bằng không.
    Param: output — stdout/stderr đã ghép của test; thứ tự tên test không được xem là receipt.
    Output: True khi marker chính xác `VALID_PINNED_READ` đứng cuối chuỗi stage.
    """
    if return_code != 0:
        return False
    marker_prefix = b'DEVICE_DETAIL_PATH_STAGE_'
    final_marker = b'DEVICE_DETAIL_PATH_STAGE_VALID_PINNED_READ'
    marker_at = output.rfind(marker_prefix)
    if marker_at < 0 or not output.startswith(final_marker, marker_at):
        return False
    if marker_at and output[marker_at - 1] not in b' \t\r\n':
        return False
    marker_end = marker_at + len(final_marker)
    return marker_end == len(output) or output[marker_end] in b' \t\r\n'


def run_device_detail_path_smoke(target_dir, config, fixture_evidence):
    """Run the tracked HTTP path regression against this lab's bridge and seeded device.

    Credentials and the signing key travel only through this subprocess's stdin. Output is
    reduced to fixed markers so runner or database diagnostics cannot disclose fixture data.
    """
    environment = integrated_build_environment(target_dir)
    cargo = Path(environment['CARGO_HOME']) / 'bin' / 'cargo.exe'
    if not cargo.is_file():
        raise RuntimeError('DEVICE_DETAIL_PATH_HTTP_TEST_RUNNER')
    payload = _device_detail_path_test_payload(config, fixture_evidence)
    command = [
        str(cargo), 'test', '--locked', '--offline', '-p', 'iot-platform-backend',
        '--features', 'integrated-lab', '--test', 'http_device_detail_path',
        'device_detail_path_errors_preserve_auth_scope_precedence_and_valid_read',
        '--', '--ignored', '--exact', '--nocapture',
    ]
    try:
        result = subprocess.run(
            command,
            cwd=ROOT / 'backend',
            env=environment,
            input=payload,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=300,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise RuntimeError('DEVICE_DETAIL_PATH_HTTP_TEST_RUNNER') from None
    output = result.stdout + b'\n' + result.stderr
    if not _device_detail_path_smoke_succeeded(result.returncode, output):
        stages = (
            'TEST_STARTED', 'INPUT_READY', 'DB_CONNECTING', 'POOL_CONNECTED',
            'DATABASE_READY', 'SESSION_READY', 'AUTH_PRECEDENCE',
            'SCOPE_PRECEDENCE', 'MALFORMED_PATH', 'VALID_PINNED_READ',
        )
        last_stage = next(
            (stage for stage in reversed(stages)
             if f'DEVICE_DETAIL_PATH_STAGE_{stage}'.encode('ascii') in output),
            'NOT_STARTED',
        )
        print(f'INTEGRATED_LAB_DEVICE_DETAIL_PATH_FAILED_AT_{last_stage}', flush=True)
        raise RuntimeError('DEVICE_DETAIL_PATH_HTTP_TEST')
    return {'outcome': 'PASS', 'checks': 4}


def build_integrated_binary(target_dir):
    """Build feature opt-in bằng Cargo offline và env giới hạn, tách khỏi target IAM.

    Param: target_dir — Cargo cache disposable riêng cho runner.
    Output: binary auth-lab exact path đã kiểm tra.
    Errors: lỗi cố định nếu compiler, linker hoặc binary không đạt.
    Side effects: ghi build output chỉ vào target_dir.
    """
    environment = integrated_build_environment(target_dir)
    cargo_home = Path(environment['CARGO_HOME'])
    cargo = cargo_home / 'bin' / 'cargo.exe'
    if not cargo.is_file():
        raise RuntimeError('INTEGRATED_LAB_CARGO_TOOLCHAIN')
    result = subprocess.run(
        [str(cargo), 'build', '--bin', 'auth-lab', '--features', 'http-server,integrated-lab',
         '--locked', '--offline'],
        cwd=ROOT / 'backend', env=environment,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        timeout=300,
    )
    if result.returncode:
        raise RuntimeError('INTEGRATED_LAB_BACKEND_BUILD')
    binary = Path(target_dir) / 'x86_64-pc-windows-gnu/debug/auth-lab.exe'
    if not binary.is_file():
        raise RuntimeError('INTEGRATED_LAB_BACKEND_BINARY')
    return binary


def integrated_build_target():
    """Tạo hoặc lấy Cargo cache riêng theo session và checkout, ngoài source tree."""
    session_id = os.environ.get('AO_SESSION_ID', 'local')
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,100}', session_id):
        session_id = 'local'
    checkout_tag = hashlib.sha256(str(ROOT).encode('utf-8')).hexdigest()[:10]
    target = Path(tempfile.gettempdir()) / f'aims-int0508-{session_id}-{checkout_tag}'
    target.mkdir(parents=True, exist_ok=True)
    return target


def _fixture_http_json(opener, request, expected_status, stage):
    """Gọi HTTP loopback và chỉ trả JSON sau khi status khớp stage đã định.

    Param: opener, request — client không dùng proxy và request chỉ tới listener local.
    Param: expected_status, stage — mã và nhãn kiểm cố định do runner đặt.
    Output: object JSON; Errors: lỗi stage/status/body cố định, không chứa credential hoặc response thô.
    """
    try:
        with opener.open(request, timeout=15) as response:
            status = response.getcode()
            body = response.read(65_536)
    except urllib.error.HTTPError as error:
        status = error.code
        error.close()
        raise RuntimeError(f'{stage}_STATUS:{status}') from None
    except (urllib.error.URLError, OSError, TimeoutError):
        raise RuntimeError(stage + '_UNAVAILABLE') from None
    if status != expected_status:
        raise RuntimeError(f'{stage}_STATUS:{status}')
    try:
        value = json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise RuntimeError(stage + '_BODY') from None
    if not isinstance(value, dict):
        raise RuntimeError(stage + '_BODY')
    return value


def verify_fixture_http(backend_url, fixture_password, fixture, rule_draft=False):
    """Kiểm login, đọc immutable version và register pin qua HTTP dưới role PgPool thật.

    Param: backend_url — listener loopback trên port đã validate.
    Param: fixture_password, fixture — dữ liệu test chỉ giữ trong bộ nhớ của runner.
    Param: rule_draft — chỉ kiểm Rule draft và audit khi chạy probe riêng của Batch 2A.
    Output: status/version pin; không trả token, password hoặc response nhạy cảm.
    Errors: RuntimeError nếu login, detail 200 hoặc registration 201 không đạt.
    Side effects: tạo một thiết bị metadata trong DB disposable; container bị xóa khi đóng runner.
    """
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}), _LoopbackRedirectBlocker()
    )
    login_request = urllib.request.Request(
        backend_url + '/api/v1/auth/login',
        data=json.dumps({
            'email': fixture['adminEmail'],
            'password': fixture_password,
            'clientType': 'ANDROID',
        }).encode('utf-8'),
        headers={'Content-Type': 'application/json'},
        method='POST',
    )
    login = _fixture_http_json(opener, login_request, 200, 'INTEGRATED_LAB_HTTP_LOGIN')
    token = login.get('token')
    actor = login.get('me')
    if not isinstance(token, str) or not token or not isinstance(actor, dict):
        raise RuntimeError('INTEGRATED_LAB_HTTP_LOGIN_BODY')
    try:
        actor_id = str(UUID(actor['id']))
        workspace_id = str(UUID(fixture['workspaceId']))
        template_id = str(UUID(fixture['templateId']))
        version_id = str(UUID(fixture['templateVersionId']))
    except (KeyError, TypeError, ValueError):
        raise RuntimeError('INTEGRATED_LAB_HTTP_FIXTURE_ID') from None

    headers = {
        'Authorization': 'Bearer ' + token,
        'X-Workspace-Id': workspace_id,
    }
    if rule_draft:
        return verify_rule_draft_http(opener, backend_url, headers)
    detail_request = urllib.request.Request(
        f'{backend_url}/api/v1/templates/{template_id}/versions/{version_id}',
        headers=headers,
        method='GET',
    )
    _fixture_http_json(opener, detail_request, 200, 'INTEGRATED_LAB_HTTP_VERSION_DETAIL')

    registration_request = urllib.request.Request(
        backend_url + '/api/v1/devices',
        data=json.dumps({
            'serial': 'INT0508-VERIFY-' + uuid4().hex[:16],
            'name': 'INT-0508 verification device',
            'model': 'G1_TEST_MODEL',
            'templateVersionId': version_id,
            'ownerId': actor_id,
        }).encode('utf-8'),
        headers={**headers, 'Content-Type': 'application/json'},
        method='POST',
    )
    registration = _fixture_http_json(
        opener, registration_request, 201, 'INTEGRATED_LAB_HTTP_PINNED_REGISTRATION'
    )
    if registration.get('templateVersionId') != version_id:
        raise RuntimeError('INTEGRATED_LAB_HTTP_PINNED_REGISTRATION_PIN')
    return {'versionDetailStatus': 200, 'pinnedRegistrationStatus': 201}


def verify_rule_draft_http(opener, backend_url, headers):
    """Kiểm create, CAS và audit Rule qua router chung dưới role runtime của launcher.

    Param: opener — HTTP client giới hạn ở listener loopback.
    Param: backend_url — URL loopback của backend disposable.
    Param: headers — scope workspace và bearer của Admin đã đăng nhập.
    Output: status tổng hợp không có token hoặc dữ liệu draft.
    Side effects: ghi draft và audit vào database do launcher sở hữu.
    """
    collection = backend_url + '/api/v1/rules'
    write_headers = {**headers, 'Content-Type': 'application/json'}
    definition = {
        'name': 'Integrated Rule Draft', 'schemaVersion': 1, 'trigger': {'type': 'MANUAL'},
        'conditions': {'op': 'AND', 'children': []},
        'actions': [{'id': str(uuid4()), 'type': 'NOTIFY', 'message': '{{rule.name}} ready'}],
        'policy': {'priority': 'NORMAL', 'cooldownSeconds': 60, 'onFailure': 'STOP',
                   'executionDeadlineSeconds': 900},
    }
    created = _fixture_http_json(opener, urllib.request.Request(
        collection, data=json.dumps(definition).encode(), headers=write_headers, method='POST',
    ), 201, 'INTEGRATED_LAB_HTTP_RULE_CREATE')
    rule_id = str(UUID(created['id']))
    if (created['workspaceId'] != headers['X-Workspace-Id'] or created['status'] != 'DRAFT'
            or created['revision'] != 1 or created['publishedVersionId'] is not None
            or created['activeVersionId'] is not None):
        raise RuntimeError('INTEGRATED_LAB_HTTP_RULE_CREATE_BODY')
    draft_url = f'{collection}/{rule_id}/draft'
    patch = urllib.request.Request(
        draft_url, data=b'{"name":"Integrated Rule CAS winner"}',
        headers={**write_headers, 'If-Match': '"1"'}, method='PATCH',
    )
    updated = _fixture_http_json(opener, patch, 200, 'INTEGRATED_LAB_HTTP_RULE_PATCH')
    stale_status, stale = _denial_http_json(opener, patch, 'INTEGRATED_LAB_HTTP_RULE_STALE')
    draft = _fixture_http_json(opener, urllib.request.Request(draft_url, headers=headers),
                               200, 'INTEGRATED_LAB_HTTP_RULE_READBACK')
    if (stale_status != 412 or stale.get('error', {}).get('code') != 'VERSION_CONFLICT'
            or updated['revision'] != 2 or draft['revision'] != 2
            or draft['name'] != 'Integrated Rule CAS winner'):
        raise RuntimeError('INTEGRATED_LAB_HTTP_RULE_CAS')
    published = _fixture_http_json(opener, urllib.request.Request(
        f'{collection}/{rule_id}/publish', data=b'{"activate":false}',
        headers={**write_headers, 'If-Match': '"2"'}, method='POST',
    ), 200, 'INTEGRATED_LAB_HTTP_RULE_PUBLISH')
    if (published['revision'] != 3 or published['draftRevision'] != 2
            or published['status'] != 'DISABLED' or not published['publishedVersionId']
            or published['activeVersionId'] is not None):
        raise RuntimeError('INTEGRATED_LAB_HTTP_RULE_PUBLISH_BODY')
    audit_query = urlencode({'resourceType': 'RULE', 'resourceId': rule_id})
    audit = _fixture_http_json(opener, urllib.request.Request(
        f'{backend_url}/api/v1/audit-logs?{audit_query}', headers=headers,
    ), 200, 'INTEGRATED_LAB_HTTP_RULE_AUDIT')
    if [(row['action'], row['entryPoint'], row['revisionAfter']) for row in audit['items']] != [
        ('RULE_PUBLISHED', 'POST /api/v1/rules/{id}/publish', 3),
        ('RULE_DRAFT_CHANGED', 'PATCH /api/v1/rules/{id}/draft', 2),
        ('RULE_DRAFT_CREATED', 'POST /api/v1/rules', 1),
    ]:
        raise RuntimeError('INTEGRATED_LAB_HTTP_RULE_AUDIT_BODY')
    return {'ruleCreateStatus': 201, 'rulePatchStatus': 200, 'ruleStaleStatus': 412,
            'rulePublishStatus': 200, 'ruleAuditStatus': 200}


def _denial_http_json(opener, request, stage):
    """Đọc JSON loopback có giới hạn và chuẩn hóa lỗi đọc body để caller vẫn dọn snapshot.

    Param: opener — HTTP client bỏ proxy dùng riêng cho loopback lab.
    Param: request — route và payload HTTP tổng hợp cần gửi.
    Param: stage — nhãn chẩn đoán cố định do caller chọn.
    Output: status HTTP và JSON đã parse, chỉ giữ trong bộ nhớ.
    Errors: RuntimeError cố định cho status, body hoặc lỗi transport, không chứa dữ liệu response.
    """
    body = b''
    try:
        with opener.open(request, timeout=15) as response:
            status = response.getcode()
            body = response.read(65_537)
    except urllib.error.HTTPError as error:
        status = error.code
        # Lỗi đọc phát sinh bên trong nhánh HTTPError nên cần chuẩn hóa tại đây trước khi caller snapshot.
        try:
            body = error.read(65_537)
        except (OSError, TimeoutError):
            raise RuntimeError(stage + '_UNAVAILABLE') from None
        finally:
            error.close()
    except (urllib.error.URLError, OSError, TimeoutError):
        raise RuntimeError(stage + '_UNAVAILABLE') from None
    if len(body) > 65_536:
        raise RuntimeError(stage + '_BODY_LIMIT')
    try:
        value = json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise RuntimeError(stage + '_BODY') from None
    if not isinstance(value, dict):
        raise RuntimeError(stage + '_BODY')
    return status, value


def _validated_denial_error(status, value, expected_status, expected_code, stage):
    """Kiểm tra error envelope công khai chính xác, bỏ qua duy nhất correlationId.

    Param: status, value — một HTTP response đã được giới hạn.
    Param: expected_status, expected_code — hợp đồng từ chối API cố định.
    Param: stage — nhãn cố định dùng khi báo lỗi đã lọc.
    Output: chữ ký status/code/message/details để so sánh.
    Errors: RuntimeError nếu response khác envelope đã định nghĩa.
    """
    if status != expected_status or not isinstance(value, dict):
        raise RuntimeError(stage + '_SHAPE')
    error = value.get('error')
    if (set(value) != {'error'} or not isinstance(error, dict)
            or set(error) != {'code', 'message', 'details', 'correlationId'}
            or error.get('code') != expected_code
            or not isinstance(error.get('message'), str)
            or error.get('details') != {}):
        raise RuntimeError(stage + '_SHAPE')
    try:
        UUID(error['correlationId'])
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(stage + '_SHAPE') from None
    return status, error['code'], error['message'], json.dumps(
        error['details'], sort_keys=True, separators=(',', ':')
    )


def _denial_error_signature(status, value, stage):
    """Chuẩn hóa bằng chứng 404 chung, bỏ qua UUID correlation thay đổi theo request."""
    return _validated_denial_error(status, value, 404, 'RESOURCE_NOT_FOUND', stage)


def _validate_forbidden_response(status, value, stage):
    """Kiểm tra envelope 403 chính xác cho quyền USER đọc danh sách template."""
    return _validated_denial_error(status, value, 403, 'FORBIDDEN', stage)


def _assert_denial_matches_unknown(foreign, unknown, stage):
    """Yêu cầu tham chiếu ngoại workspace và không tồn tại có cùng dạng 404.

    Param: foreign, unknown — status/object của cùng route đã xác thực.
    Param: stage — nhãn phase cố định.
    Output: True nếu hai response không phân biệt được từ phía client.
    Errors: RuntimeError nếu response không chung hoặc khác nhau.
    """
    foreign_signature = _denial_error_signature(*foreign, stage + '_FOREIGN')
    unknown_signature = _denial_error_signature(*unknown, stage + '_UNKNOWN')
    if foreign_signature != unknown_signature:
        raise RuntimeError(stage + '_SHAPE_MISMATCH')
    return True


def _denial_request(opener, backend_url, method, path, token, workspace_id, stage):
    """Gửi request đã xác thực tới backend loopback cố định của runner.

    Param: method, path — route GET cố định, UUID tổng hợp đã được parse.
    Param: token, workspace_id — session actor tổng hợp và membership được chọn.
    Output: status/object có giới hạn; credential và response chỉ ở RAM.
    Errors: RuntimeError cố định, không chứa nội dung request/response.
    """
    request = urllib.request.Request(
        backend_url + path,
        headers={
            'Authorization': 'Bearer ' + token,
            'X-Workspace-Id': str(UUID(str(workspace_id))),
        },
        method=method,
    )
    return _denial_http_json(opener, request, stage)


def _denial_login(opener, backend_url, email, password, expected_user_id, stage):
    """Đăng nhập actor tổng hợp đã seed và đối chiếu session với UUID dự kiến.

    Param: email, password, expected_user_id — giá trị seed riêng của lượt, chỉ ở RAM.
    Param: stage — nhãn actor cố định, không phải chuỗi định danh.
    Output: bearer token cho request loopback kế tiếp.
    Errors: nhãn stage cố định, không có credential hay body response.
    """
    request = urllib.request.Request(
        backend_url + '/api/v1/auth/login',
        data=json.dumps({
            'email': email,
            'password': password,
            'clientType': 'ANDROID',
        }).encode('utf-8'),
        headers={'Content-Type': 'application/json'},
        method='POST',
    )
    status, value = _denial_http_json(opener, request, stage + '_LOGIN')
    if status != 200:
        raise RuntimeError(stage + '_LOGIN_STATUS:' + str(status))
    token = value.get('token')
    actor = value.get('me')
    try:
        actor_id = str(UUID(actor['id']))
    except (KeyError, TypeError, ValueError):
        raise RuntimeError(stage + '_LOGIN_BODY') from None
    if not isinstance(token, str) or not token or actor_id != str(UUID(str(expected_user_id))):
        raise RuntimeError(stage + '_LOGIN_IDENTITY')
    return token


def _validate_denial_recovery(status, value, expected_items, stage):
    """Kiểm tra recovery page metadata chính xác và row fixture nếu được yêu cầu.

    Param: status, value — một recovery response đã được giới hạn.
    Param: expected_items — 0 cho workspace ngoại, 1 cho control initiator.
    Param: stage — nhãn cố định dùng trong lỗi đã lọc.
    Output: True khi page và device tổng hợp đúng identity.
    Errors: RuntimeError nếu field, cursor hoặc số row không khớp.
    """
    if (status != 200 or not isinstance(value, dict)
            or set(value) != {'items', 'nextCursor'}
            or value.get('nextCursor') is not None
            or not isinstance(value.get('items'), list)
            or len(value['items']) != expected_items):
        raise RuntimeError(stage + '_SHAPE')
    return True


def _validate_denial_pending_poll(status, value, fixture, stage):
    """Yêu cầu projection PENDING đúng allowlist và không có field secret.

    Param: status, value — một poll response đã được giới hạn.
    Param: fixture — operation/device của lượt, chỉ giữ trong RAM.
    Param: stage — nhãn cố định dùng trong lỗi đã lọc.
    Output: True sau khi kiểm tra wrapper/projection/state chính xác.
    Errors: RuntimeError nếu response mở rộng hoặc không khớp.
    """
    operation_fields = {
        'kind', 'operationId', 'deviceId', 'deliveryMode', 'status',
        'deliveryStatus', 'secretAvailable', 'escrowExpiresAt', 'claimedAt',
        'errorCode', 'retryCount',
    }
    operation = value.get('operation') if isinstance(value, dict) else None
    if (status != 200 or not isinstance(value, dict)
            or set(value) != {'kind', 'operation'}
            or value.get('kind') != 'STATUS' or not isinstance(operation, dict)
            or set(operation) != operation_fields
            or operation.get('kind') != 'CREDENTIAL'
            or operation.get('operationId') != fixture['pollOperationId']
            or operation.get('deviceId') != fixture['pollDeviceId']
            or operation.get('deliveryMode') != 'USB_ONE_TIME'
            or operation.get('status') != 'PENDING'
            or operation.get('deliveryStatus') != 'PENDING'
            or operation.get('secretAvailable') is not False
            or operation.get('claimedAt') is not None
            or operation.get('errorCode') is not None
            or not isinstance(operation.get('escrowExpiresAt'), str)
            or type(operation.get('retryCount')) is not int):
        raise RuntimeError(stage + '_SHAPE')
    return True


def verify_denial_http(backend_url, fixture_password, fixture):
    """Kiểm tra denial của actor tổng hợp theo contract trên HTTP disposable.

    Param: backend_url — listener IPv4 loopback cố định do runner sở hữu.
    Param: fixture_password, fixture — giá trị tổng hợp chỉ giữ trong RAM.
    Output: receipt status/code/boolean cố định, không có actor/resource ID.
    Errors: RuntimeError stage cố định; không gọi route ghi hoặc credential.
    """
    if backend_url != 'http://127.0.0.1:3000':
        raise ValueError('Denial smoke backend origin is fixed to IPv4 loopback port 3000')
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}), _LoopbackRedirectBlocker()
    )
    admin_a = _denial_login(
        opener, backend_url, fixture['adminEmail'], fixture_password,
        fixture['adminUserId'], 'DENIAL_INITIATOR',
    )
    admin_b = _denial_login(
        opener, backend_url, fixture['bAdminEmail'], fixture_password,
        fixture['bAdminUserId'], 'DENIAL_B_ADMIN',
    )
    admin_a_noninitiator = _denial_login(
        opener, backend_url, fixture['noninitiatorEmail'], fixture_password,
        fixture['noninitiatorUserId'], 'DENIAL_A_NONINITIATOR',
    )
    workspace_a = str(UUID(fixture['workspaceId']))
    workspace_b = str(UUID(fixture['userWorkspaceId']))
    template_id = str(UUID(fixture['templateId']))
    version_id = str(UUID(fixture['templateVersionId']))
    operation_id = str(UUID(fixture['pollOperationId']))
    unknown_template_id = str(uuid4())
    unknown_version_id = str(uuid4())
    unknown_b_operation_id = str(uuid4())
    unknown_a_operation_id = str(uuid4())

    user_b_templates = _denial_request(
        opener, backend_url, 'GET', '/api/v1/templates?limit=1', admin_a,
        workspace_b, 'DENIAL_B_USER_TEMPLATES',
    )
    _validate_forbidden_response(
        user_b_templates[0], user_b_templates[1],
        'INTEGRATED_LAB_DENIAL_B_USER_TEMPLATES',
    )
    admin_b_templates = _denial_request(
        opener, backend_url, 'GET', '/api/v1/templates?limit=1', admin_b,
        workspace_b, 'DENIAL_B_ADMIN_TEMPLATES',
    )
    if admin_b_templates[0] != 200:
        raise RuntimeError('INTEGRATED_LAB_DENIAL_B_ADMIN_TEMPLATES')

    initiator_template_path = f'/api/v1/templates/{template_id}'
    initiator_version_path = f'{initiator_template_path}/versions/{version_id}'
    initiator_template = _denial_request(
        opener, backend_url, 'GET', initiator_template_path, admin_a,
        workspace_a, 'DENIAL_A_TEMPLATE_CONTROL',
    )
    initiator_version = _denial_request(
        opener, backend_url, 'GET', initiator_version_path, admin_a,
        workspace_a, 'DENIAL_A_VERSION_CONTROL',
    )
    if (initiator_template[0] != 200
            or str(initiator_template[1].get('id')) != template_id
            or initiator_version[0] != 200
            or str(initiator_version[1].get('id')) != version_id
            or str(initiator_version[1].get('templateId')) != template_id):
        raise RuntimeError('INTEGRATED_LAB_DENIAL_A_VERSION_CONTROL')

    initiator_serial = _denial_request(
        opener, backend_url, 'GET',
        '/api/v1/devices?' + urlencode({'serial': fixture['pollDeviceSerial']}),
        admin_a, workspace_a, 'DENIAL_A_SERIAL_CONTROL',
    )
    _validate_denial_recovery(initiator_serial[0], initiator_serial[1], 1,
                              'INTEGRATED_LAB_DENIAL_A_SERIAL_CONTROL')
    initiator_device = initiator_serial[1]['items'][0]
    if (not isinstance(initiator_device, dict)
            or str(initiator_device.get('id')) != str(UUID(fixture['pollDeviceId']))
            or str(initiator_device.get('workspaceId')) != workspace_a
            or str(initiator_device.get('ownerId')) != str(UUID(fixture['adminUserId']))
            or initiator_device.get('serial') != fixture['pollDeviceSerial']
            or str(initiator_device.get('templateVersionId')) != version_id
            or initiator_device.get('lifecycle') != 'REGISTERED'
            or initiator_device.get('connectivity') != 'UNKNOWN'
            or initiator_device.get('credentialStatus') != 'PROVISIONING'
            or any(field in initiator_device for field in (
                'credential', 'verifier', 'secret', 'secretCiphertext',
                'encryptionKeyReference', 'escrowCiphertext',
            ))):
        raise RuntimeError('INTEGRATED_LAB_DENIAL_A_SERIAL_IDENTITY')

    foreign_template = _denial_request(
        opener, backend_url, 'GET', initiator_template_path, admin_b,
        workspace_b, 'DENIAL_FOREIGN_TEMPLATE',
    )
    unknown_template = _denial_request(
        opener, backend_url, 'GET', f'/api/v1/templates/{unknown_template_id}', admin_b,
        workspace_b, 'DENIAL_UNKNOWN_TEMPLATE',
    )
    template_matches = _assert_denial_matches_unknown(
        foreign_template, unknown_template, 'INTEGRATED_LAB_DENIAL_TEMPLATE'
    )

    foreign_version = _denial_request(
        opener, backend_url, 'GET', initiator_version_path, admin_b,
        workspace_b, 'DENIAL_FOREIGN_VERSION',
    )
    unknown_version = _denial_request(
        opener, backend_url, 'GET',
        f'/api/v1/templates/{unknown_template_id}/versions/{unknown_version_id}',
        admin_b, workspace_b, 'DENIAL_UNKNOWN_VERSION',
    )
    version_matches = _assert_denial_matches_unknown(
        foreign_version, unknown_version, 'INTEGRATED_LAB_DENIAL_VERSION'
    )

    serial_query = urlencode({'serial': fixture['pollDeviceSerial']})
    foreign_serial = _denial_request(
        opener, backend_url, 'GET', '/api/v1/devices?' + serial_query, admin_b,
        workspace_b, 'DENIAL_FOREIGN_SERIAL',
    )
    _validate_denial_recovery(foreign_serial[0], foreign_serial[1], 0,
                              'INTEGRATED_LAB_DENIAL_FOREIGN_SERIAL')

    poll_path = '/api/v1/provisioning-operations/' + operation_id
    initiator_poll = _denial_request(
        opener, backend_url, 'GET', poll_path, admin_a,
        workspace_a, 'DENIAL_A_POLL_CONTROL',
    )
    _validate_denial_pending_poll(
        initiator_poll[0], initiator_poll[1], fixture,
        'INTEGRATED_LAB_DENIAL_A_POLL_CONTROL',
    )

    foreign_poll = _denial_request(
        opener, backend_url, 'GET', poll_path, admin_b,
        workspace_b, 'DENIAL_FOREIGN_POLL',
    )
    unknown_b_poll = _denial_request(
        opener, backend_url, 'GET',
        '/api/v1/provisioning-operations/' + unknown_b_operation_id, admin_b,
        workspace_b, 'DENIAL_UNKNOWN_B_POLL',
    )
    foreign_poll_matches = _assert_denial_matches_unknown(
        foreign_poll, unknown_b_poll, 'INTEGRATED_LAB_DENIAL_FOREIGN_POLL'
    )

    noninitiator_version = _denial_request(
        opener, backend_url, 'GET', initiator_version_path, admin_a_noninitiator,
        workspace_a, 'DENIAL_A_NONINITIATOR_VERSION',
    )
    if (noninitiator_version[0] != 200
            or str(noninitiator_version[1].get('id')) != version_id):
        raise RuntimeError('INTEGRATED_LAB_DENIAL_A_NONINITIATOR_VERSION')
    noninitiator_poll = _denial_request(
        opener, backend_url, 'GET', poll_path, admin_a_noninitiator,
        workspace_a, 'DENIAL_A_NONINITIATOR_POLL',
    )
    unknown_a_poll = _denial_request(
        opener, backend_url, 'GET',
        '/api/v1/provisioning-operations/' + unknown_a_operation_id,
        admin_a_noninitiator, workspace_a, 'DENIAL_UNKNOWN_A_POLL',
    )
    noninitiator_poll_matches = _assert_denial_matches_unknown(
        noninitiator_poll, unknown_a_poll, 'INTEGRATED_LAB_DENIAL_NONINITIATOR_POLL'
    )
    return {
        'initiatorLoginStatus': 200,
        'bAdminLoginStatus': 200,
        'noninitiatorLoginStatus': 200,
        'bUserTemplatesStatus': 403,
        'bUserTemplatesCode': 'FORBIDDEN',
        'bAdminTemplatesStatus': 200,
        'initiatorTemplateStatus': 200,
        'initiatorVersionStatus': 200,
        'initiatorSerialStatus': 200,
        'initiatorSerialExact': True,
        'foreignTemplateStatus': 404,
        'foreignTemplateCode': 'RESOURCE_NOT_FOUND',
        'foreignTemplateUnknownParity': template_matches,
        'foreignVersionStatus': 404,
        'foreignVersionCode': 'RESOURCE_NOT_FOUND',
        'foreignVersionUnknownParity': version_matches,
        'foreignSerialStatus': 200,
        'foreignSerialItemsEmpty': True,
        'foreignSerialNextCursorNull': True,
        'initiatorPollStatus': 200,
        'initiatorPollPending': True,
        'foreignPollStatus': 404,
        'foreignPollCode': 'RESOURCE_NOT_FOUND',
        'foreignPollUnknownParity': foreign_poll_matches,
        'noninitiatorVersionStatus': 200,
        'noninitiatorPollStatus': 404,
        'noninitiatorPollCode': 'RESOURCE_NOT_FOUND',
        'noninitiatorPollUnknownParity': noninitiator_poll_matches,
    }


DENIAL_HTTP_RECEIPT_FIELDS = frozenset({
    'initiatorLoginStatus', 'bAdminLoginStatus', 'noninitiatorLoginStatus',
    'bUserTemplatesStatus', 'bUserTemplatesCode', 'bAdminTemplatesStatus',
    'initiatorTemplateStatus', 'initiatorVersionStatus',
    'initiatorSerialStatus', 'initiatorSerialExact',
    'foreignTemplateStatus', 'foreignTemplateCode', 'foreignTemplateUnknownParity',
    'foreignVersionStatus', 'foreignVersionCode', 'foreignVersionUnknownParity',
    'foreignSerialStatus', 'foreignSerialItemsEmpty', 'foreignSerialNextCursorNull',
    'initiatorPollStatus', 'initiatorPollPending',
    'foreignPollStatus', 'foreignPollCode', 'foreignPollUnknownParity',
    'noninitiatorVersionStatus', 'noninitiatorPollStatus', 'noninitiatorPollCode',
    'noninitiatorPollUnknownParity',
})


def validate_denial_http_receipt(receipt):
    """Giới hạn receipt công khai theo allowlist trước khi runner in kết quả.

    Param: receipt — assertion API trong RAM, không phải dữ liệu HTTP thô.
    Output: True nếu status/code/boolean khớp allowlist chính xác.
    Errors: ValueError nếu thiếu, sai hoặc có field ngoài allowlist.
    """
    if not isinstance(receipt, dict) or set(receipt) != DENIAL_HTTP_RECEIPT_FIELDS:
        raise ValueError('Invalid denial HTTP receipt shape')
    expected_statuses = {
        'initiatorLoginStatus': 200, 'bAdminLoginStatus': 200,
        'noninitiatorLoginStatus': 200, 'bUserTemplatesStatus': 403,
        'bAdminTemplatesStatus': 200, 'initiatorTemplateStatus': 200,
        'initiatorVersionStatus': 200, 'initiatorSerialStatus': 200,
        'foreignTemplateStatus': 404,
        'foreignVersionStatus': 404, 'foreignSerialStatus': 200,
        'initiatorPollStatus': 200, 'foreignPollStatus': 404,
        'noninitiatorVersionStatus': 200, 'noninitiatorPollStatus': 404,
    }
    if any(type(receipt[field]) is not int or receipt[field] != expected
           for field, expected in expected_statuses.items()):
        raise ValueError('Invalid denial HTTP receipt status')
    expected_codes = {
        'bUserTemplatesCode': 'FORBIDDEN',
        'foreignTemplateCode': 'RESOURCE_NOT_FOUND',
        'foreignVersionCode': 'RESOURCE_NOT_FOUND',
        'foreignPollCode': 'RESOURCE_NOT_FOUND',
        'noninitiatorPollCode': 'RESOURCE_NOT_FOUND',
    }
    if any(receipt[field] != expected for field, expected in expected_codes.items()):
        raise ValueError('Invalid denial HTTP receipt code')
    boolean_fields = DENIAL_HTTP_RECEIPT_FIELDS - expected_statuses.keys() - expected_codes.keys()
    if any(type(receipt[field]) is not bool or not receipt[field]
           for field in boolean_fields):
        raise ValueError('Invalid denial HTTP receipt assertion')
    return True


def _fixture_seed_failure_marker(error):
    """Giữ marker seed cố định hoặc phân loại lỗi không phản chiếu exception thô."""
    if isinstance(error, RuntimeError):
        marker = str(error)
        if re.fullmatch(r'INTEGRATED_LAB_FIXTURE_[A-Z0-9_]+', marker):
            return marker
    if isinstance(error, (ValueError, KeyError, TypeError)):
        return 'INTEGRATED_LAB_FIXTURE_SEED_INPUT'
    if isinstance(error, (OSError, subprocess.SubprocessError)):
        return 'INTEGRATED_LAB_FIXTURE_SEED_RUNTIME'
    return 'INTEGRATED_LAB_FIXTURE_SEED_INTERNAL'


def _template_acceptance_failure_marker(error):
    """Chuyển marker smoke đã allowlist sang prefix runner, không lộ response hoặc lỗi thô."""
    if isinstance(error, RuntimeError):
        marker = str(error)
        if marker.startswith('WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_'):
            if marker in DEVICE_RACE_PROJECTION_MARKERS:
                return 'INTEGRATED_LAB_' + marker
            return 'INTEGRATED_LAB_WRITE_ACCEPTANCE_INTERNAL'
        if re.fullmatch(r'WRITE_ACCEPTANCE_[A-Z0-9_]+', marker):
            return 'INTEGRATED_LAB_' + marker
    if isinstance(error, (ValueError, KeyError, TypeError)):
        return 'INTEGRATED_LAB_WRITE_ACCEPTANCE_SHAPE'
    if isinstance(error, (OSError, subprocess.SubprocessError)):
        return 'INTEGRATED_LAB_WRITE_ACCEPTANCE_TRANSPORT'
    return 'INTEGRATED_LAB_WRITE_ACCEPTANCE_INTERNAL'


def _parse_template_publish_diagnostic(stderr):
    """Chỉ nhận stage và SQLSTATE/class allowlist; không phản chiếu stderr thô.

    Input
    Param: stderr — chuỗi giới hạn đọc từ pipe của child sau khi backend đã dừng.
    Output: marker stage tĩnh, có thể kèm SQLSTATE/class CAPABILITY_INSERT, hoặc None.
    """
    if type(stderr) is not str:
        return None
    if len(stderr.encode('utf-8')) > MAX_TEMPLATE_PUBLISH_DIAGNOSTIC_CHARS:
        return None
    lines = stderr.splitlines()
    if len(lines) != 1 or not lines[0].startswith(TEMPLATE_PUBLISH_DIAGNOSTIC_PREFIX):
        return None
    payload = lines[0][len(TEMPLATE_PUBLISH_DIAGNOSTIC_PREFIX):]
    if payload in TEMPLATE_PUBLISH_DIAGNOSTIC_STAGES:
        return payload
    match = re.fullmatch(
        r'CAPABILITY_INSERT\|SQLSTATE=([A-Z0-9]{5}|UNKNOWN)\|CLASS=([A-Z0-9]{2}|UNKNOWN)',
        payload,
    )
    if match is None:
        return None
    sqlstate, sqlstate_class = match.groups()
    if sqlstate == 'UNKNOWN':
        return payload if sqlstate_class == 'UNKNOWN' else None
    if TEMPLATE_PUBLISH_DIAGNOSTIC_SQLSTATE_CLASSES.get(sqlstate) != sqlstate_class:
        return None
    return payload


def ensure_picker_ports_available(api_port):
    """Từ chối listener loopback có sẵn trước khi tạo DB hoặc seed fixture.

    Param: api_port — cổng backend cố định mà Vite proxy sử dụng.
    Errors: RuntimeError nếu port bận hoặc trạng thái loopback không thể xác minh.
    """
    ports = (
        (api_port, PICKER_API_PROBE_ADDRESSES),
        (PICKER_WEB_PORT, PICKER_WEB_PROBE_ADDRESSES),
    )
    # Preflight không thay thế bind thực tế của backend hoặc Vite sau race.
    for port, addresses in ports:
        for family, host in addresses:
            if family == socket.AF_INET6 and not socket.has_ipv6:
                continue
            _bind_picker_port(
                port, family, host,
                'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
                'INTEGRATED_LAB_PICKER_PORT_PREFLIGHT',
            )


def _picker_port_failure(stage, family, port, numeric_errno):
    """Tạo marker chẩn đoán chỉ gồm stage, family, port và errno dạng số.

    Param: stage — mã lỗi cố định do runner chọn.
    Param: family — hằng address family IPv4 hoặc IPv6.
    Param: port — cổng loopback đang được kiểm tra.
    Param: numeric_errno — mã lỗi số; giá trị khác int thành -1.
    Output: RuntimeError không chứa host, thông điệp OS hoặc dữ liệu môi trường.
    """
    family_name = {
        socket.AF_INET: 'AF_INET',
        socket.AF_INET6: 'AF_INET6',
    }.get(family, 'UNKNOWN')
    if type(numeric_errno) is not int:
        numeric_errno = -1
    return RuntimeError(
        f'{stage}:family={family_name},port={port},errno={numeric_errno}'
    )


def _picker_os_error_number(error):
    """Chọn mã lỗi số mà không đưa chuỗi hệ thống vào marker.

    Param: error — OSError từ bind hoặc close của socket.
    Output: winerror, errno hoặc -1 nếu hệ điều hành không cung cấp mã số.
    """
    windows_number = getattr(error, 'winerror', None)
    if type(windows_number) is int:
        return windows_number
    error_number = getattr(error, 'errno', None)
    return error_number if type(error_number) is int else -1


def _bind_picker_port(port, family, host, occupied_error, unknown_error):
    """Thử bind loopback độc quyền rồi đóng socket để xác minh khả năng bind.

    Param: port, family, host — địa chỉ loopback lấy từ bind contract đã cố định.
    Param: occupied_error — marker nếu bind gặp địa chỉ đã được sử dụng.
    Param: unknown_error — marker nếu socket hoặc kết quả bind không xác định.
    Errors: RuntimeError chỉ gồm marker stage, family, port và errno dạng số.
    Side effects: bind rồi đóng một socket loopback tạm.
    """
    probe = None
    failure = None
    operation = 'socket'
    try:
        probe = socket.socket(family, socket.SOCK_STREAM)
        if os.name == 'nt':
            exclusive_option = getattr(socket, 'SO_EXCLUSIVEADDRUSE', None)
            if type(exclusive_option) is not int:
                failure = _picker_port_failure(
                    unknown_error, family, port, -1
                )
            else:
                operation = 'exclusive'
                probe.setsockopt(socket.SOL_SOCKET, exclusive_option, 1)
        if failure is None:
            operation = 'bind'
            probe.bind((host, port))
    except OSError as error:
        error_number = _picker_os_error_number(error)
        error_codes = {
            getattr(error, 'errno', None),
            getattr(error, 'winerror', None),
        }
        stage = (
            occupied_error
            if operation == 'bind' and error_codes & PICKER_ADDRESS_IN_USE_CODES
            else unknown_error
        )
        failure = _picker_port_failure(
            stage, family, port, error_number
        )
    finally:
        if probe is not None:
            try:
                probe.close()
            except OSError as error:
                error_number = _picker_os_error_number(error)
                failure = _picker_port_failure(
                    unknown_error, family, port, error_number
                )
    if failure is not None:
        raise failure from None


def _create_picker_run_directory(run_id):
    """Tạo thư mục tạm do run sở hữu cho Playwright, Vite cache và marker khôi phục.

    Param: run_id — UUID của fixture, dùng để sở hữu duy nhất thư mục tạm.
    Output: temp root và run directory vừa được tạo với quyền riêng.
    Errors: RuntimeError nếu thư mục đã tồn tại hoặc không thể ghi marker.
    Side effects: tạo run directory rỗng, không ghi password vào filesystem.
    """
    temp_root = Path(tempfile.gettempdir()).resolve()
    run_directory = temp_root / f'aims-auth-picker-{run_id}'
    created = False
    try:
        run_directory.mkdir(mode=0o700)
        created = True
        with (run_directory / PICKER_OWNER_MARKER).open('x', encoding='ascii') as marker:
            marker.write(str(run_id))
    except OSError:
        if created and run_directory.is_dir() and not run_directory.is_symlink():
            try:
                (run_directory / PICKER_OWNER_MARKER).unlink(missing_ok=True)
                run_directory.rmdir()
            except OSError:
                pass
        raise RuntimeError('INTEGRATED_LAB_PICKER_TEMP_CREATE') from None
    return temp_root, run_directory


def _remove_picker_run_directory(temp_root, run_directory, run_id, child_was_started):
    """Xóa đúng run directory sau khi child, Chrome, Vite và port được xác minh.

    Param: temp_root — root tạm đã resolve trước khi tạo run directory.
    Param: run_directory — đường dẫn run-owned gửi cho helper qua stdin.
    Param: run_id — UUID phải khớp owner marker trước khi xóa.
    Param: child_was_started — yêu cầu marker nếu helper đã được spawn.
    Errors: RuntimeError nếu root, symlink, marker hoặc hậu kiểm không khớp.
    Side effects: chỉ xóa cây temp đã xác minh của lượt chạy hiện tại.
    """
    root = temp_root.resolve(strict=True)
    candidate = run_directory.resolve(strict=True)
    if (candidate.parent != root or candidate.name != f'aims-auth-picker-{run_id}'
            or run_directory.is_symlink()):
        raise RuntimeError('INTEGRATED_LAB_PICKER_TEMP_OWNERSHIP')
    marker = candidate / PICKER_OWNER_MARKER
    if marker.is_file() and not marker.is_symlink():
        if marker.read_text(encoding='ascii') != str(run_id):
            raise RuntimeError('INTEGRATED_LAB_PICKER_TEMP_OWNERSHIP')
    elif child_was_started or any(candidate.iterdir()):
        raise RuntimeError('INTEGRATED_LAB_PICKER_TEMP_OWNERSHIP')
    shutil.rmtree(candidate)
    if candidate.exists():
        raise RuntimeError('INTEGRATED_LAB_PICKER_TEMP_CLEANUP')


def _ensure_picker_port_closed(port, addresses, cleanup_error):
    """Dùng exclusive rebind làm bằng chứng port có thể bind sau cleanup.

    Param: port — port loopback thuộc invocation hiện tại.
    Param: addresses — address family và loopback host theo bind contract.
    Param: cleanup_error — marker fail-closed nếu bind không chứng minh được trạng thái.
    Errors: RuntimeError nếu bind không xác nhận được port đã được giải phóng.
    """
    for family, host in addresses:
        if family == socket.AF_INET6 and not socket.has_ipv6:
            continue
        _bind_picker_port(
            port, family, host, cleanup_error, cleanup_error,
        )


def ensure_picker_web_port_closed():
    """Xác nhận port Vite 5173 đã đóng sau khi helper sở hữu nó thoát.

    Errors: RuntimeError nếu listener vẫn mở hoặc kết quả probe không xác định.
    """
    _ensure_picker_port_closed(
        PICKER_WEB_PORT,
        PICKER_WEB_PROBE_ADDRESSES,
        'INTEGRATED_LAB_PICKER_WEB_PORT_CLEANUP_UNVERIFIED',
    )


def ensure_picker_api_port_closed(api_port):
    """Xác nhận port API backend đã đóng trước khi cleanup được báo PASS.

    Param: api_port — port backend loopback của invocation hiện tại.
    Errors: RuntimeError nếu listener vẫn mở hoặc kết quả probe không xác định.
    """
    _ensure_picker_port_closed(
        api_port,
        PICKER_API_PROBE_ADDRESSES,
        'INTEGRATED_LAB_PICKER_API_PORT_CLEANUP_UNVERIFIED',
    )


def ensure_denial_port_available(api_port):
    """Check the exact IPv4 loopback bind contract before disposable seeding.

    Param: api_port — fixed backend port selected by the denial-smoke invocation.
    Errors: RuntimeError with family, port, and numeric error only.
    """
    _bind_picker_port(
        api_port, socket.AF_INET, '127.0.0.1',
        'INTEGRATED_LAB_DENIAL_PORT_OCCUPIED',
        'INTEGRATED_LAB_DENIAL_PORT_PREFLIGHT',
    )


def ensure_denial_port_closed(api_port):
    """Require an exclusive IPv4 loopback rebind after the owned backend stops.

    Param: api_port — fixed backend port owned by this denial-smoke invocation.
    Errors: RuntimeError if release cannot be proven by the exclusive bind.
    """
    _ensure_picker_port_closed(
        api_port,
        PICKER_API_PROBE_ADDRESSES,
        'INTEGRATED_LAB_DENIAL_PORT_CLEANUP_UNVERIFIED',
    )


def _parse_picker_output(output, expected_mode='picker'):
    """Đọc event sở hữu browser và kết quả có giới hạn, không in chẩn đoán thô.

    Param: output — stdout giao thức có giới hạn; không ghi byte thô hay exception.
    Param: expected_mode — picker cũ hoặc workbench theo CLI đã chọn.
    Output: PID browser, kết quả trong allowlist và trạng thái cleanup.
    Errors: giao thức sai giữ trạng thái cleanup chưa xác minh để khôi phục.
    """
    parsed = {'browserPid': None, 'result': None, 'cleanupVerified': False}
    if not isinstance(output, bytes) or not 0 < len(output) <= PICKER_MAX_OUTPUT_BYTES:
        return parsed
    if not output.endswith(b'\n') or b'\r' in output:
        return parsed
    lines = output[:-1].split(b'\n')
    if not 1 <= len(lines) <= 2 or any(not line for line in lines):
        return parsed
    try:
        values = [json.loads(line.decode('utf-8')) for line in lines]
    except (UnicodeDecodeError, json.JSONDecodeError):
        return parsed

    result_index = 0
    browser_pid = None
    first = values[0]
    if isinstance(first, dict) and first.get('event') == 'BROWSER_STARTED':
        if set(first) != {'event', 'browserPid'}:
            return parsed
        browser_pid = first['browserPid']
        if type(browser_pid) is not int or browser_pid <= 0:
            return parsed
        parsed['browserPid'] = browser_pid
        if len(values) != 2:
            return parsed
        result_index = 1

    result = values[result_index]
    fields = {
        'event', 'outcome', 'loginStatus', 'meStatus', 'workspacesStatus',
        'pickerMs', 'browserPid', 'cleanup',
    }
    if expected_mode == 'workbench':
        fields = fields | {'mode', 'workbenchMs', 'stages', 'failedStage'}
    if not isinstance(result, dict) or set(result) != fields or result['event'] != 'RESULT':
        return parsed
    if expected_mode == 'workbench' and result['mode'] != 'workbench':
        return parsed
    if result['browserPid'] != browser_pid:
        return parsed
    if result['cleanup'] not in ('VERIFIED', 'UNCERTAIN'):
        return parsed
    if expected_mode == 'picker':
        if result['outcome'] not in ('PICKER_READY', 'PICKER_FAILED', 'PICKER_CLEANUP_UNVERIFIED'):
            return parsed
    else:
        if result['outcome'] not in (
                'WORKBENCH_READY', 'WORKBENCH_FAILED', 'WORKBENCH_CLEANUP_UNVERIFIED'):
            return parsed
        stages = result['stages']
        stage_fields = {
            'templateProbeStatus', 'deviceProbeStatus', 'templatesTabVisible',
            'devicesTabVisible', 'draftPostStatus', 'draftReadbackStatus',
            'typedDefaultMatch', 'versionHistoryStatus', 'versionDetailStatus',
            'snapshotIntegrityVerified', 'publishedPinVisible',
            'activeOwnerLoaded', 'pinnedVersionLoaded', 'registrationStatus',
            'registrationPinMatches', 'registrationOwnerMatches',
            'registrationStatesMatch', 'pollStatus', 'pollPending',
            'nextSetupControlsVisible', 'pollSecretFieldsAbsent', 'issueDisabled',
            'claimUnavailable', 'issueCallCount', 'claimCallCount', 'switchedToUser',
            'userTabsAbsent', 'workspaceDataAbsent',
        }
        if not isinstance(stages, dict) or set(stages) != stage_fields:
            return parsed
        status_fields = {
            'templateProbeStatus', 'deviceProbeStatus', 'draftPostStatus',
            'draftReadbackStatus', 'versionHistoryStatus', 'versionDetailStatus',
            'registrationStatus', 'pollStatus',
        }
        if any(value is not None and (type(value) is not int or not 100 <= value <= 599)
               for value in (stages[field] for field in status_fields)):
            return parsed
        count_fields = {'issueCallCount', 'claimCallCount'}
        if any(type(stages[field]) is not int or stages[field] < 0 for field in count_fields):
            return parsed
        boolean_fields = stage_fields - status_fields - count_fields
        if any(type(stages[field]) is not bool for field in boolean_fields):
            return parsed
        workbench_ms = result['workbenchMs']
        if type(workbench_ms) is not int or not 0 <= workbench_ms <= PICKER_CHILD_TIMEOUT_SECONDS * 1000:
            return parsed
        allowed_failure_stages = {
            'AUTH_PICKER', 'WORKSPACE_A', 'RUNTIME_PROBES', 'TEMPLATES_TAB', 'DRAFT_CREATE',
            'DRAFT_READBACK', 'VERSION_HISTORY', 'VERSION_DETAIL', 'DEVICE_TAB',
            'DEVICE_DEPENDENCIES', 'DEVICE_REGISTER', 'DEVICE_STATES', 'ISSUE_CLAIM_ATTEMPT',
            'POLL_METADATA', 'WORKSPACE_B_USER', 'WORKSPACE_B_SCOPE',
        }
        if result['failedStage'] is not None and result['failedStage'] not in allowed_failure_stages:
            return parsed
    for field in ('loginStatus', 'meStatus', 'workspacesStatus'):
        value = result[field]
        if value is not None and (type(value) is not int or not 100 <= value <= 599):
            return parsed
    picker_ms = result['pickerMs']
    if picker_ms is not None and (
            type(picker_ms) is not int or not 0 <= picker_ms <= PICKER_CHILD_TIMEOUT_SECONDS * 1000):
        return parsed
    if result['outcome'] == 'PICKER_READY':
        if (result['cleanup'] != 'VERIFIED' or browser_pid is None
                or any(result[field] != 200 for field in (
                    'loginStatus', 'meStatus', 'workspacesStatus'))
                or picker_ms is None or picker_ms > 10_000):
            return parsed
    if result['outcome'] == 'WORKBENCH_READY':
        if (expected_mode != 'workbench' or result['cleanup'] != 'VERIFIED'
                or browser_pid is None
                or any(result[field] != 200 for field in (
                    'loginStatus', 'meStatus', 'workspacesStatus'))
                or result['pickerMs'] is None or result['pickerMs'] > 10_000
                or result['failedStage'] is not None
                or any(result['stages'][field] != expected for field, expected in (
                    ('templateProbeStatus', 200), ('deviceProbeStatus', 200),
                    ('templatesTabVisible', True), ('devicesTabVisible', True),
                    ('draftPostStatus', 201), ('draftReadbackStatus', 200),
                    ('typedDefaultMatch', True), ('versionHistoryStatus', 200),
                    ('versionDetailStatus', 200), ('snapshotIntegrityVerified', True),
                    ('publishedPinVisible', True), ('activeOwnerLoaded', True),
                    ('pinnedVersionLoaded', True), ('registrationStatus', 201),
                    ('registrationPinMatches', True), ('registrationOwnerMatches', True),
                    ('registrationStatesMatch', True), ('nextSetupControlsVisible', True),
                    ('pollStatus', 200),
                    ('pollPending', True), ('pollSecretFieldsAbsent', True),
                    ('issueDisabled', True), ('claimUnavailable', True),
                    ('issueCallCount', 0), ('claimCallCount', 0),
                    ('switchedToUser', True), ('userTabsAbsent', True),
                    ('workspaceDataAbsent', True),
                ))):
            return parsed
    if result['outcome'] == 'PICKER_CLEANUP_UNVERIFIED' and result['cleanup'] != 'UNCERTAIN':
        return parsed
    if result['outcome'] == 'WORKBENCH_CLEANUP_UNVERIFIED' and result['cleanup'] != 'UNCERTAIN':
        return parsed
    if result['cleanup'] == 'UNCERTAIN' and result['outcome'] != 'PICKER_CLEANUP_UNVERIFIED':
        if result['outcome'] != 'WORKBENCH_CLEANUP_UNVERIFIED':
            return parsed
    parsed['result'] = result
    parsed['cleanupVerified'] = result['cleanup'] == 'VERIFIED'
    return parsed


def _stop_picker_helper(process):
    """Dừng đúng process tree helper đã spawn và chờ terminal có giới hạn.

    Param: process — Popen handle do runner sở hữu, không nhận PID bên ngoài.
    Errors: RuntimeError nếu taskkill trên Windows hoặc thời gian chờ không xác nhận dừng.
    Side effects: phương án dự phòng chỉ dừng helper đã sở hữu và các tiến trình con.
    """
    if process.poll() is None:
        if os.name == 'nt':
            result = subprocess.run(
                ['taskkill.exe', '/PID', str(process.pid), '/T', '/F'],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=PICKER_CLEANUP_TIMEOUT_SECONDS, check=False,
            )
            if result.returncode != 0 and process.poll() is None:
                raise RuntimeError('INTEGRATED_LAB_PICKER_CHILD_STOP')
        else:
            process.terminate()
        try:
            process.wait(timeout=PICKER_CLEANUP_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            if os.name == 'nt':
                raise RuntimeError('INTEGRATED_LAB_PICKER_CHILD_STOP') from None
            process.kill()
            process.wait(timeout=PICKER_CLEANUP_TIMEOUT_SECONDS)
    if process.poll() is None:
        raise RuntimeError('INTEGRATED_LAB_PICKER_CHILD_STOP')


def resolve_picker_node():
    """Tìm executable Node theo PATH trước khi tạo build hoặc DB disposable.

    Output: đường dẫn tuyệt đối dùng với môi trường child đã giới hạn.
    Errors: RuntimeError nếu Node chưa sẵn sàng cho helper chạy một lần.
    """
    node_executable = shutil.which('node')
    if node_executable is None:
        raise RuntimeError('INTEGRATED_LAB_PICKER_NODE_MISSING')
    return str(Path(node_executable).resolve())


def run_picker_smoke(run_id, email, password, custody, node_executable):
    """Giữ hợp đồng picker cũ và tái sử dụng owner cleanup browser chung.

    Param: run_id, email, password, custody, node_executable — cùng fixture và owner process đã xác thực.
    Output: kết quả picker allowlist, không chứa credential hoặc identity response.
    """
    return run_integrated_browser_smoke(
        run_id, email, password, custody, node_executable, 'picker'
    )


def run_workbench_smoke(run_id, email, password, custody, node_executable, fixture_refs):
    """Chạy matrix Workbench một lần bằng fixture UUID/serial của DB disposable hiện tại.

    Param: run_id, email, password, custody, node_executable — fixture synthetic và owner process.
    Param: fixture_refs — UUID/serial allowlist, không gồm token, cookie hoặc body API.
    Output: status và boolean đã lọc cho từng stage Workbench.
    Errors: mã lỗi stage cố định nếu thao tác UI hoặc readback không đạt.
    Side effects: tiếp tục dùng cùng browser child, thư mục tạm và teardown của picker.
    """
    return run_integrated_browser_smoke(
        run_id, email, password, custody, node_executable, 'workbench', fixture_refs
    )


def run_integrated_browser_smoke(
        run_id, email, password, custody, node_executable, mode, fixture_refs=None):
    """Chạy helper picker một lần qua stdin riêng và giữ tài nguyên nếu cleanup chưa rõ.

    Param: run_id, email, password, custody, node_executable — fixture synthetic và owner process đã kiểm tra.
    Param: mode — chế độ picker hoặc workbench đã được CLI chọn loại trừ nhau.
    Param: fixture_refs — UUID/serial allowlist chỉ cần cho Workbench.
    Output: status/timing và boolean đã lọc; không chứa payload, token, cookie hay email.
    Errors: mã lỗi cố định nếu helper, timeout, stage hoặc cleanup chưa được xác minh.
    Side effects: chạy một helper; không ghi credential vào argv, env hoặc file.
    """
    temp_root, run_directory = _create_picker_run_directory(run_id)
    custody.update({
        'pickerCleanupSafe': False,
        'pickerRunDirectory': str(run_directory),
        'pickerChildPid': None,
        'pickerBrowserPid': None,
    })
    process = None
    child_was_started = False
    communicate_completed = False
    output = b''
    primary_error = None

    try:
        environment = {
            'SystemRoot': r'C:\Windows',
            'HOMEDRIVE': 'C:',
            'TEMP': str(run_directory),
            'TMP': str(run_directory),
            'NODE_ENV': 'development',
        }

        helper = ROOT / 'web/e2e/auth_lab_picker.mjs'
        process = subprocess.Popen(
            [node_executable, str(helper)], cwd=ROOT / 'web', env=environment,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0),
        )
        child_was_started = True
        custody['pickerChildPid'] = process.pid
        frame_payload = {
            'runId': str(run_id),
            'email': email,
            'password': password,
            'runDirectory': str(run_directory),
        }
        if mode == 'workbench':
            expected_keys = {
                'workspaceAId', 'workspaceBId', 'templateId', 'templateVersionId',
                'pollDeviceId', 'pollDeviceSerial', 'pollOperationId', 'ownerUserId',
                'registrationSerial',
            }
            if not isinstance(fixture_refs, dict) or set(fixture_refs) != expected_keys:
                raise RuntimeError('INTEGRATED_LAB_WORKBENCH_FIXTURE')
            uuid_fields = expected_keys - {'pollDeviceSerial', 'registrationSerial'}
            try:
                for field in uuid_fields:
                    if str(UUID(str(fixture_refs[field]))) != fixture_refs[field]:
                        raise ValueError
            except (TypeError, ValueError):
                raise RuntimeError('INTEGRATED_LAB_WORKBENCH_FIXTURE') from None
            if (fixture_refs['workspaceAId'] == fixture_refs['workspaceBId']
                    or fixture_refs['registrationSerial'] != 'INT0508-WB-' + run_id.hex[:16]
                    or fixture_refs['pollDeviceSerial'] != 'INT0508-POLL-' + run_id.hex[:16]):
                raise RuntimeError('INTEGRATED_LAB_WORKBENCH_FIXTURE')
            frame_payload.update(fixture_refs)
            frame_payload['mode'] = 'workbench'
        elif mode != 'picker':
            raise RuntimeError('INTEGRATED_LAB_BROWSER_MODE')
        frame = json.dumps(frame_payload, separators=(',', ':')).encode('utf-8') + b'\n'
        try:
            output, _ = process.communicate(frame, timeout=PICKER_CHILD_TIMEOUT_SECONDS)
            communicate_completed = True
        except subprocess.TimeoutExpired as error:
            output = error.output or b''
            timeout_marker = (
                'INTEGRATED_LAB_PICKER_TIMEOUT'
                if mode == 'picker' else 'INTEGRATED_LAB_WORKBENCH_TIMEOUT'
            )
            primary_error = RuntimeError(timeout_marker)
    except KeyboardInterrupt:
        primary_error = KeyboardInterrupt()
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError, TypeError):
        failure_marker = (
            'INTEGRATED_LAB_PICKER_FAILED'
            if mode == 'picker' else 'INTEGRATED_LAB_WORKBENCH_FAILED'
        )
        primary_error = RuntimeError(failure_marker)
    finally:
        process_stopped = process is None
        if process is not None:
            try:
                if process.poll() is None:
                    _stop_picker_helper(process)
                process_stopped = process.poll() is not None
                if process_stopped and not communicate_completed:
                    output, _ = process.communicate(timeout=PICKER_CLEANUP_TIMEOUT_SECONDS)
                    communicate_completed = True
            except (OSError, RuntimeError, subprocess.SubprocessError):
                process_stopped = process.poll() is not None
        helper_result = _parse_picker_output(output, mode)
        if helper_result['browserPid'] is not None:
            custody['pickerBrowserPid'] = helper_result['browserPid']
        helper_cleanup_verified = process is None or (
            process_stopped and helper_result['cleanupVerified']
        )
        try:
            ensure_picker_web_port_closed()
            web_port_closed = True
        except RuntimeError:
            web_port_closed = False
        cleanup_safe = process_stopped and helper_cleanup_verified and web_port_closed
        if cleanup_safe:
            try:
                _remove_picker_run_directory(
                    temp_root, run_directory, run_id, child_was_started
                )
            except (OSError, RuntimeError):
                cleanup_safe = False
        custody['pickerCleanupSafe'] = cleanup_safe
        if cleanup_safe:
            custody['pickerRunDirectory'] = None

    if not custody['pickerCleanupSafe']:
        cleanup_marker = (
            'INTEGRATED_LAB_PICKER_CLEANUP_UNVERIFIED'
            if mode == 'picker' else 'INTEGRATED_LAB_WORKBENCH_CLEANUP_UNVERIFIED'
        )
        raise RuntimeError(cleanup_marker) from None
    if primary_error is not None:
        if isinstance(primary_error, KeyboardInterrupt):
            raise primary_error
        raise primary_error from None
    result = helper_result['result']
    expected_outcome = 'PICKER_READY' if mode == 'picker' else 'WORKBENCH_READY'
    if result is not None and mode == 'workbench' and result.get('outcome') == 'WORKBENCH_FAILED':
        stage = result.get('failedStage')
        if stage:
            raise RuntimeError('INTEGRATED_LAB_WORKBENCH_STAGE:' + stage)
    if (result is None or process is None or process.returncode != 0
            or result['outcome'] != expected_outcome):
        marker = 'INTEGRATED_LAB_PICKER_FAILED' if mode == 'picker' else 'INTEGRATED_LAB_WORKBENCH_FAILED'
        raise RuntimeError(marker)
    if mode == 'picker':
        public_result = {
            field: result[field] for field in (
                'outcome', 'loginStatus', 'meStatus', 'workspacesStatus', 'pickerMs'
            )
        }
        print('INTEGRATED_LAB_BROWSER_PICKER_PASS '
              + json.dumps(public_result, separators=(',', ':')), flush=True)
    else:
        public_result = {
            'outcome': result['outcome'],
            'loginStatus': result['loginStatus'],
            'meStatus': result['meStatus'],
            'workspacesStatus': result['workspacesStatus'],
            'pickerMs': result['pickerMs'],
            'workbenchMs': result['workbenchMs'],
            'stages': result['stages'],
        }
        print('INTEGRATED_LAB_BROWSER_WORKBENCH_PASS '
              + json.dumps(public_result, separators=(',', ':')), flush=True)
    return public_result


def run(verify=False, port=3000, picker_smoke=False, workbench_smoke=False,
        denial_smoke=False, write_acceptance_smoke=None, rule_draft_smoke=False):
    """Khởi chạy router opt-in trên DB disposable và ACL runtime đã readback.

    Param: verify — bật probe HTTP detail/register sau khi seed; server vẫn chờ browser QA.
    Param: port — port loopback đã kiểm tra, mặc định tương thích Vite proxy.
    Param: picker_smoke — chỉ chạy picker Chrome một lần bằng fixture synthetic khi được opt-in.
    Param: workbench_smoke — chạy một lượt Workbench đầy đủ bằng đúng browser và fixture của run.
    Param: denial_smoke — kiểm tra authorization denial API và ACL runtime bằng fixture tổng hợp.
    Param: write_acceptance_smoke — phase HTTP server-only đã chọn: `template` hoặc `device`.
    Param: rule_draft_smoke — chạy create, CAS và audit Rule trên launcher rồi dọn fixture.
    Output: 0 sau Ctrl+C và cleanup xác minh; exit backend bất ngờ trả lỗi sau cleanup.
    Errors: lỗi cố định nếu build, ACL, attestation, HTTP probe hoặc cleanup thất bại.
    Diagnostics: template publish chỉ phát nhãn stage cố định sau khi child backend dừng.
    Side effects: tạo fixture chỉ trong container tạm, không khởi chạy browser, broker hoặc hardware.
    """
    if not 1024 <= port <= 65535:
        raise ValueError('Invalid integrated lab port')
    if write_acceptance_smoke not in (None, 'template', 'device'):
        raise ValueError('Unsupported integrated write acceptance phase')
    acceptance_smoke = write_acceptance_smoke is not None
    if sum((picker_smoke, workbench_smoke, denial_smoke, acceptance_smoke, rule_draft_smoke)) > 1:
        raise ValueError('Integrated smoke modes are mutually exclusive')
    browser_smoke = picker_smoke or workbench_smoke
    bounded_smoke = browser_smoke or denial_smoke or acceptance_smoke or rule_draft_smoke
    if browser_smoke and (not verify or port != 3000):
        raise ValueError('Integrated browser smoke requires verified mode on the Vite proxy port')
    if denial_smoke and (not verify or port != 3000):
        raise ValueError('Integrated denial smoke requires verified mode on port 3000')
    if acceptance_smoke and (not verify or port != 3000):
        raise ValueError('Integrated write acceptance requires verified mode on port 3000')
    browser_node_executable = None
    if browser_smoke:
        ensure_picker_ports_available(port)
        browser_node_executable = resolve_picker_node()
        fixture_password = 'Aa1' + secrets.token_hex(16)
    elif denial_smoke or acceptance_smoke or rule_draft_smoke:
        ensure_denial_port_available(port)
        fixture_password = 'Aa1' + secrets.token_hex(16)
    else:
        fixture_password = getpass.getpass('Integrated Auth Lab fixture password: ')
    launcher.validate_fixture_password(fixture_password)

    run_id = uuid4()
    user_ids = [uuid4() for _ in range(5)]
    emails = [f'integrated-{run_id}-{index}@example.invalid' for index in range(5)]
    custody = {
        'runtimeTouched': False,
        'safeToRemove': False,
        'pickerCleanupSafe': True,
        'pickerApiPort': port if browser_smoke else None,
        'denialApiPort': port if denial_smoke else None,
        'acceptanceApiPort': port if acceptance_smoke else None,
    }
    backend_exit_code = None
    verification_complete = False
    browser_smoke_complete = False
    denial_smoke_complete = False
    acceptance_smoke_complete = False
    acceptance_evidence = None
    template_publish_diagnostic = None
    with nullcontext(integrated_build_target()) as target_dir:
        print('INTEGRATED_LAB_STAGE_OFFLINE_BUILD', flush=True)
        binary = build_integrated_binary(target_dir)
        print('INTEGRATED_LAB_STAGE_DISPOSABLE_POSTGRES', flush=True)
        with disposable_database(run_id, custody) as database:
            backend = None
            server = None
            role_cleanup_safe = True
            bridge_cleanup_safe = True
            try:
                database.inspect_lab()
                count = database.sql(
                    "SELECT count(*) FROM migration_control.applied_migrations WHERE version LIKE 'platform-%';",
                    database=DATABASE,
                ).stdout.strip()
                if count != str(len(launcher.repository.platform.SOURCE_NAMES)):
                    raise RuntimeError('INTEGRATED_LAB_SCHEMA_INCOMPLETE')

                database_password = secrets.token_hex(32)
                custody['runtimeTouched'] = True
                print('INTEGRATED_LAB_STAGE_RUNTIME_ACL', flush=True)
                try:
                    launcher.provision(database_password, run_id)
                except (RuntimeError, OSError, subprocess.SubprocessError):
                    raise RuntimeError('INTEGRATED_LAB_BASE_IAM_PROVISION') from None
                print('INTEGRATED_LAB_STAGE_BASE_IAM_READY', flush=True)
                batch_one = batch_one_acl_available(database)
                try:
                    # Ledger đầy đủ đã kiểm. Thiếu routine 0038/0045 làm GRANT rollback cả overlay.
                    database.sql(integrated_grants_sql(batch_one, rule_realtime=True, rule_publication=True),
                                 role=database.ADMIN, database=DATABASE)
                except (RuntimeError, OSError, subprocess.SubprocessError):
                    raise RuntimeError('INTEGRATED_LAB_FEATURE_ACL_GRANT') from None
                print('INTEGRATED_LAB_STAGE_FEATURE_ACL_GRANTED', flush=True)
                acl_evidence = verify_effective_acl(database, batch_one, rule_realtime=True, rule_publication=True)
                if batch_one:
                    acl_evidence.update(verify_batch_one_projection(database, database_password))
                print('INTEGRATED_LAB_STAGE_ACL_ATTESTED', flush=True)

                server = launcher.bridge.InspectionServer(
                    ('127.0.0.1', 0), launcher.bridge.InspectionHandler
                )
                server.allowed_user = ROLE
                server.read_only = False
                threading.Thread(target=server.serve_forever, daemon=True).start()
                http_port = port

                config = {
                    'databasePort': server.server_address[1],
                    'databasePassword': database_password,
                    'signingKey': list(secrets.token_bytes(32)),
                    'httpPort': http_port,
                    'runId': str(run_id),
                    'userIds': list(map(str, user_ids)),
                    'emails': emails,
                    'fixturePassword': fixture_password,
                    'denialSmoke': denial_smoke,
                    'ruleRealtime': True,
                    'rulePublication': True,
                }
                print('INTEGRATED_LAB_STAGE_BACKEND_START', flush=True)
                role_attestation = {}
                denial_acl_attestation = {} if denial_smoke else None
                if denial_smoke:
                    backend = launcher.start_lab(
                        config, binary_path=binary, role_attestation=role_attestation,
                        denial_attestation=denial_acl_attestation,
                    )
                else:
                    backend = launcher.start_lab(
                        config, binary_path=binary, role_attestation=role_attestation,
                    )
                custody['backendPid'] = role_attestation.get('backendPid')
                print('INTEGRATED_LAB_STAGE_PRIVILEGED_FIXTURE_SEED', flush=True)
                try:
                    fixture_evidence = seed_published_fixture(
                        database, run_id, user_ids[0], denial_smoke,
                        user_ids[3] if denial_smoke else None,
                    )
                except (RuntimeError, ValueError, KeyError, TypeError, OSError,
                        subprocess.SubprocessError) as error:
                    raise RuntimeError(_fixture_seed_failure_marker(error)) from None
                print('INTEGRATED_LAB_STAGE_PRIVILEGED_FIXTURE_SEED_COMPLETE', flush=True)
                fixture_evidence['adminEmail'] = emails[0]
                if acceptance_smoke:
                    fixture_evidence['adminUserId'] = str(user_ids[0])
                    if write_acceptance_smoke == 'device':
                        fixture_evidence['deviceAcceptanceSerial'] = (
                            'INT0508-DEVICE-' + run_id.hex[:16]
                        )
                if denial_smoke:
                    fixture_evidence.update({
                        'adminUserId': str(user_ids[0]),
                        'bAdminEmail': emails[4],
                        'bAdminUserId': str(user_ids[4]),
                        'noninitiatorEmail': emails[3],
                    })
                if verify and denial_smoke:
                    http_evidence = verify_denial_http(
                        f'http://127.0.0.1:{http_port}', fixture_password, fixture_evidence
                    )
                    validate_denial_http_receipt(http_evidence)
                    verification_complete = True
                    denial_smoke_complete = True
                elif verify and acceptance_smoke:
                    opener = urllib.request.build_opener(
                        urllib.request.ProxyHandler({}), _LoopbackRedirectBlocker()
                    )
                    if write_acceptance_smoke == 'template':
                        from write_acceptance_smoke import run_template_acceptance_smoke

                        acceptance_runner = run_template_acceptance_smoke
                        acceptance_options = {}
                        acceptance_stage = 'TEMPLATE'
                    else:
                        from write_acceptance_smoke import run_device_acceptance_smoke

                        acceptance_runner = run_device_acceptance_smoke
                        acceptance_stage = 'DEVICE'

                        def create_device_opener():
                            """Tạo HTTP opener mới để các request race không dùng chung client."""
                            return urllib.request.build_opener(
                                urllib.request.ProxyHandler({}), _LoopbackRedirectBlocker()
                            )

                        acceptance_options = {'opener_factory': create_device_opener}
                    print(
                        f'INTEGRATED_LAB_STAGE_{acceptance_stage}_ACCEPTANCE_HTTP',
                        flush=True,
                    )
                    try:
                        acceptance_evidence = acceptance_runner(
                            database,
                            DATABASE,
                            f'http://127.0.0.1:{http_port}',
                            opener,
                            fixture_password,
                            fixture_evidence,
                            _denial_login,
                            _denial_http_json,
                            **acceptance_options,
                        )
                    except (RuntimeError, ValueError, KeyError, TypeError, OSError,
                            subprocess.SubprocessError) as error:
                        raise RuntimeError(_template_acceptance_failure_marker(error)) from None
                    if _device_detail_path_smoke_selected(write_acceptance_smoke):
                        print('INTEGRATED_LAB_STAGE_DEVICE_DETAIL_PATH_HTTP', flush=True)
                        try:
                            acceptance_evidence['deviceDetailPath'] = (
                                run_device_detail_path_smoke(
                                    target_dir, config, fixture_evidence,
                                )
                            )
                        except (RuntimeError, KeyError, TypeError, ValueError, OSError,
                                subprocess.SubprocessError):
                            raise RuntimeError('DEVICE_DETAIL_PATH_HTTP_TEST') from None
                    http_evidence = {'phase': write_acceptance_smoke}
                    verification_complete = True
                    acceptance_smoke_complete = True
                elif rule_draft_smoke:
                    http_evidence = verify_fixture_http(
                        f'http://127.0.0.1:{http_port}', fixture_password, fixture_evidence,
                        rule_draft=True,
                    )
                    verification_complete = True
                elif verify:
                    http_evidence = verify_fixture_http(
                        f'http://127.0.0.1:{http_port}', fixture_password, fixture_evidence
                    )
                    verification_complete = (
                        http_evidence.get('versionDetailStatus') == 200
                        and http_evidence.get('pinnedRegistrationStatus') == 201
                    )
                else:
                    http_evidence = {'browser': 'NOT_RUN'}
                    verification_complete = True
                browser_evidence = {'outcome': 'NOT_RUN'}
                if picker_smoke:
                    browser_evidence = run_picker_smoke(
                        run_id, emails[0], fixture_password, custody, browser_node_executable
                    )
                    browser_smoke_complete = True
                elif workbench_smoke:
                    workbench_fixture = {
                        'workspaceAId': fixture_evidence['workspaceId'],
                        'workspaceBId': fixture_evidence['userWorkspaceId'],
                        'templateId': fixture_evidence['templateId'],
                        'templateVersionId': fixture_evidence['templateVersionId'],
                        'pollDeviceId': fixture_evidence['pollDeviceId'],
                        'pollDeviceSerial': fixture_evidence['pollDeviceSerial'],
                        'pollOperationId': fixture_evidence['pollOperationId'],
                        'ownerUserId': str(user_ids[0]),
                        'registrationSerial': 'INT0508-WB-' + run_id.hex[:16],
                    }
                    browser_evidence = run_workbench_smoke(
                        run_id, emails[0], fixture_password, custody,
                        browser_node_executable, workbench_fixture,
                    )
                    browser_smoke_complete = True

                evidence = {
                    'roleAttestation': role_attestation,
                    'acl': acl_evidence,
                    'privilegedFixtureSeed': fixture_evidence,
                    'backendUrl': f'http://127.0.0.1:{http_port}',
                    'webLoginUrl': 'http://localhost:5173/login',
                    'adminEmail': emails[0],
                    'userEmail': emails[4],
                    'httpVerification': http_evidence,
                    'browser': browser_evidence['outcome'],
                    'pickerVerification': (
                        browser_evidence if picker_smoke else {'outcome': 'NOT_RUN'}
                    ),
                }
                if workbench_smoke:
                    evidence['workbenchVerification'] = browser_evidence
                if verify and not acceptance_smoke and not rule_draft_smoke:
                    if denial_smoke:
                        print('PASS INTEGRATED_LAB_DISPOSABLE_DATABASE ACL PgPool_ROLE_ATTESTATION '
                              'HTTP_DENIAL_MATRIX', flush=True)
                    else:
                        print('PASS INTEGRATED_LAB_DISPOSABLE_DATABASE ACL PgPool_ROLE_ATTESTATION '
                              'FIXTURE_SEED HTTP_VERSION_DETAIL_200 PINNED_REGISTRATION_201', flush=True)
                ready_evidence = evidence
                if acceptance_smoke:
                    ready_evidence = {'writeAcceptanceSmoke': acceptance_evidence}
                elif browser_smoke:
                    ready_evidence = {
                        'httpVerification': http_evidence,
                        'browser': browser_evidence['outcome'],
                    }
                    if picker_smoke:
                        ready_evidence['pickerVerification'] = browser_evidence
                    else:
                        ready_evidence['workbenchVerification'] = browser_evidence
                elif denial_smoke:
                    ready_evidence = {
                        'catalogAcl': acl_evidence,
                        'denialAcl': {
                            'excludedColumnSqlstate': denial_acl_attestation['excludedColumnSqlstate'],
                            'snapshotWriteSqlstate': denial_acl_attestation['snapshotWriteSqlstate'],
                            'rollbacksConfirmed': denial_acl_attestation['rollbacksConfirmed'],
                            'zeroRowControlsConfirmed': denial_acl_attestation['zeroRowControlsConfirmed'],
                        },
                        'denialVerification': http_evidence,
                    }
                # Không phát receipt PASS/READY trước khi teardown chứng minh hết runtime artifacts.
                if not acceptance_smoke and not rule_draft_smoke:
                    print('INTEGRATED_LAB_READY ' + json.dumps(ready_evidence, separators=(',', ':')), flush=True)
                if bounded_smoke:
                    backend_exit_code = backend.poll()
                else:
                    print('Sign in with the fixture password entered above; Ctrl+C stops and removes this lab.',
                          flush=True)
                    backend_exit_code = backend.wait()
            except KeyboardInterrupt:
                pass
            finally:
                backend_stopped = True
                if backend is not None:
                    if bounded_smoke and backend_exit_code is None and backend.poll() is not None:
                        backend_exit_code = backend.returncode
                    try:
                        launcher.stop_lab(backend)
                    except (OSError, subprocess.SubprocessError, RuntimeError):
                        backend_stopped = False
                    if backend_stopped and write_acceptance_smoke == 'template':
                        stderr_pipe = getattr(backend, 'stderr', None)
                        if stderr_pipe is not None:
                            try:
                                # Chỉ đọc pipe child đã dừng; không đưa stderr thô vào log hay artifact.
                                template_publish_diagnostic = _parse_template_publish_diagnostic(
                                    stderr_pipe.read(MAX_TEMPLATE_PUBLISH_DIAGNOSTIC_CHARS + 1)
                                )
                            except (OSError, UnicodeError, ValueError, TypeError):
                                template_publish_diagnostic = None
                            finally:
                                try:
                                    stderr_pipe.close()
                                except OSError:
                                    template_publish_diagnostic = None
                if server is not None:
                    try:
                        _close_bridge(server)
                    except (OSError, RuntimeError, subprocess.SubprocessError):
                        bridge_cleanup_safe = False
                api_port_cleanup_safe = True
                if browser_smoke:
                    try:
                        ensure_picker_api_port_closed(port)
                    except RuntimeError:
                        api_port_cleanup_safe = False
                elif denial_smoke or acceptance_smoke or rule_draft_smoke:
                    try:
                        ensure_denial_port_closed(port)
                    except RuntimeError:
                        api_port_cleanup_safe = False
                custody['apiPortCleanupSafe'] = api_port_cleanup_safe
                if custody['runtimeTouched']:
                    if backend_stopped and bridge_cleanup_safe and api_port_cleanup_safe:
                        try:
                            role_cleanup_safe = not _revoke_integrated_role(run_id)
                        except (OSError, RuntimeError, subprocess.SubprocessError, ValueError):
                            role_cleanup_safe = False
                    else:
                        role_cleanup_safe = False
                custody['safeToRemove'] = (
                    backend_stopped and bridge_cleanup_safe and api_port_cleanup_safe
                    and role_cleanup_safe and custody.get('pickerCleanupSafe', True)
                )
                if not custody['safeToRemove']:
                    raise RuntimeError('INTEGRATED_LAB_CLEANUP_UNVERIFIED')
                if template_publish_diagnostic is not None:
                    print(
                        'INTEGRATED_LAB_TEMPLATE_PUBLISH_DIAGNOSTIC='
                        + template_publish_diagnostic,
                        flush=True,
                    )
            if backend_exit_code is not None:
                raise RuntimeError('INTEGRATED_LAB_BACKEND_EXITED')
            if (verify or rule_draft_smoke) and not verification_complete:
                raise RuntimeError('INTEGRATED_LAB_VERIFY_INTERRUPTED')
    if browser_smoke and not browser_smoke_complete:
        raise RuntimeError('INTEGRATED_LAB_BROWSER_SMOKE_INTERRUPTED')
    if picker_smoke:
        print('PASS INTEGRATED_LAB_PICKER AND OWNED_CLEANUP_VERIFIED', flush=True)
    elif workbench_smoke:
        print('PASS INTEGRATED_LAB_WORKBENCH AND OWNED_CLEANUP_VERIFIED', flush=True)
    elif denial_smoke:
        if not denial_smoke_complete:
            raise RuntimeError('INTEGRATED_LAB_DENIAL_SMOKE_INTERRUPTED')
        print('PASS INTEGRATED_LAB_DENIAL_SMOKE AND OWNED_CLEANUP_VERIFIED', flush=True)
    elif acceptance_smoke:
        if not acceptance_smoke_complete or not custody.get('safeToRemove'):
            raise RuntimeError('INTEGRATED_LAB_WRITE_ACCEPTANCE_INTERRUPTED')
        # Context manager chỉ trở về sau khi role/process/bridge/port đã sạch và full container ID biến mất.
        cleanup_evidence = {
            'backendStopped': True,
            'runtimeRoleRevoked': True,
            'databaseBridgeClosed': True,
            'apiPortClosed': True,
            'containerAbsentByFullId': True,
        }
        print('INTEGRATED_LAB_WRITE_ACCEPTANCE ' + json.dumps({
            'runId': str(run_id),
            'result': acceptance_evidence,
            'cleanup': cleanup_evidence,
        }, separators=(',', ':')), flush=True)
        print(
            f'PASS INTEGRATED_LAB_WRITE_ACCEPTANCE_{write_acceptance_smoke.upper()} '
            'AND OWNED_CLEANUP_VERIFIED', flush=True,
        )
    elif rule_draft_smoke:
        print('PASS INTEGRATED_LAB_RULE_DRAFT ' + json.dumps(http_evidence, separators=(',', ':'))
              + ' AND OWNED_CLEANUP_VERIFIED', flush=True)
    return 0


def main(argv=None):
    """Đọc cờ chạy lab riêng; mọi lỗi chỉ in stage cố định, không lộ config/SQL.

    Param: argv — arguments test hoặc sys.argv của entrypoint.
    Output: exit code của lab.
    Errors: status 1 khi startup, HTTP kiểm hoặc cleanup xác minh thất bại.
    """
    parser = argparse.ArgumentParser(
        description='Run integrated Auth Lab using a disposable PostgreSQL container.'
    )
    parser.add_argument('--run', action='store_true', required=True)
    parser.add_argument('--verify', action='store_true')
    parser.add_argument('--rule-draft-smoke', action='store_true')
    parser.add_argument('--port', type=int, default=3000)
    args = parser.parse_args(argv)
    try:
        return run(args.verify, args.port, rule_draft_smoke=args.rule_draft_smoke)
    except (RuntimeError, ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        print('INTEGRATED_LAB_FAILED: no shared database reset; check retained ownership journal.',
              file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
