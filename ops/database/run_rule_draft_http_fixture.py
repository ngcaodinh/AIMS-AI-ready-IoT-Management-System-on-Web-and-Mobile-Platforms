"""Kiểm FEAT023 qua binary HTTP test và PostgreSQL disposable của phiên."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
from queue import Empty, Queue
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from time import monotonic, sleep
from uuid import uuid4

import verify_database as lab
import verify_platform as verifier

sys.path.insert(0, str(verifier.ROOT / "ops/auth"))
import run_local as launcher

FIXTURES = verifier.ROOT / "backend/tests/database"
DATABASE = verifier.DATABASE
AUDIT_COLUMNS = (
    "audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,resource_type,resource_id,"
    "correlation_id,occurred_at,reason_code,redacted_diff,client_type"
)
OUTBOX_COLUMNS = "outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at"
SNAPSHOT = """SELECT concat_ws('|',
    (SELECT md5(string_agg(to_jsonb(r)::text,',' ORDER BY rule_id)) FROM rules r),
    (SELECT md5(string_agg(to_jsonb(d)::text,',' ORDER BY rule_id)) FROM rule_drafts d),
    (SELECT md5(string_agg(to_jsonb(a)::text,',' ORDER BY rule_id,action_position)) FROM rule_draft_actions a),
    (SELECT md5(string_agg(to_jsonb(r)::text,',' ORDER BY rule_id,reference_path)) FROM rule_draft_references r),
    (SELECT count(*) FROM rule_executions),(SELECT count(*) FROM action_jobs),
    (SELECT count(*) FROM rule_runtime),(SELECT count(*) FROM schedule_occurrences),
    (SELECT count(*) FROM commands),(SELECT count(*) FROM events),(SELECT count(*) FROM notifications),
    (SELECT count(*) FROM audit_events),(SELECT count(*) FROM outbox_events));"""
ZERO_RUNTIME = """SELECT (SELECT count(*) FROM rule_executions)=0 AND (SELECT count(*) FROM action_jobs)=0
    AND (SELECT count(*) FROM rule_runtime)=0 AND (SELECT count(*) FROM commands)=0
    AND (SELECT count(*) FROM events)=0 AND (SELECT count(*) FROM notifications)=0
    AND (SELECT count(*) FROM schedule_occurrences)=2;"""
REVOKE_MEMBERSHIP = """UPDATE memberships
    SET status='SUSPENDED',revision=revision+1,authorization_version=authorization_version+1
    WHERE workspace_id='00000000-0000-0000-0000-000000000101'
      AND user_id='00000000-0000-0000-0000-000000000003';"""


def source(path):
    """Đọc SQL synthetic từ đường dẫn tương đối trong fixture database."""
    return (FIXTURES / path).read_text(encoding="utf-8")


def fixture_id(number):
    """Tạo UUID test xác định, tương ứng pg_temp.fixture_id trong SQL fixture."""
    return f"00000000-0000-0000-0000-{number:012}"


def provision(write, password, tokens, run_id, evaluation=False, threshold_schema=False, connectivity=False, archive=False, rule_realtime=False, publication=False, threshold_provenance=False, suspend=False, batch2b=False):
    """Áp bundle có 0035, reuse IAM role tạm và cấp đúng ACL Rule của fixture đã chọn."""
    lab.bootstrap_database(DATABASE)
    if connectivity:
        verifier.sql((lab.MIGRATION_ROOT / "platform.sql").read_text(encoding="utf-8"))
    else:
        # Seed các version lịch sử trước 0045; mode publication áp forward sau seed.
        excluded = {"0045"}
        if publication or rule_realtime:
            excluded.update(("0046", "0047"))
        if threshold_schema:
            excluded.update(("0037", "0038"))
        paths = tuple(path for path in verifier.sources() if path.name[:4] not in excluded)
        verifier.sql(verifier.bundle_sql(migration_sources=paths))
    applied = verifier.sql("""
        SELECT EXISTS(SELECT 1 FROM migration_control.applied_migrations
            WHERE version='platform-0035-rule-publication-metadata');
    """).stdout.strip()
    if applied != "t":
        raise RuntimeError("RULE_FIXTURE_REQUIRES_0035")
    if connectivity:
        launcher.provision(password, run_id)
        seed = (source("platform/fixture.sql") + source("platform/domain_fixture.sql")
                + source("ingress_presence_fixture.sql") + source("rule_connectivity_source_fixture.sql"))
        scoped = seed.replace("TO iot_runtime", f"TO {launcher.ROLE}").replace("FROM iot_runtime", f"FROM {launcher.ROLE}")
        result = verifier.sql(scoped, role=lab.ADMIN)
        if "PASS:presence_one_joined_transition_outbox_cursor" not in result.stdout:
            raise RuntimeError("RULE_CONNECTIVITY_SOURCE_NOT_COMMITTED")
        return
    if threshold_schema:
        seed = (source("platform/fixture.sql") + source("rule_draft_http_seed.sql")
                + source("rule_draft_http_write_seed.sql") + source("rule_evaluation_seed.sql"))
        migration = verifier.MIGRATIONS / "0037_rule_threshold_receipts.sql"
        result = verifier.sql(seed + source("rule_threshold_before_0037.sql")
                              + migration.read_text(encoding="utf-8")
                              + source("rule_threshold_after_0037.sql") + "COMMIT;")
        print(result.stdout, end="", flush=True)
        verify_threshold_cas_race()
        return
    launcher.provision(password, run_id)
    if threshold_provenance:
        seed = (source("platform/fixture.sql") + source("rule_threshold_point_provenance_schema.sql")
                + source("rule_threshold_point_provenance_seed.sql"))
        verifier.sql(seed.replace("TO iot_runtime", f"TO {launcher.ROLE}") + "COMMIT;")
        return
    files = ["rule_draft_read_acl.sql"]
    if write or rule_realtime or publication:
        files.append("rule_draft_write_acl.sql")
    if rule_realtime or publication:
        files.append("rule_realtime_projection_fixture.sql")
    # Batch 2B cần quyền đọc snapshot, nhưng giữ version WAIT/NOTIFY riêng thay vì seed FEAT024.
    if evaluation or batch2b:
        files.append("rule_evaluation_acl.sql")
    for file in files:
        acl = source(file).replace("TO iot_runtime", f"TO {launcher.ROLE}").replace("FROM iot_runtime", f"FROM {launcher.ROLE}")
        verifier.sql(acl, role=lab.ADMIN)
    if publication:
        # Chỉ cấp cột service profile cần cho phép thử không đổi lịch đã publish.
        verifier.sql(f"""GRANT SELECT (user_id,display_timezone,revision),
            INSERT (user_id), UPDATE (display_timezone,revision,updated_at)
            ON public.user_preferences TO {launcher.ROLE};""", role=lab.ADMIN)
    if write:
        check_sql(f"""SELECT NOT has_table_privilege('{launcher.ROLE}','audit_events','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','audit_events','redacted_diff','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','audit_events','session_id','SELECT')
            AND has_column_privilege('{launcher.ROLE}','audit_events','correlation_id','SELECT');""",
                  "RULE_AUDIT_PROJECTION_ACL")
    seed = source("platform/fixture.sql") + source("rule_draft_http_seed.sql")
    if batch2b:
        seed += source("rule_batch2b_action_seed.sql")
    if write or evaluation or archive or rule_realtime or publication or suspend:
        seed += source("rule_draft_http_write_seed.sql")
    if suspend:
        seed += source("device_suspend_fixture.sql").replace("TO iot_runtime", f"TO {launcher.ROLE}")
        verifier.sql("\\set VERBOSITY terse\n" + seed + "COMMIT;")
        seed = "BEGIN;\n"
    if publication:
        seed += source("rule_publication_write_seed.sql")
    if archive:
        seed += source("device_archive_ledger_fixture.sql").replace("TO iot_runtime", f"TO {launcher.ROLE}")
    if write:
        seed += """INSERT INTO audit_events (audit_event_id,workspace_id,actor_user_id,event_type,outcome,
                  resource_type,resource_id,correlation_id,client_type,reason_code,redacted_diff)
          VALUES (pg_temp.fixture_id(958),NULL,pg_temp.fixture_id(3),'AUDIT_GLOBAL_PROVENANCE_PROBE','SUCCESS',
                  'RULE',pg_temp.fixture_id(701)::text,pg_temp.fixture_id(959),'ANDROID',
                  'fixture_only_free_reason','{"privateCanary":"never project"}');\n"""
    if evaluation:
        seed += source("rule_evaluation_seed.sql")
    if archive:
        # Tách seed synthetic để lỗi schema không in dữ liệu session.
        verifier.sql("\\set VERBOSITY terse\n" + seed + "COMMIT;")
        seed = "BEGIN;\n"
    # Token entropy cao chỉ vào stdin của child; fixture SQL chỉ lưu digest.
    # Batch 2B có thêm phiên của cùng recipient để quan sát commit từ phiên thao tác.
    users = (3, 1, 2, 3) if batch2b else (3, 1, 2)
    for index, (user, token) in enumerate(zip(users, tokens, strict=True)):
        digest = hashlib.sha256(token.encode()).hexdigest()
        seed += f"""INSERT INTO sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
            VALUES ('{fixture_id(411 + index)}','{fixture_id(user)}',decode('{digest}','hex'),'{fixture_id(421 + index)}',
                    false,'ANDROID',transaction_timestamp(),transaction_timestamp()+interval '24 hours');\n"""
    if verifier.sql(seed + "COMMIT;", check=False).returncode:
        raise RuntimeError("RULE_FIXTURE_SEED")
    if publication:
        provision_publication_guard()
    if archive:
        check_sql(f"""SELECT NOT has_table_privilege('{launcher.ROLE}','commands','SELECT,UPDATE')
            AND NOT has_column_privilege('{launcher.ROLE}','commands','boolean_value','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','command_resolutions','manual_observation','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','device_operations','broker_revoke_receipt','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','provisioning_operations','secret_ciphertext','SELECT')
            AND NOT has_column_privilege('{launcher.ROLE}','enrollment_sessions','enrollment_proof_digest','SELECT');""",
                  "DEVICE_ARCHIVE_BLOCKER_ACL")


def snapshot():
    """Chụp fingerprint cấu hình và số hàng liên quan, không log nội dung fixture."""
    return verifier.sql(SNAPSHOT).stdout.strip()


def check_sql(statement, marker):
    """Yêu cầu oracle trả đúng true trước khi ghi marker evidence."""
    if verifier.sql(statement).stdout.strip() != "t":
        raise RuntimeError(marker)


def verify_success_effects():
    """Kiểm audit v1, outbox v1, binding pin và sự tách biệt của Dashboard cùng UUID."""
    check_sql(source("rule_draft_http_write_effects.sql"), "RULE_EXACT_AUDIT_OUTBOX")
    check_sql(ZERO_RUNTIME, "RULE_WRITE_ZERO_RUNTIME")
    check_sql("""
        SELECT count(*)=2 FROM rule_draft_references WHERE reference_kind IN ('TRIGGER','ACTION');
    """, "RULE_DRAFT_PIN_COUNT")


def change_acl(table, columns, grant):
    """Fault-inject hoặc phục hồi INSERT của đúng role tạm trên cột đã duyệt."""
    operation, direction = ("GRANT", "TO") if grant else ("REVOKE", "FROM")
    verifier.sql(f"{operation} INSERT ({columns}) ON public.{table} {direction} {launcher.ROLE};")


def pump_lines(stream, lines):
    """Đưa marker và lỗi test sang luồng chính để timeout fixture có điểm dừng."""
    for line in stream:
        lines.put(line.rstrip())


def run_test(binary, input_data, write, archive=False, rule_realtime=False, publication=False):
    """Chạy một test qua bridge và kiểm từng ranh giới trước/sau fault hoặc revoke."""
    test = "rule_draft_writes_are_owner_cas_and_atomic" if write else "rule_draft_owner_reads_and_cursor_reauthorization"
    if archive:
        test = "device_archive_ledger_facts_are_current_admin_scoped"
    if rule_realtime:
        test = "rule_realtime_owner_projection_round_trip"
    if publication:
        test = "rule_inactive_publication_is_immutable_and_atomic"
    observe = publication_snapshot if publication else archive_snapshot if archive else snapshot
    before = observe()
    with subprocess.Popen(
        [str(binary), "--ignored", "--exact", test, "--nocapture"], stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8",
    ) as process:
        lines = Queue()
        thread = Thread(target=pump_lines, args=(process.stdout, lines), daemon=True)
        thread.start()
        try:
            process.stdin.write(json.dumps(input_data) + "\n")
            process.stdin.flush()
            committed = None
            passed = False
            audit_filters_passed = False
            publication_check_passed = False
            published_schedule = None
            deadline = monotonic() + 45
            while monotonic() < deadline:
                try:
                    line = lines.get(timeout=.5)
                except Empty:
                    if process.poll() is not None:
                        break
                    continue
                if line in ("RULE_WS_BAD_OCCURRENCE", "RULE_WS_REVOKE_OWNER"):
                    if not rule_realtime:
                        raise RuntimeError("RULE_WS_FIXTURE_MODE")
                    stage_rule_realtime(line, input_data.get("publication_socket", False))
                elif line == "RULE_ARCHIVE_RESOLVE_COMMAND":
                    if not archive or observe() != before:
                        raise RuntimeError("DEVICE_ARCHIVE_READ_SIDE_EFFECT")
                    seed_archive_reconciliation()
                    before = observe()
                elif line == "RULE_FIXTURE_REVOKE_OWNER":
                    if snapshot() != before:
                        raise RuntimeError("RULE_READ_SIDE_EFFECT")
                    verifier.sql(REVOKE_MEMBERSHIP)
                elif line == "RULE_AUDIT_REVOKE_ADMIN":
                    verifier.sql(f"""UPDATE sessions SET revoked_at=clock_timestamp()
                        WHERE session_id='{fixture_id(412)}' AND user_id='{fixture_id(1)}';""")
                elif publication and line == "RULE_PUBLISH_SCHEDULE_BEFORE":
                    published_schedule = published_schedule_snapshot()
                    if not published_schedule or published_schedule == "[]":
                        raise RuntimeError("RULE_PUBLISHED_SCHEDULE_MISSING")
                elif publication and line == "RULE_PUBLISH_SCHEDULE_AFTER":
                    if published_schedule is None or published_schedule != published_schedule_snapshot():
                        raise RuntimeError("RULE_PUBLISHED_SCHEDULE_CHANGED_BY_PROFILE")
                    check_sql(f"""SELECT EXISTS(SELECT FROM public.user_preferences
                        WHERE user_id='{fixture_id(3)}' AND display_timezone='Asia/Ho_Chi_Minh');""",
                        "RULE_PROFILE_TIMEZONE_CHANGED")
                elif publication and line == "RULE_PREVIEW_BEFORE":
                    preview_before = publication_snapshot()
                elif publication and line == "RULE_PREVIEW_AFTER":
                    if preview_before != publication_snapshot():
                        raise RuntimeError("RULE_PREVIEW_CHANGED_PERSISTED_STATE")
                    print("PASS:029_owned_rule_preview_no_effects", flush=True)
                elif publication and line == "RULE_PUBLISH_DENY_AUDIT":
                    check_sql(source("rule_publication_write_effects.sql"), "RULE_PUBLICATION_EFFECTS")
                    committed = observe()
                    change_acl("audit_events", AUDIT_COLUMNS, False)
                elif publication and line == "RULE_PUBLISH_DENY_OUTBOX":
                    if observe() != committed:
                        raise RuntimeError("RULE_PUBLICATION_AUDIT_ROLLBACK")
                    change_acl("audit_events", AUDIT_COLUMNS, True)
                    change_acl("outbox_events", OUTBOX_COLUMNS, False)
                elif publication and line == "RULE_PUBLISH_REVOKE":
                    if observe() != committed:
                        raise RuntimeError("RULE_PUBLICATION_OUTBOX_ROLLBACK")
                    change_acl("outbox_events", OUTBOX_COLUMNS, True)
                    verifier.sql(REVOKE_MEMBERSHIP)
                elif line == "RULE_WRITE_DENY_AUDIT":
                    verify_success_effects()
                    committed = snapshot()
                    change_acl("audit_events", AUDIT_COLUMNS, False)
                    print("PASS:rule_audit_outbox_exact_and_legacy_projection_isolated", flush=True)
                elif line == "RULE_WRITE_DENY_OUTBOX":
                    if snapshot() != committed:
                        raise RuntimeError("AUDIT_FAILURE_ROLLBACK")
                    change_acl("audit_events", AUDIT_COLUMNS, True)
                    change_acl("outbox_events", OUTBOX_COLUMNS, False)
                    print("PASS:rule_audit_failure_rolls_back_rule_and_outbox", flush=True)
                elif line == "RULE_WRITE_REVOKE":
                    if snapshot() != committed:
                        raise RuntimeError("OUTBOX_FAILURE_ROLLBACK")
                    change_acl("outbox_events", OUTBOX_COLUMNS, True)
                    verifier.sql(REVOKE_MEMBERSHIP)
                    print("PASS:rule_outbox_failure_rolls_back_rule_and_audit", flush=True)
                else:
                    if line in ("RULE_DRAFT_READS_PASS", "RULE_DRAFT_WRITES_PASS", "RULE_ARCHIVE_READ_PASS", "RULE_WS_PASS", "RULE_PUBLISH_PASS"):
                        passed = True
                    elif line == "RULE_AUDIT_FILTERS_PASS":
                        audit_filters_passed = True
                    elif line == "RULE_PUBLICATION_CHECK_PASS":
                        publication_check_passed = True
                    elif "panicked" in line or "assertion" in line or line.lstrip().startswith(("left:", "right:")):
                        print(line, flush=True)
                    continue
                process.stdin.write("OK\n")
                process.stdin.flush()
            if process.wait(timeout=5) or not passed or (write and not (audit_filters_passed and publication_check_passed)):
                raise RuntimeError("RULE_DRAFT_HTTP_ASSERTIONS")
            if not rule_realtime and observe() != (committed if write or publication else before):
                raise RuntimeError("RULE_HTTP_FINAL_SNAPSHOT")
            if write:
                verify_success_effects()
                print("PASS:rule_publication_preflight_current_owner_cas_and_no_mutation", flush=True)
                print("PASS:rule_admin_audit_exact_filters_frozen_cursor_global_exclusion_and_revoke", flush=True)
                print("PASS:rule_draft_writes_cas_owner_revoked_and_zero_runtime_effects", flush=True)
            elif publication and not rule_realtime:
                check_sql(source("rule_publication_write_effects.sql"), "RULE_PUBLICATION_EFFECTS")
                check_sql(ZERO_RUNTIME, "RULE_PUBLICATION_ZERO_RUNTIME")
                print("PASS:030b_inactive_publication_cas_replay_active_split_atomic_audit_outbox", flush=True)
                print("PASS:041_profile_timezone_keeps_published_schedule", flush=True)
            elif archive:
                print("PASS:039_admin_archive_blocker_facts_and_no_writes", flush=True)
            elif rule_realtime:
                print("PASS:023_rule_ws_owner_atomic_batch_collision_revoked_and_legacy", flush=True)
            else:
                print("PASS:rule_draft_reads_and_current_cursor_authority", flush=True)
                print("PASS:rule_reads_have_zero_business_or_runtime_writes", flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            thread.join(timeout=5)


def published_schedule_snapshot():
    """Chụp version và occurrence theo khóa tenant để so chính xác trước/sau đổi profile."""
    return verifier.sql(f"""SELECT coalesce(jsonb_agg(jsonb_build_array(to_jsonb(v),to_jsonb(s))
        ORDER BY v.rule_version_id,s.occurrence_key),'[]'::jsonb)
        FROM public.rule_versions v JOIN public.schedule_occurrences s USING(workspace_id,rule_version_id)
        WHERE v.workspace_id='{fixture_id(101)}' AND v.rule_id='{fixture_id(701)}';""").stdout.strip()


def publication_snapshot():
    """Fingerprint parent/child immutable cùng toàn bộ aggregate và số hàng effects."""
    versions = verifier.sql("""
        SELECT concat_ws('|',
            (SELECT md5(string_agg(to_jsonb(v)::text,',' ORDER BY workspace_id,rule_version_id)) FROM rule_versions v),
            (SELECT md5(string_agg(to_jsonb(a)::text,',' ORDER BY workspace_id,rule_version_id,action_position)) FROM rule_version_actions a),
            (SELECT md5(string_agg(to_jsonb(r)::text,',' ORDER BY workspace_id,rule_version_id,reference_path)) FROM rule_version_references r));
    """).stdout.strip()
    return snapshot(), versions


def use_bridge(binary, password, tokens, write, evaluation=False, connectivity=False, archive=False, rule_realtime=False, publication=False, threshold_provenance=False, suspend=False, source_decision=False, rule_lifecycle=False, batch2b=False):
    """Mở loopback ngẫu nhiên cho đúng transient role và đóng bridge sau khi pool đã đóng."""
    bridge = launcher.bridge
    with bridge.InspectionServer(("127.0.0.1", 0), bridge.InspectionHandler) as server:
        server.allowed_user = launcher.ROLE
        server.read_only = False
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            input_data = dict(port=server.server_address[1], password=password)
            if batch2b:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2], observer=tokens[3])
                verify_batch2b(binary, input_data)
            elif connectivity:
                verify_connectivity_source(binary, input_data)
            elif threshold_provenance:
                verify_threshold_provenance(binary, input_data)
            elif suspend:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2])
                verify_device_suspend(binary, input_data)
            elif source_decision:
                verify_rule_source_decision(binary, input_data)
            elif rule_lifecycle:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2])
                verify_rule_lifecycle(binary, input_data)
            elif publication and rule_realtime:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2], publication_socket=True)
                run_test(binary, input_data, False, rule_realtime=True)
                print("PASS:030b_owner_v2_socket_legacy_scope_and_revoke", flush=True)
            elif publication:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2])
                verify_publication_delivery(binary, input_data)
            elif evaluation:
                from rule_evaluation_fixture import run_evaluation
                run_evaluation(binary, input_data, FIXTURES, launcher.ROLE, pump_lines)
            else:
                input_data.update(owner=tokens[0], admin=tokens[1], foreign=tokens[2])
                run_test(binary, input_data, write, archive, rule_realtime, publication)
        finally:
            server.shutdown()
            thread.join(timeout=5)
        if thread.is_alive():
            raise RuntimeError("RULE_FIXTURE_BRIDGE_CLEANUP")
    print("PASS:owned_rule_fixture_bridge_closed", flush=True)


def stage_rule_realtime(marker, publication_socket=False):
    """Tạo sự kiện malformed/legacy hoặc revoke cùng commit với notification để kiểm fence gửi."""
    workspace, rule, actor, session = (fixture_id(value) for value in (101, 701, 3, 411))
    if marker == "RULE_WS_BAD_OCCURRENCE":
        verifier.sql(f"""INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
        SELECT '{fixture_id(961)}','{workspace}','rule:{rule}:99','config.updated',1,
          jsonb_build_object('eventId','{fixture_id(961)}','type','config.updated','workspaceId','{workspace}',
            'resourceId','{rule}','revision',99,'occurredAt',to_char(at AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'),
            'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED'),'correlationId','{fixture_id(962)}',
            'privateCanary',true),at FROM (SELECT clock_timestamp() AS at) clock;
        INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
        VALUES ('{fixture_id(963)}','{workspace}','dashboard:fixture','config.updated',1,
          jsonb_build_object('resourceId','{rule}','revision',2,'occurredAt','2026-01-01T00:00:00Z',
          'data',jsonb_build_object('resourceType','DASHBOARD','changeKind','UPDATED')));""")
    elif publication_socket:
        verifier.sql(f"""BEGIN;
          UPDATE sessions SET revoked_at=clock_timestamp() WHERE session_id='{session}' AND user_id='{actor}';
          INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
          SELECT '{fixture_id(964)}',e.workspace_id,'rule:{rule}:13',e.event_type,2,
            e.payload||jsonb_build_object('eventId','{fixture_id(964)}','revision',13,
              'occurredAt',to_char(at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')),at
          FROM public.outbox_events e CROSS JOIN (SELECT clock_timestamp() AS at) clock
          WHERE e.workspace_id='{workspace}' AND e.event_key='rule:{rule}:12' AND e.payload_schema_version=2;
          COMMIT;""")
    else:
        verifier.sql(f"""BEGIN;
          UPDATE sessions SET revoked_at=clock_timestamp() WHERE session_id='{session}' AND user_id='{actor}';
          INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
          SELECT '{fixture_id(964)}','{workspace}','rule:{rule}:12','config.updated',1,
            jsonb_build_object('eventId','{fixture_id(964)}','type','config.updated','workspaceId','{workspace}',
            'resourceId','{rule}','revision',12,'occurredAt',to_char(at AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'),
            'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED'),'correlationId','{fixture_id(965)}'),at
            FROM (SELECT clock_timestamp() AS at) clock;
          COMMIT;""")


def archive_snapshot():
    """So fingerprint các bảng liên quan trước và sau read, không phát nội dung hàng."""
    return verifier.sql("""SELECT concat_ws('|',
        (SELECT md5(string_agg(to_jsonb(d)::text,',' ORDER BY device_id)) FROM devices d),
        (SELECT md5(string_agg(to_jsonb(c)::text,',' ORDER BY command_id)) FROM commands c),
        (SELECT md5(string_agg(to_jsonb(r)::text,',' ORDER BY command_id)) FROM command_resolutions r),
        (SELECT md5(string_agg(to_jsonb(j)::text,',' ORDER BY ota_job_id)) FROM ota_jobs j),
        (SELECT md5(string_agg(to_jsonb(o)::text,',' ORDER BY device_operation_id)) FROM device_operations o),
        (SELECT count(*) FROM audit_events),(SELECT count(*) FROM outbox_events));""").stdout


def seed_archive_reconciliation():
    """Đổi chỉ evidence fixture giữa hai lần đọc; UNKNOWN vẫn giữ nguyên và OTA recovery phải block."""
    verifier.sql(f"""BEGIN;
      INSERT INTO command_resolutions (workspace_id,command_id,resolution_status,resolved_by_user_id,resolved_at,reason_code)
      VALUES ('{fixture_id(101)}','{fixture_id(501)}','ACKNOWLEDGED_UNKNOWN','{fixture_id(1)}',now(),'FIXTURE_ACK');
      INSERT INTO ota_jobs(workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
        target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at)
      VALUES ('{fixture_id(101)}','{fixture_id(1501)}','{fixture_id(301)}','{fixture_id(1401)}','0.9',
        decode(repeat('13',32),'hex'),decode(repeat('15',32),'hex'),'RECOVERY_REQUIRED','HEALTH_CHECK',1,now(),now()+interval '10 minutes');
      COMMIT;""")


def verify_threshold_cas_race():
    """Quan sát hai transaction tranh RuleRuntime trong DB fixture, mỗi CAS cùng revision."""
    from platform_concurrency import race

    statement = f"""WITH updated AS (
        UPDATE rule_runtime SET runtime_revision=runtime_revision+1
        WHERE workspace_id='{fixture_id(101)}' AND rule_id='{fixture_id(701)}'
          AND active_generation=3 AND runtime_revision=3 RETURNING 1
    ) SELECT 'THRESHOLD_CAS:' || count(*) FROM updated;"""
    winner, loser = race(verifier.sql, (statement, statement))
    if winner.returncode or loser.returncode or "THRESHOLD_CAS:1" not in winner.stdout or "THRESHOLD_CAS:0" not in loser.stdout:
        raise RuntimeError("THRESHOLD_CAS_RACE_DID_NOT_SERIALIZE")
    print("PASS:0037_concurrent_scoped_runtime_cas", flush=True)


def verify_connectivity_source(binary, input_data):
    """Đọc đúng event 0034 qua adapter thật, so fingerprint ledger trước/sau và giữ secret trong stdin."""
    source_id = verifier.sql("""
        SELECT outbox_event_id FROM outbox_events
        WHERE event_type='device.presence.changed' AND payload->>'from'='UNKNOWN';
    """).stdout.strip()
    facts = """SELECT (SELECT count(*) FROM outbox_events), (SELECT count(*) FROM connectivity_transitions),
        (SELECT sum(consumer_cursor) FROM ingress_slots), (SELECT count(*) FROM outbox_consumptions),
        (SELECT count(*) FROM rule_trigger_receipts), (SELECT count(*) FROM rule_executions);"""
    before = verifier.sql(facts).stdout
    result = subprocess.run([str(binary), "--ignored", "--exact", "reads_committed_connectivity_source", "--nocapture"],
                            input=json.dumps(dict(input_data, source_id=source_id))+"\n",
                            encoding="utf-8", capture_output=True, timeout=30)
    if result.returncode or "RULE_CONNECTIVITY_SOURCE_PASS" not in result.stdout:
        raise RuntimeError(result.stdout + result.stderr)
    if verifier.sql(facts).stdout != before:
        raise RuntimeError("RULE_CONNECTIVITY_SOURCE_SIDE_EFFECT")
    print("PASS:027_canonical_presence_source_scope_replay_and_no_writes", flush=True)


def verify_threshold_provenance(binary, input_data):
    """Chạy normal ingest với role disposable và giữ credential trong stdin."""
    fixture = dict(databasePort=input_data["port"], databasePassword=input_data["password"],
                   workspace=fixture_id(101), device=fixture_id(301),
                   boot="00000000-0000-4000-8000-000000000001", time="2026-11-01T05:30:00.123456Z",
                   rollbackMessage="00000000-0000-4000-8000-000000000002")
    result = subprocess.run([str(binary), "--ignored", "--exact",
                             "threshold_provenance_keeps_original_marker_disposition", "--nocapture"],
                            input=json.dumps(fixture) + "\n", encoding="utf-8", capture_output=True, timeout=35)
    if result.returncode or "PASS:025_committed_marker_provenance_replay_and_rollback" not in result.stdout:
        raise RuntimeError(result.stdout + result.stderr)
    print("PASS:025_committed_marker_provenance_replay_and_rollback", flush=True)
    verifier.sql(source("rule_source_lease_fixture.sql"))
    result = verifier.sql(source("rule_source_lease_vectors.sql"), role=lab.ADMIN)
    markers = [line for line in result.stdout.splitlines() if line.startswith(("PASS:", "FAIL:"))]
    if len(markers) != 15 or any(line.startswith("FAIL:") for line in markers):
        raise RuntimeError("RULE_SOURCE_LEASE_VECTORS " + str(markers))
    print("PASS:025_027_ordered_source_leases_scope_takeover_and_legacy", flush=True)


def provision_source_decision():
    """Áp các overlay local và seed dưới quyền migrator, bên ngoài pool worker."""
    from rule_evaluation_fixture import marker_sql
    for name in ("rule_threshold_point_provenance_schema.sql", "rule_source_lease_fixture.sql",
                 "rule_source_decision_fixture.sql"):
        verifier.sql(source(name))
    marker = source("rule_evaluation_marker.sql")
    for seq in (1, 3):
        verifier.sql(marker_sql(marker, seq, False))
    verifier.sql(source("rule_source_decision_seed.sql").replace("iot_runtime", launcher.ROLE))


def verify_rule_source_decision(binary, input_data):
    """Inject expiry và frontier fault tại transaction boundary, rồi đối chiếu durable ACK."""
    from rule_evaluation_fixture import marker_sql

    marker = source("rule_evaluation_marker.sql")
    event_sql = source("rule_source_eligible_point.sql")

    def publish_point(seq, value=35):
        verifier.sql(marker_sql(marker, seq, True, value)
                     + event_sql.replace("FIXTURE_ENVELOPE", fixture_id(600 + seq))
                     .replace("FIXTURE_EVENT", fixture_id(960 + seq)))

    def pending_episode_identity():
        return verifier.sql(f"""SELECT (r.episode_id,r.trigger_key,r.triggered_at,
            r.cooldown_until,r.runtime_revision,r.generation)::text FROM public.rule_trigger_receipts r
            WHERE r.phase='PENDING' AND r.last_sample_envelope_id='{fixture_id(605)}';""").stdout.strip()

    first = fixture_id(951)
    with subprocess.Popen(
        [str(binary), "--ignored", "--exact", "source_decision_commits_fanout_and_ack_atomically", "--nocapture"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8",
    ) as process:
        lines = Queue()
        thread = Thread(target=pump_lines, args=(process.stdout, lines), daemon=True)
        thread.start()
        try:
            process.stdin.write(json.dumps(input_data)+"\n")
            process.stdin.flush()
            passed = False
            fired_identity = None
            until = monotonic()+65
            partial = f"""SELECT (SELECT count(*)=1 FROM public.rule_executions)
                  AND (SELECT count(*)=1 FROM public.rule_execution_snapshots)
                  AND NOT EXISTS(SELECT FROM public.rule_source_frontier_fixture)
                  AND (SELECT state='PROCESSING' AND completed_at IS NULL FROM public.outbox_consumptions
                    WHERE outbox_event_id='{first}');"""
            while monotonic()<until:
                try:
                    line = lines.get(timeout=.5)
                except Empty:
                    if process.poll() is not None:
                        break
                    continue
                if line == "SOURCE_EXPIRE":
                    check_sql(partial, "RULE_SOURCE_FIRST_TARGET")
                    verifier.sql(f"""UPDATE public.outbox_consumptions SET lease_until=clock_timestamp()-interval '1 second'
                                    WHERE outbox_event_id='{first}';
                        UPDATE public.rule_runtime SET active_generation=active_generation+1
                            WHERE workspace_id='{fixture_id(101)}' AND rule_id='{fixture_id(711)}';""")
                elif line == "SOURCE_DENY_FRONTIER":
                    verifier.sql("""ALTER TABLE public.rule_source_frontier_fixture ADD CONSTRAINT fixture_ack_fault
                        CHECK(source_kind<>'CONNECTIVITY');""")
                elif line == "SOURCE_RESTORE_FRONTIER":
                    check_sql(partial, "RULE_SOURCE_ACK_ATOMIC_ROLLBACK")
                    verifier.sql("ALTER TABLE public.rule_source_frontier_fixture DROP CONSTRAINT fixture_ack_fault;")
                elif line == "SOURCE_BEGIN_HOLD":
                    publish_point(4)
                elif line == "SOURCE_COMPLETE_HOLD":
                    check_sql(f"""SELECT (SELECT is_armed AND hold_started_at IS NOT NULL
                        AND first_sample_envelope_id='{fixture_id(604)}' FROM public.rule_trigger_states)
                        AND NOT EXISTS(SELECT FROM public.rule_trigger_receipts WHERE phase='PENDING')
                        AND (SELECT state='COMPLETED' FROM public.outbox_consumptions
                            WHERE outbox_event_id='{fixture_id(964)}');""","RULE_THRESHOLD_HOLD_BEGIN")
                    verifier.sql("SELECT pg_sleep(2);")
                    publish_point(5)
                elif line == "SOURCE_DENY_FIRE":
                    verifier.sql("""ALTER TABLE public.rule_source_target_fixture ADD CONSTRAINT fixture_fire_fault
                        CHECK(threshold_disposition IS DISTINCT FROM 'FIRED');""")
                elif line == "SOURCE_RESTORE_FIRE":
                    check_sql(f"""SELECT (SELECT is_armed AND hold_started_at IS NOT NULL
                        AND last_sample_envelope_id='{fixture_id(604)}' FROM public.rule_trigger_states)
                        AND NOT EXISTS(SELECT FROM public.rule_trigger_receipts WHERE phase='PENDING')
                        AND NOT EXISTS(SELECT FROM public.rule_runtime WHERE cooldown_trigger_key IS NOT NULL);""",
                        "RULE_THRESHOLD_PRODUCER_ROLLBACK")
                    verifier.sql("ALTER TABLE public.rule_source_target_fixture DROP CONSTRAINT fixture_fire_fault;")
                elif line == "SOURCE_CHECK_FIRE":
                    check_sql(f"""SELECT (SELECT count(*)=1 FROM public.rule_trigger_receipts WHERE phase='PENDING'
                        AND first_sample_envelope_id='{fixture_id(604)}' AND last_sample_envelope_id='{fixture_id(605)}'
                        AND last_sample_received_at-first_sample_received_at >= interval '2 seconds')
                        AND (SELECT count(*)=1 FROM public.rule_trigger_states WHERE NOT is_armed)
                        AND (SELECT count(*)=1 FROM public.rule_runtime WHERE runtime_revision=2 AND cooldown_generation=4)
                        AND (SELECT state='PROCESSING' FROM public.outbox_consumptions WHERE outbox_event_id='{fixture_id(965)}');""",
                        "RULE_THRESHOLD_FIRED_NO_ACK")
                    fired_identity = pending_episode_identity()
                elif line == "SOURCE_EXPIRE_FIRE":
                    verifier.sql(f"""UPDATE public.outbox_consumptions SET lease_until=clock_timestamp()-interval '1 second'
                        WHERE outbox_event_id='{fixture_id(965)}';""")
                elif line == "SOURCE_CHECK_RECLAIM_FIRE":
                    if not fired_identity or fired_identity != pending_episode_identity():
                        raise RuntimeError("RULE_THRESHOLD_RECLAIM_CHANGED_EPISODE")
                elif line == "SOURCE_COOLDOWN_EDGES":
                    publish_point(6, 30)
                    publish_point(7)
                elif line == "SOURCE_DENY_COOLDOWN":
                    verifier.sql("""ALTER TABLE public.rule_trigger_receipts ADD CONSTRAINT fixture_cooldown_fault
                        CHECK(reason_code IS DISTINCT FROM 'SKIPPED_COOLDOWN');""")
                elif line == "SOURCE_RESTORE_COOLDOWN":
                    check_sql(f"""SELECT NOT EXISTS(SELECT FROM public.rule_trigger_receipts
                        WHERE reason_code='SKIPPED_COOLDOWN')
                        AND (SELECT is_armed AND last_sample_envelope_id='{fixture_id(606)}'
                            FROM public.rule_trigger_states)
                        AND (SELECT state='PROCESSING' FROM public.outbox_consumptions
                            WHERE outbox_event_id='{fixture_id(967)}');""","RULE_THRESHOLD_COOLDOWN_ROLLBACK")
                    verifier.sql("ALTER TABLE public.rule_trigger_receipts DROP CONSTRAINT fixture_cooldown_fault;")
                elif line == "SOURCE_ADVANCE":
                    verifier.sql(source("rule_source_decision_advance.sql"))
                elif line == "SOURCE_SUPERSEDE_PRESENCE":
                    check_sql(f"""SELECT (SELECT state='PROCESSING' FROM public.outbox_consumptions
                        WHERE outbox_event_id='{fixture_id(952)}') AND NOT EXISTS(SELECT FROM public.rule_trigger_receipts
                        WHERE rule_version_id='{fixture_id(814)}');""","RULE_SOURCE_TRUE_NO_ACK")
                    verifier.sql(f"""BEGIN;
                        UPDATE public.device_runtime SET presence_state='OFFLINE' WHERE device_id='{fixture_id(301)}';
                        INSERT INTO public.connectivity_transitions(workspace_id,device_id,transition_sequence,
                            connection_generation,from_state,to_state,observed_at,transition_id)
                        VALUES('{fixture_id(101)}','{fixture_id(301)}',3,1,'ONLINE','OFFLINE',clock_timestamp(),'{fixture_id(983)}');
                        COMMIT;""")
                else:
                    if line == "RULE_SOURCE_DECISION_PASS":
                        passed = True
                    elif "panicked" in line or "assertion" in line or line.lstrip().startswith(("left:", "right:")):
                        print(line, flush=True)
                    continue
                process.stdin.write("OK\n")
                process.stdin.flush()
            if process.wait(timeout=5) or not passed:
                server = lab.docker("logs", lab.CONTAINER, check=False)
                for error in (server.stdout + server.stderr).splitlines():
                    if "ERROR:" in error:
                        print(error, flush=True)
                raise RuntimeError("RULE_SOURCE_DECISION_TEST")
            check_sql(source("rule_source_decision_effects.sql"),"RULE_SOURCE_DECISION_EFFECTS")
            print("PASS:025_027_terminal_fanout_atomic_decision_ack_and_frontier", flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            thread.join(timeout=5)


def verify_device_suspend(binary, input_data):
    """Chạy suspend staged sau khi xác nhận role chỉ kiểm authority app, không có ingress slot."""
    check_sql(f"""SELECT NOT has_table_privilege('{launcher.ROLE}','public.ingress_slots','SELECT,UPDATE')
        AND NOT has_table_privilege('{launcher.ROLE}','public.ingress_device_authority','SELECT,UPDATE')
        AND NOT has_column_privilege('{launcher.ROLE}','public.device_operations','private_reason','SELECT')
        AND NOT has_column_privilege('{launcher.ROLE}','public.device_operations','broker_revoke_receipt','UPDATE');""",
              "DEVICE_SUSPEND_ACL")
    result = subprocess.run([str(binary), "--ignored", "--exact",
                             "device_suspend_commits_only_local_pending_intent", "--nocapture"],
                            input=json.dumps(input_data) + "\n", encoding="utf-8", capture_output=True, timeout=35)
    if result.returncode or "DEVICE_SUSPEND_PASS" not in result.stdout:
        raise RuntimeError(result.stdout + result.stderr)
    check_sql(source("device_suspend_effects.sql"), "DEVICE_SUSPEND_EFFECTS")
    print("PASS:039_local_suspend_admin_cas_pending_intent_audit_rollback", flush=True)
    verify_suspend_lock_order()
    verifier.sql(source("device_suspend_local_jobs_fixture.sql"))
    jobs = verifier.sql(source("device_suspend_local_jobs_vectors.sql"), role=lab.ADMIN)
    job_markers = [line for line in jobs.stdout.splitlines() if line.startswith(("PASS:", "FAIL:"))]
    if len(job_markers) != 15 or any(line.startswith("FAIL:") for line in job_markers):
        raise RuntimeError("DEVICE_SUSPEND_LOCAL_JOB_VECTORS " + str(job_markers))
    print("PASS:039_command_cancellation_and_c2_timer_rollback_replay_scope", flush=True)
    verifier.sql(source("device_revoke_worker_fixture.sql"))
    result = verifier.sql(source("device_revoke_worker_vectors.sql"), role=lab.ADMIN)
    markers = [line for line in result.stdout.splitlines() if line.startswith(("PASS:", "FAIL:"))]
    if len(markers) != 14 or any(line.startswith("FAIL:") for line in markers):
        raise RuntimeError("DEVICE_REVOKE_WORKER_VECTORS " + str(markers))
    print("PASS:039_revoke_claim_expiry_reacquire_and_consumer_receipt_fencing", flush=True)


def verify_rule_lifecycle(binary, input_data):
    """Chạy lifecycle qua HTTP thật và đối chiếu đúng một audit/occurrence mỗi CAS."""
    setup = source("rule_lifecycle_fixture.sql").replace("TO iot_runtime", f"TO {launcher.ROLE}")
    verifier.sql(setup)
    result = subprocess.run([str(binary), "--ignored", "--exact",
                             "rule_lifecycle_cas_cancels_wait_without_removing_history", "--nocapture"],
                            input=json.dumps(input_data) + "\n", encoding="utf-8", capture_output=True, timeout=35)
    if result.returncode or "1 passed" not in result.stdout:
        raise RuntimeError(result.stdout + result.stderr)
    check_sql(source("rule_lifecycle_effects.sql"), "RULE_LIFECYCLE_EFFECTS")
    print("PASS:030_rule_disable_archive_owner_cas_generation_wait_audit", flush=True)


def verify_batch2b(binary, input_data):
    """Kiểm RunNow/WAIT/NOTIFY/ACK/read qua HTTP và đối chiếu side effects trong cluster disposable."""
    # Fixture legacy được seal trong seed trước khi cài publication guard 0045.
    verifier.run_migration(verifier.MIGRATIONS / verifier.RULE_PUBLICATION_MIGRATION_NAME)
    setup = source("rule_batch2b_fixture.sql").replace("TO iot_runtime", f"TO {launcher.ROLE}")
    verifier.sql(setup)
    result = subprocess.run([str(binary), "--ignored", "--exact",
                             "batch2b_run_wait_notify_and_private_mutations", "--nocapture"],
                            input=json.dumps(input_data) + "\n", encoding="utf-8", capture_output=True, timeout=35)
    if result.returncode or "1 passed" not in result.stdout:
        raise RuntimeError(result.stdout + result.stderr)
    check_sql("""SELECT (SELECT count(*)=21 FROM public.rule_executions WHERE history_revision IS NOT NULL)
        AND (SELECT count(*)=20 FROM public.rule_executions WHERE state='SKIPPED' AND failure_reason='SKIPPED_BUSY')
        AND (SELECT count(*)=2 FROM public.action_executions)
        AND (SELECT count(*)=2 FROM public.action_jobs)
        AND (SELECT count(*)=1 FROM public.rule_rate_admissions WHERE kind='EXECUTION')
        AND (SELECT count(*)=1 FROM public.events WHERE status='RESOLVED' AND revision=3)
        AND (SELECT count(*)=1 FROM public.notifications WHERE read_at IS NOT NULL)
        AND (SELECT count(*)=1 FROM public.outbox_events WHERE event_type='NOTIFICATION_READ')
        AND (SELECT count(*)=1 FROM public.outbox_events WHERE event_type='notification.created')
        AND (SELECT count(*)=0 FROM public.push_deliveries)
        AND NOT EXISTS(SELECT FROM public.workspace_runtime_quotas WHERE active_execution_count<>0);""",
              "RULE_BATCH2B_EFFECTS")
    # Kiểm projection từ các outbox vừa commit, giữ ID occurrence riêng với ID resource.
    check_sql("""WITH frames AS (
        SELECT projected.* FROM public.outbox_events o
        CROSS JOIN LATERAL public.read_batch2b_realtime_outbox_v1(o.workspace_id,o.outbox_event_id) projected
        WHERE o.event_type IN ('execution.updated','event.updated','notification.created','NOTIFICATION_READ')
    ) SELECT (SELECT count(*)=1 FROM frames WHERE event_type='notification.created' AND revision='1')
        AND (SELECT count(*)=1 FROM frames WHERE event_type='notification.updated' AND revision='2')
        AND EXISTS(SELECT FROM frames WHERE event_type='event.updated' AND data->>'state'='ACKNOWLEDGED')
        AND EXISTS(SELECT FROM frames WHERE event_type='event.updated' AND data->>'state'='RESOLVED')
        AND EXISTS(SELECT FROM frames WHERE event_type='execution.updated' AND revision='1')
        AND NOT EXISTS(SELECT FROM frames WHERE event_id::text=resource_id);""", "RULE_BATCH2B_COMMITTED_PROJECTIONS")
    print("PASS:031_038_run_wait_notify_history_inbox_mutations", flush=True)


def provision_publication_guard():
    """Cài guard sau seed để kiểm dữ liệu lịch sử, ghi inventory ACL builtin trước rollout."""
    inventory = verifier.sql(f"""SELECT jsonb_build_object(
      'publicExecute',EXISTS(SELECT FROM pg_catalog.aclexplode(coalesce(p.proacl,pg_catalog.acldefault('f',p.proowner))) a
        WHERE a.grantee=0 AND a.privilege_type='EXECUTE'),
      'runtimeEffective',pg_catalog.has_function_privilege('iot_runtime',p.oid,'EXECUTE'),
      'fixtureWriterEffective',pg_catalog.has_function_privilege('{launcher.ROLE}',p.oid,'EXECUTE'),
      'migratorEffective',pg_catalog.has_function_privilege('iot_migrator',p.oid,'EXECUTE'),
      'templateGuardEffective',pg_catalog.has_function_privilege('iot_template_guard_owner',p.oid,'EXECUTE'))
      FROM pg_catalog.pg_proc p WHERE p.oid='pg_catalog.pg_control_system()'::regprocedure;""").stdout.strip()
    print("RULE_PUBLICATION_BUILTIN_ACL "+inventory,flush=True)
    verifier.run_migration(verifier.MIGRATIONS / verifier.RULE_PUBLICATION_MIGRATION_NAME)
    verifier.run_migration(verifier.MIGRATIONS / "0046_rule_calendar_profile.sql")
    verifier.run_migration(verifier.MIGRATIONS / verifier.DEVICE_SUSPEND_MIGRATION_NAME)
    verifier.sql(f"SET ROLE iot_rule_projection_owner; GRANT EXECUTE ON FUNCTION "
                 f"public.read_rule_publication_outbox_v2(uuid,uuid) TO {launcher.ROLE};", role=lab.ADMIN)
    acl=source("rule_publication_write_fixture.sql").replace("TO iot_runtime", f"TO {launcher.ROLE}")
    verifier.sql(acl)
    # Chỉ fixture preview có quyền đọc nội dung immutable; launcher shared vẫn giữ ACL publication.
    verifier.sql(f"""
        GRANT SELECT (trigger_config,condition_ast,schema_version,cooldown_seconds,priority,on_failure,
            calendar_policy_version,tzdb_version,tzdb_artifact_sha256)
            ON public.rule_versions TO {launcher.ROLE};
        GRANT SELECT (action_definition_id,action_type,target_device_id,target_stream_key,
            target_template_version_id,target_value,notification_config)
            ON public.rule_version_actions TO {launcher.ROLE};
        GRANT SELECT (reference_kind,device_id,stream_key)
            ON public.rule_version_references TO {launcher.ROLE};
        GRANT SELECT (workspace_id,device_id,maintenance,presence_state,last_seen_at)
            ON public.device_runtime TO {launcher.ROLE};
        GRANT SELECT (workspace_id,device_id,transition_sequence)
            ON public.connectivity_transitions TO {launcher.ROLE};
        GRANT SELECT (workspace_id,device_id,stream_key,template_version_id,latest_marker_sequence,
            rule_eligible_marker_sequence,latest_received_at,eligibility_reason)
            ON public.device_latest_values TO {launcher.ROLE};
        GRANT SELECT (workspace_id,device_id,envelope_id,ingestion_sequence,observed_at,received_at,time_basis)
            ON public.telemetry_envelopes TO {launcher.ROLE};
        GRANT SELECT (workspace_id,device_id,envelope_id,stream_key,point_index,quality,value_type,
            numeric_value,boolean_value,text_value)
            ON public.telemetry_points TO {launcher.ROLE};""")
    check_publication_guard_acl(2)


def check_publication_guard_acl(history_count):
    """Kiểm quyền trigger-only và name lịch sử trên cả hai cluster."""
    check_sql(f"""SELECT NOT pg_catalog.has_column_privilege('{launcher.ROLE}','public.rule_versions','publication_transaction_id','SELECT,INSERT,UPDATE')
      AND NOT pg_catalog.has_column_privilege('{launcher.ROLE}','public.rule_versions','publication_cluster_id','SELECT,INSERT,UPDATE')
      AND NOT pg_catalog.has_function_privilege('{launcher.ROLE}','public.stamp_rule_publication_guard()','EXECUTE')
      AND NOT pg_catalog.has_function_privilege('{launcher.ROLE}','public.seal_rule_publication_child_guard()','EXECUTE')
      AND NOT pg_catalog.has_table_privilege('{launcher.ROLE}','public.rule_versions','UPDATE,DELETE')
      AND NOT pg_catalog.has_any_column_privilege('{launcher.ROLE}','public.rule_versions','UPDATE')
      AND NOT pg_catalog.has_schema_privilege('iot_rule_publication_guard_owner','public','CREATE')
      AND NOT pg_catalog.has_table_privilege('iot_rule_publication_guard_owner','public.rule_versions','INSERT,UPDATE,DELETE')
      AND NOT pg_catalog.pg_has_role('{launcher.ROLE}','iot_rule_publication_guard_owner','MEMBER')
      AND (SELECT count(*)=2 AND bool_and(p.prosecdef AND p.proconfig=ARRAY['search_path=pg_catalog, pg_temp']
           AND p.proowner='iot_rule_publication_guard_owner'::regrole
           AND (SELECT count(*)=1 AND bool_and(a.grantee=p.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
                FROM pg_catalog.aclexplode(p.proacl) a))
           FROM pg_catalog.pg_proc p WHERE p.oid IN ('public.stamp_rule_publication_guard()'::regprocedure,
               'public.seal_rule_publication_child_guard()'::regprocedure))
      AND (SELECT count(*)={int(history_count)} FROM public.rule_versions WHERE name_snapshot IS NULL)
      AND (SELECT count(*)=3 FROM pg_catalog.pg_trigger WHERE NOT tgisinternal AND tgname='tr_publication_origin'
        AND tgfoid='public.enforce_publication_origin()'::regprocedure);""","RULE_PUBLICATION_GUARD_ACL")


def verify_publication_delivery(binary, input_data):
    """Nghe kênh riêng và kênh cũ để kiểm UUID notice sau commit và typed projection."""
    import re
    from concurrency_checks import SqlSession
    listener = SqlSession(lab.CONTAINER, lab.MIGRATOR, DATABASE, "READ COMMITTED")
    try:
        listener.send("LISTEN iot_rule_publication_outbox_v2; LISTEN iot_realtime_outbox_v1; COMMIT;\n\\echo PUB_LISTEN_READY")
        listener.wait_for("PUB_LISTEN_READY")
        run_test(binary, input_data, False, publication=True)
        listener.send("SELECT 1;\n\\echo PUB_NOTICES_DRAINED")
        listener.wait_for("PUB_NOTICES_DRAINED")
        code, output = listener.finish("UNLISTEN *;")
        if code:
            raise RuntimeError("RULE_PUBLICATION_LISTEN_EXIT")
        committed = verifier.sql("""SELECT outbox_event_id FROM public.outbox_events
            WHERE event_type='config.updated' AND payload_schema_version=2;""").stdout.split()
        notices = re.findall(r'Asynchronous notification "iot_rule_publication_outbox_v2" with payload "([0-9a-f-]+)"', output)
        legacy = re.findall(r'Asynchronous notification "iot_realtime_outbox_v1" with payload "([0-9a-f-]+)"', output)
        if sorted(notices) != sorted(committed) or len(notices) != 3 or set(committed) & set(legacy):
            raise RuntimeError("RULE_PUBLICATION_NOTICE_ISOLATION")
        vectors = source("rule_publication_projection_vectors.sql").replace("SET LOCAL ROLE iot_runtime", f"SET LOCAL ROLE {launcher.ROLE}")
        result = verifier.sql(vectors, role=lab.ADMIN)
        markers = [line for line in result.stdout.splitlines() if line.startswith(("PASS:", "FAIL:"))]
        if len(markers) != 4 or any(line.startswith("FAIL:") for line in markers):
            raise RuntimeError("RULE_PUBLICATION_PROJECTION_VECTORS "+str(markers))
        guard = source("rule_publication_guard_vectors.sql").replace("SET LOCAL ROLE iot_runtime", f"SET LOCAL ROLE {launcher.ROLE}")
        verifier.sql(guard, role=lab.ADMIN)
        print("PASS:030b_rule_only_guard_and_synthetic_restore_seal", flush=True)
        print("PASS:030b_owned_v2_notify_projection_and_legacy_isolation", flush=True)
    finally:
        listener.close()


def verify_suspend_lock_order():
    """Kiểm hai chiều chờ row lock mà không lấy slot sau Device hoặc giả lập broker proof."""
    from platform_concurrency import race

    verifier.sql("""INSERT INTO public.ingress_slots
        (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
        VALUES ('suspend-fixture','fixture_producer','fixture_consumer','fixture_control',
          '00000000-0000-4000-8000-000000000071',1,'00000000-0000-4000-8000-000000000072',
          clock_timestamp()+interval '1 hour',20,65536);""")
    local = f"""SELECT workspace_id FROM public.workspaces WHERE workspace_id='{fixture_id(101)}' FOR UPDATE;
        SELECT device_id FROM public.devices WHERE workspace_id='{fixture_id(101)}'
            AND device_id='{fixture_id(301)}' FOR UPDATE;"""
    ingress = "SELECT broker_slot FROM public.ingress_slots WHERE broker_slot='suspend-fixture' FOR UPDATE;\n" + local
    for statements in ((local, ingress), (ingress, local)):
        if any(result.returncode for result in race(verifier.sql, statements)):
            raise RuntimeError("DEVICE_SUSPEND_LOCK_ORDER")
    print("PASS:039_workspace_device_and_ingress_first_lock_interleavings", flush=True)


@contextmanager
def owned_rule_cluster():
    """Tạo cluster riêng có label và khôi phục namespace runner sau khi dọn đúng container."""
    previous = lab.CONTAINER
    lab.CONTAINER = f"ao-rule-draft-{uuid4().hex[:12]}"
    startup = (
        f"initdb -D {lab.DATA_DIRECTORY} -U {lab.ADMIN} --auth-local=trust --auth-host=reject "
        "--locale=C --encoding=UTF8 || exit 1; "
        f"exec postgres -D {lab.DATA_DIRECTORY} -c listen_addresses='' -c unix_socket_directories=/tmp"
    )
    container_id = None
    try:
        container_id = lab.docker(
            "run", "-d", "--name", lab.CONTAINER, "--network", "none", "--user", "postgres",
            "--label", f"ao.session={os.environ['AO_SESSION_ID']}", "--label", f"com.iot.database-purpose={lab.PURPOSE}",
            "--tmpfs", "/var/lib/postgresql/data", "--entrypoint", "/bin/sh", lab.IMAGE, "-c", startup,
        ).stdout.strip()
        for _ in range(90):
            if lab.docker("exec", lab.CONTAINER, "pg_isready", "-q", "-h", "/tmp", "-U", lab.ADMIN, check=False).returncode == 0:
                break
            sleep(.5)
        else:
            raise RuntimeError("RULE_FIXTURE_DB_READY")
        lab.inspect_lab()
        yield
    finally:
        try:
            if container_id is not None:
                lab.docker("rm", "-f", container_id)
                if lab.docker("inspect", container_id, check=False).returncode == 0:
                    raise RuntimeError("RULE_FIXTURE_CONTAINER_CLEANUP")
                print("PASS:owned_rule_fixture_pg_removed", flush=True)
        finally:
            lab.CONTAINER = previous


def verify_publication_cross_cluster_restore():
    """Restore schema và dữ liệu synthetic qua pg_dump --no-owner, giữ ACL và marker thật."""
    cluster = "SELECT system_identifier FROM pg_catalog.pg_control_system();"
    markers = """SELECT md5(string_agg(jsonb_build_array(workspace_id,rule_version_id,name_snapshot,
        publication_transaction_id::text,publication_cluster_id)::text,',' ORDER BY workspace_id,rule_version_id))
        FROM public.rule_versions;"""
    original_cluster = verifier.sql(cluster, role=lab.ADMIN).stdout.strip()
    original_markers = verifier.sql(markers).stdout.strip()
    dump = lab.docker("exec", lab.CONTAINER, "pg_dump", "-h", "/tmp", "-U", lab.MIGRATOR, "-d", DATABASE,
                      "--no-owner", "--schema=public", "--schema=migration_control").stdout
    with owned_rule_cluster():
        lab.bootstrap_database(DATABASE)
        verifier.sql(f"CREATE ROLE {launcher.ROLE} NOLOGIN NOSUPERUSER NOBYPASSRLS;", role=lab.ADMIN)
        # Reuse cách restore public catalog của verifier; không ghi generated bundle.
        result = verifier.sql(lab.prepare_restore_dump(dump), check=False)
        if result.returncode:
            raise RuntimeError("RULE_PUBLICATION_RESTORE_IMPORT")
        verifier.sql("GRANT USAGE ON SCHEMA public TO PUBLIC;\n" + verifier.TEMPLATE_GUARD_OWNER_HANDOFF
                     + verifier.RULE_PROJECTION_OWNER_HANDOFF + verifier.RULE_PUBLICATION_OWNER_HANDOFF)
        # Bỏ grant riêng của fixture trong transaction rollback để kiểm đúng allowlist canonical.
        check_sql(f"""BEGIN;
            SET LOCAL ROLE iot_rule_projection_owner;
            REVOKE EXECUTE ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) FROM {launcher.ROLE};
            RESET ROLE;
            {source("rule_realtime_projection_acl.sql")}
            ROLLBACK;""", "RULE_PROJECTION_RESTORED_ACL")
        if verifier.sql(cluster, role=lab.ADMIN).stdout.strip() == original_cluster:
            raise RuntimeError("RULE_PUBLICATION_RESTORE_NOT_INDEPENDENT")
        if verifier.sql(markers).stdout.strip() != original_markers:
            raise RuntimeError("RULE_PUBLICATION_RESTORE_MARKER_DRIFT")
        check_publication_guard_acl(2)
        check_sql(f"""SELECT pg_catalog.has_function_privilege('{launcher.ROLE}','pg_catalog.pg_control_system()','EXECUTE')
            AND EXISTS(SELECT FROM public.rule_versions
                WHERE publication_cluster_id<>(SELECT system_identifier FROM pg_catalog.pg_control_system()));""",
            "RULE_PUBLICATION_RESTORE_LEGACY_BUILTIN")
        vectors = source("rule_publication_restored_vectors.sql").replace("SET LOCAL ROLE iot_runtime", f"SET LOCAL ROLE {launcher.ROLE}")
        result = verifier.sql(vectors, role=lab.ADMIN)
        if result.stdout.strip() != "PASS:new_publication_uses_restored_cluster":
            raise RuntimeError("RULE_PUBLICATION_RESTORED_WRITER")
        print("PASS:030b_cross_cluster_no_owner_restore_acl_and_immutable_markers", flush=True)


def main():
    """Tạo engine pin không mạng cho session, chạy mode read/write và xác nhận cleanup."""
    parser = argparse.ArgumentParser(description="Run the FEAT-023 HTTP test against owned PostgreSQL.")
    parser.add_argument("binary", type=Path, nargs="?")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--evaluation", action="store_true")
    mode.add_argument("--threshold-schema", action="store_true")
    mode.add_argument("--threshold-provenance", action="store_true")
    mode.add_argument("--source-decision", action="store_true")
    mode.add_argument("--connectivity", action="store_true")
    mode.add_argument("--archive", action="store_true")
    mode.add_argument("--device-suspend", action="store_true")
    mode.add_argument("--rule-realtime", action="store_true")
    mode.add_argument("--rule-realtime-v2", action="store_true")
    mode.add_argument("--publication", action="store_true")
    mode.add_argument("--rule-lifecycle", action="store_true")
    mode.add_argument("--batch2b", action="store_true")
    args = parser.parse_args()
    if args.binary is None and not args.threshold_schema:
        parser.error("binary is required outside --threshold-schema")
    binary = args.binary.resolve(strict=True) if args.binary else None
    run_id = uuid4()
    lab.PURPOSE = "iot-rule-draft-023-http-test"
    password = secrets.token_hex(32)
    tokens = [secrets.token_hex(32) for _ in range(4 if args.batch2b else 3)]
    with TemporaryDirectory(prefix="ao-rule-http-") as docker_config:
        lab.DOCKER_CLI_CONFIG = Path(docker_config)
        with owned_rule_cluster():
            rule_socket = args.rule_realtime or args.rule_realtime_v2
            publication = args.publication or args.rule_realtime_v2 or args.rule_lifecycle
            provision(args.write or args.batch2b, password, tokens, run_id, args.evaluation or args.source_decision, args.threshold_schema, args.connectivity, args.archive, rule_socket, publication, args.threshold_provenance, args.device_suspend, args.batch2b)
            if args.source_decision:
                provision_source_decision()
            if not args.threshold_schema:
                use_bridge(binary, password, tokens, args.write, args.evaluation, args.connectivity, args.archive, rule_socket, publication, args.threshold_provenance, args.device_suspend, args.source_decision, args.rule_lifecycle, args.batch2b)
            if args.publication:
                verify_publication_cross_cluster_restore()


if __name__ == "__main__":
    main()
