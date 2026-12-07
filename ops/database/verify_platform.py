"""Áp và kiểm PostgreSQL thật trên một DB cố định; không tạo DB test/restore rải rác."""

import argparse
import hashlib
import json
import re
from datetime import datetime, timezone
from pathlib import Path

import verify_database as lab
import platform_concurrency
import schema_documentation as documentation
import sql_source_documentation as source_documentation
import publication_checks
from concurrency_checks import SqlSession


DATABASE = "iot_platform_lab"
ROOT = Path(__file__).resolve().parents[2]
MIGRATIONS = ROOT / "backend/migrations/platform"
TEST_ROOT = ROOT / "backend/tests/database/platform"
TEMPLATE_GUARD_MIGRATION_NAME = "0026_template_publication_guard.sql"
RULE_PROJECTION_MIGRATION_NAME = "0038_rule_realtime_projection.sql"
RULE_PUBLICATION_MIGRATION_NAME = "0045_rule_inactive_publication.sql"
DEVICE_SUSPEND_MIGRATION_NAME = "0047_device_suspend_intent.sql"
SOURCE_NAMES = (
    "0001_identity.sql", "0002_devices.sql", "0003_automation.sql", "0004_events.sql",
    "0005_mobile.sql", "0006_integrations.sql", "0007_guards.sql",
    "0008_delivery_integrity.sql", "0009_operations.sql", "0010_operation_boundaries.sql",
    "0011_final_integrity.sql", "0012_schema_comments.sql", "0013_publication_integrity.sql",
    "0014_audit_ingestion.sql",
    "0015_audit_retention.sql",
    "0016_invitation_revision.sql",
    "0017_outbox_lease_clock.sql",
    "0018_channel_kind.sql",
    "0019_device_registration.sql",
    "0020_auth_ios_client.sql",
    "0021_password_change_attempt_buckets.sql",
    "0023_provisioning_poll_metadata.sql",
    "0024_template_stream_defaults.sql",
    "0025_template_source_revision.sql",
    TEMPLATE_GUARD_MIGRATION_NAME,
    "0027_workspace_ota_quota.sql",
    "0028_device_metadata.sql",
    "0029_invitation_expired_revoke.sql",
    "0030_dashboard_cas.sql",
    "0031_realtime_outbox.sql",
    "0032_authenticated_ingress.sql",
    "0033_ingress_connection_lifecycle.sql",
    "0034_ingress_presence_activity.sql",
    "0035_rule_publication_metadata.sql",
    "0036_command_final_attempt.sql",
    "0037_rule_threshold_receipts.sql",
    RULE_PROJECTION_MIGRATION_NAME,
    "0041_profile_preferences_backfill.sql",
    "0042_push_installation_registration.sql",
    "0043_batch3_read_provenance.sql",
    "0044_push_dispatch_fences.sql",
    RULE_PUBLICATION_MIGRATION_NAME,
    "0046_rule_calendar_profile.sql",
    DEVICE_SUSPEND_MIGRATION_NAME,
    "0053_rule_execution_history.sql",
    "0054_event_commit_targets.sql",
    "0055_rule_runtime_admission.sql",
    "0056_automation_command_lease.sql",
    "0057_batch2b_private_realtime.sql",
)
# Các view/check dùng cùng search_path để regclass/regprocedure không drift do pg_dump reset.
FINGERPRINT = "SET search_path=public,pg_catalog;\n" + (
    ROOT / "backend/migrations/runner/fingerprint.sql"
).read_text(encoding="utf-8") + """
SELECT md5(string_agg(viewname||':'||definition,E'\n' ORDER BY viewname))
FROM pg_views WHERE schemaname='public';
""" + documentation.COMMENTS_FINGERPRINT_SQL
# Column ACL và view ACL phải được giữ qua restore, không chỉ table ACL ở fingerprint lịch sử.
FINGERPRINT += """
WITH entries(entry) AS (
 SELECT relation.oid::regclass::text||':'||attribute.attname||':'||acl.grantor::regrole::text||':'||
  CASE WHEN acl.grantee=0 THEN 'PUBLIC' ELSE acl.grantee::regrole::text END||':'||acl.privilege_type||':'||acl.is_grantable
 FROM pg_class relation JOIN pg_attribute attribute ON attribute.attrelid=relation.oid
 CROSS JOIN LATERAL aclexplode(attribute.attacl) acl
 WHERE relation.relnamespace IN ('public'::regnamespace,'migration_control'::regnamespace) AND attribute.attnum>0 AND NOT attribute.attisdropped
 UNION ALL
 SELECT relation.oid::regclass::text||':view:'||acl.grantor::regrole::text||':'||
  CASE WHEN acl.grantee=0 THEN 'PUBLIC' ELSE acl.grantee::regrole::text END||':'||acl.privilege_type||':'||acl.is_grantable
 FROM pg_class relation CROSS JOIN LATERAL aclexplode(coalesce(relation.relacl,acldefault('r',relation.relowner))) acl
 WHERE relation.relnamespace='public'::regnamespace AND relation.relkind='v'
)
SELECT md5(coalesce(string_agg(entry,E'\\n' ORDER BY entry),'')) FROM entries;
"""
# pg_dump --no-owner áp cho các object khác; chuyển riêng guard sau khi nạp trigger/ACL.
TEMPLATE_GUARD_OWNER_HANDOFF = """
/* Chuyển owner riêng sau restore; CREATE chỉ tồn tại trong transaction restore. */
GRANT CREATE ON SCHEMA public TO iot_template_guard_owner;
ALTER FUNCTION public.enforce_template_published_child_insert() OWNER TO iot_template_guard_owner;
REVOKE CREATE ON SCHEMA public FROM iot_template_guard_owner;
"""
# Khôi phục đúng owner và grantor của routine SECURITY DEFINER khi dump bỏ owner.
RULE_PROJECTION_OWNER_HANDOFF = """
GRANT CREATE ON SCHEMA public TO iot_rule_projection_owner;
ALTER FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) OWNER TO iot_rule_projection_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_projection_owner;
"""
RULE_PUBLICATION_OWNER_HANDOFF = """
/* Khôi phục hai owner sau pg_dump --no-owner, giữ quyền CREATE trong transaction restore. */
GRANT CREATE ON SCHEMA public TO iot_rule_projection_owner, iot_rule_publication_guard_owner;
ALTER FUNCTION public.read_rule_publication_outbox_v2(uuid,uuid) OWNER TO iot_rule_projection_owner;
ALTER FUNCTION public.stamp_rule_publication_guard() OWNER TO iot_rule_publication_guard_owner;
ALTER FUNCTION public.seal_rule_publication_child_guard() OWNER TO iot_rule_publication_guard_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_projection_owner, iot_rule_publication_guard_owner;
"""
EMPTY_GUARD = """
/* Chỉ kiểm có hàng; không đọc/in verifier, token hoặc dữ liệu người dùng. */
DO $$ DECLARE relation record; populated boolean; BEGIN
 FOR relation IN SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename LOOP
  EXECUTE format('LOCK TABLE public.%I IN ACCESS EXCLUSIVE MODE',relation.tablename);
  EXECUTE format('SELECT EXISTS(SELECT 1 FROM public.%I)',relation.tablename) INTO populated;
  IF populated THEN RAISE EXCEPTION 'Platform database has application rows; refusing verification'; END IF;
 END LOOP;
END $$;
"""


# Migration list cố định; file thiếu là lỗi, không âm thầm bỏ slice chưa có.
def sources():
    """Output: toàn bộ baseline có thứ tự. Errors: FileNotFoundError khi thiếu file canonical."""
    paths = tuple(MIGRATIONS / name for name in SOURCE_NAMES)
    for path in paths:
        if not path.is_file():
            raise FileNotFoundError(path)
    return tuple(source_documentation.executable_source(path) for path in paths)


# Boundary chỉ một DB; không nhận connection string hoặc namespace restore từ caller.
def sql(statement, database=DATABASE, check=True, role=lab.MIGRATOR):
    """Chạy SQL nguồn cố định qua psql stdin để kiểm engine thật.
    Input
    Param: statement — SQL nội bộ/fixture tổng hợp; không input người dùng.
    Param: database — chỉ chấp nhận DATABASE canonical.
    Param: check — yêu cầu raise khi psql lỗi.
    Param: role — role trong allowlist launcher.
    Output: CompletedProcess; Errors: ValueError nếu khác DB, RuntimeError nếu SQL lỗi.
    """
    if database != DATABASE:
        raise ValueError("Only the canonical platform database is permitted")
    return lab.sql(statement, database=database, check=check, role=role)


# Runner dùng checksum byte gốc và version tường minh, không sửa history đã commit.
def migration_identity(path):
    """Input
    Param: path — file canonical được sources chọn.
    Output: version và SHA256 để bind qua literal psql.
    """
    return "platform-" + path.stem.replace("_", "-"), hashlib.sha256(path.read_bytes()).hexdigest()


def run_migration(path, check=True):
    """Chạy một migration để DDL và ledger cùng transaction.
    Input
    Param: path — nguồn canonical do sources chọn.
    Param: check — yêu cầu raise khi runner lỗi; tắt để kiểm SQLSTATE trong fixture.
    Output: CompletedProcess và checksum của nguồn canonical.
    """
    version, checksum = migration_identity(path)
    script = lab.migration_script(path.read_text(encoding="utf-8"), checksum, version)
    result = lab.sql("\\set VERBOSITY verbose\n" + script, database=DATABASE, check=check,
                     variables=(("migration_version", version), ("migration_checksum", checksum)))
    return result, checksum


# Mỗi version atomic với ledger, khóa chung với auth runner nhưng target DB cố định.
def apply():
    """Output: trạng thái/hash từng migration. Side effects: áp forward DDL chưa có; drift fail."""
    results = {}
    for path in sources():
        result, checksum = run_migration(path)
        results[path.name] = {"status": result.stdout.strip(), "sha256": checksum}
    return results


# Giữ role chưa commit để chứng minh bootstrap thứ hai chờ đúng khóa của runner.
def verify_template_guard_bootstrap():
    """Kiểm hai phiên cluster admin trên lab 0025 dùng một lần, chưa có guard owner.

    Output: PASS khi cả hai bootstrap thành công và contender chờ khóa migration.
    Side effects: tạo và giữ role đã duyệt cho lần áp 0026 tiếp theo.
    Errors: RuntimeError khi baseline, khóa hoặc kết quả bootstrap không đúng.
    """
    role_sql = (lab.MIGRATION_ROOT / "lab/template_guard_role.sql").read_text(encoding="utf-8")
    first = second = None
    try:
        first = SqlSession(lab.CONTAINER, lab.ADMIN, DATABASE, "READ COMMITTED")
        # Chỉ chạy trên baseline 0025 chưa có role, để cả hai phiên đi qua đường bootstrap thật.
        first.send("""SELECT to_regrole('iot_template_guard_owner') IS NULL
            AND EXISTS (SELECT FROM migration_control.applied_migrations
                        WHERE version = 'platform-0025-template-source-revision')
            AND NOT EXISTS (SELECT FROM migration_control.applied_migrations
                            WHERE version = 'platform-0026-template-publication-guard') AS baseline \\gset
            \\echo GUARD_BASELINE :baseline""")
        if first.wait_for("GUARD_BASELINE ") != "GUARD_BASELINE t":
            raise RuntimeError("Expected a disposable 0025 lab without the guard owner")
        second = SqlSession(lab.CONTAINER, lab.ADMIN, DATABASE, "READ COMMITTED")
        first.send(role_sql + "\n\\echo GUARD_CREATED")
        first.wait_for("GUARD_CREATED")
        second.send(role_sql)
        # Dùng chính phiên giữ khóa làm observer; PID lấy từ backend và đã chuyển sang int.
        # Chờ tối đa 5 giây để còn dư thời gian trước lock_timeout 10 giây của SqlSession.
        first.send(f"""DO $$
        DECLARE deadline timestamptz := clock_timestamp() + interval '5 seconds';
        BEGIN
            WHILE NOT pg_backend_pid() = ANY(pg_blocking_pids({second.backend_pid})) LOOP
                IF clock_timestamp() >= deadline THEN
                    RAISE EXCEPTION 'Second guard bootstrap did not wait for the first';
                END IF;
                PERFORM pg_sleep(0.05);
            END LOOP;
        END $$;
        SELECT coalesce((SELECT locktype = 'advisory' AND classid = 17001
                                AND objid = 1 AND objsubid = 2 AND mode = 'ExclusiveLock'
                         FROM pg_locks WHERE pid = {second.backend_pid} AND NOT granted), false)
            AS waits_for_migration_lock \\gset
        \\echo GUARD_WAIT :waits_for_migration_lock""")
        waiter = first.wait_for("GUARD_WAIT ")
        first_status, first_output = first.finish()
        second_status, second_output = second.finish()
        if waiter != "GUARD_WAIT t" or first_status or second_status:
            raise RuntimeError(f"Concurrent guard bootstrap failed ({waiter}): {first_output}{second_output}")
        return "PASS:concurrent_template_guard_bootstrap_from_0025"
    finally:
        if first is not None:
            first.close()
        if second is not None:
            second.close()


# Một file psql đầy đủ numbered migrations và ledger; rerun cùng checksum không tạo object lầnhai.
def bundle_sql(*, migration_sources=None):
    """Dựng SQL tổng hợp có target guard và ledger từ tập migration có thứ tự.

    Input: migration_sources là executable sources của fixture, mặc định lấy danh sách canonical.
    Output: psql script có transaction/version/checksum, không credential hoặc seed.
    """
    sections = ["""/* Bản tổng hợp database toàn hệ thống; sinh từ numbered migrations, không sửa tay.
 * Chỉ chạy trên iot_platform_lab bằng iot_migrator sau bootstrap role/database.
 * Không chạy nối tiếp schema.sql; file này có ledger và chạy lại an toàn theo checksum.
 */
\\set ON_ERROR_STOP on
SELECT current_database()='iot_platform_lab' AS target_matches \\gset
\\if :target_matches
\\else
DO $$ BEGIN RAISE EXCEPTION 'Wrong canonical database target'; END $$;
\\endif
"""]
    for path in sources() if migration_sources is None else migration_sources:
        version, checksum = migration_identity(path)
        sections.append(f"\\set migration_version {version}\n\\set migration_checksum {checksum}\n")
        sections.append(lab.migration_script(path.read_text(encoding="utf-8"), checksum, version))
    return "\n".join(sections)


# Fixture source tự bọc BEGIN; luôn ép deferred checks trước ROLLBACK để không che lỗi commit.
def verify_sql():
    """Output: mọi ca PASS trên engine thật. Side effects: chỉ fixture transaction luôn rollback."""
    prefix = (TEST_ROOT / "fixture.sql").read_text(encoding="utf-8") + (TEST_ROOT / "domain_fixture.sql").read_text(encoding="utf-8")
    results = []
    for path in sorted(TEST_ROOT.glob("[0-9]*.sql")):
        # Chỉ ACL harness được SET ROLE runtime để kiểm quyền thật; domain suites vẫn chạy migrator không superuser.
        role = lab.ADMIN if path.name == "0011_audit_ingestion.sql" else lab.MIGRATOR
        output = sql(prefix + path.read_text(encoding="utf-8") + "\nSET CONSTRAINTS ALL IMMEDIATE;\nROLLBACK;", role=role).stdout
        results.extend(line for line in output.splitlines() if line)
    # Admin chỉ dựng fixture và đổi session authorization sang runtime; mọi quyền thử nghiệm rollback.
    guard_test = (TEST_ROOT / "template_guard_acl.sql").read_text(encoding="utf-8")
    output = sql(prefix + guard_test + "\nSET CONSTRAINTS ALL IMMEDIATE;\nROLLBACK;", role=lab.ADMIN).stdout
    results.extend(line for line in output.splitlines() if line)
    lab.validate_sql_results(results)
    return results


def read_catalog_grains():
    """Đọc bản chiếu grain từ checkout và trả provenance cho manifest/evidence.

    Output: cặp mapping table→grain và thông tin đường dẫn, SHA-256 của bản chiếu
    theo LF cùng SHA-256 của catalog thiết kế nguồn.
    Errors: lỗi đọc/parse hoặc ValueError nếu metadata thiếu provenance hay grain.
    """
    relative_path = "ops/database/schema-catalog-grains.json"
    content = (ROOT / relative_path).read_bytes()
    metadata = json.loads(content)
    if not isinstance(metadata, dict) or set(metadata) != {"source", "grains"}:
        raise ValueError("Invalid catalog projection metadata")
    source = metadata["source"]
    if (
        not isinstance(source, dict)
        or set(source) != {"path", "sha256"}
        or source["path"] != "docs/plan/database/schema-catalog.md"
        or not isinstance(source["sha256"], str)
        or not re.fullmatch(r"[0-9a-f]{64}", source["sha256"])
    ):
        raise ValueError("Invalid catalog source provenance")
    grains = metadata["grains"]
    if not isinstance(grains, dict) or not grains or any(
        not re.fullmatch(r"[a-z_]+", table) or not isinstance(grain, str) or not grain.strip()
        for table, grain in grains.items()
    ):
        raise ValueError("Invalid catalog table or grain")

    # Chuẩn hóa EOL của bản chiếu để hash không phụ thuộc cấu hình checkout Git.
    return grains, {
        "path": relative_path,
        "sha256": hashlib.sha256(content.replace(b"\r\n", b"\n")).hexdigest(),
        "source": source,
    }


# Chỉ metadata schema, không SELECT row ứng dụng, snapshot không chứa khóa hoặc dữ liệu.
def schema_manifest():
    """Output: data dictionary cột/constraint/index và coverage catalog. Errors: RuntimeError khi thiếu bảng."""
    query = """SELECT jsonb_build_object(
     'tables',(SELECT jsonb_agg(jsonb_build_object('name',table_row.tablename,
      'description',obj_description(format('public.%I',table_row.tablename)::regclass,'pg_class'),
      'columns',(SELECT jsonb_agg(jsonb_build_object('name',column_name,'type',data_type,'nullable',is_nullable,'default',column_default,
       'description',col_description(format('public.%I',table_row.tablename)::regclass,ordinal_position)) ORDER BY ordinal_position)
       FROM information_schema.columns WHERE table_schema='public' AND table_name=table_row.tablename),
      'constraints',(SELECT jsonb_agg(jsonb_build_object('name',conname,'type',contype,'definition',pg_get_constraintdef(oid)) ORDER BY conname)
       FROM pg_constraint WHERE conrelid=format('public.%I',table_row.tablename)::regclass),
      'indexes',(SELECT jsonb_agg(jsonb_build_object('name',indexname,'definition',indexdef) ORDER BY indexname) FROM pg_indexes WHERE schemaname='public' AND tablename=table_row.tablename)) ORDER BY table_row.tablename)
      FROM pg_tables table_row WHERE schemaname='public'),
     'views',(SELECT jsonb_agg(jsonb_build_object('name',viewname,'definition',definition) ORDER BY viewname) FROM pg_views WHERE schemaname='public'),
     'function_count',(SELECT count(*) FROM pg_proc WHERE pronamespace='public'::regnamespace),
     'trigger_count',(SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgrelid IN(SELECT oid FROM pg_class WHERE relnamespace='public'::regnamespace)));
    """
    manifest = json.loads(sql(query).stdout)
    # Ledger cũng cần type/default/key để bản schema giải thích từng cột, chỉ đọc pg_catalog metadata.
    manifest["internal_tables"]=json.loads(sql("""SELECT coalesce(jsonb_agg(jsonb_build_object('name',relation.tablename,
      'description',obj_description(format('migration_control.%I',relation.tablename)::regclass,'pg_class'),
      'columns',(SELECT jsonb_agg(jsonb_build_object('name',column_name,'type',data_type,'nullable',is_nullable,'default',column_default,
        'description',col_description(format('migration_control.%I',relation.tablename)::regclass,ordinal_position)) ORDER BY ordinal_position)
        FROM information_schema.columns WHERE table_schema='migration_control' AND table_name=relation.tablename),
      'constraints',(SELECT jsonb_agg(jsonb_build_object('name',conname,'type',contype,'definition',pg_get_constraintdef(oid)) ORDER BY conname)
        FROM pg_constraint WHERE conrelid=format('migration_control.%I',relation.tablename)::regclass)) ORDER BY relation.tablename),'[]')
      FROM pg_tables relation WHERE relation.schemaname='migration_control';""").stdout)
    actual = {table["name"] for table in manifest["tables"]}
    declared = set()
    for path in sources():
        declared.update(re.findall(r"CREATE TABLE (?:public\.)?([a-z_]+)\s*\(", path.read_text(encoding="utf-8")))
    grains, catalog_input = read_catalog_grains()
    expected = set(grains) | {"rule_draft_references"}
    if actual != declared or expected - actual:
        raise RuntimeError(f"Schema coverage mismatch: catalog missing={sorted(expected-actual)}, DDL drift={sorted(actual^declared)}")
    manifest.update(database=DATABASE, table_count=len(actual), catalog_table_count=len(expected),
                    catalog_missing=[], extra_relations=sorted(actual-expected), catalog_input=catalog_input)
    for table in manifest["tables"]:
        table["grain"] = grains.get(table["name"], {
            "rule_draft_references": "một resource reference trong AST/trigger/action draft",
            "template_draft_enum_values": "một literal ENUM trong stream draft",
            "template_draft_capabilities": "một capability của stream draft",
            "datastream_enum_values": "một literal ENUM trong stream đã publish",
            "datastream_capabilities": "một capability của stream đã publish",
            "ingress_slots": "một broker slot có lease, prefix và consumer được cấp quyền",
            "ingress_journal": "một bản ghi trong prefix của broker slot, term và incarnation",
            "ingress_device_authority": "một fence hiện hành của thiết bị trong workspace",
            "ingress_issuer_bindings": "một credential generation đã readback theo workspace và thiết bị",
            "command_final_attempts": "một final claim theo workspace và Command",
            "execution_history_late_evidence": "một evidence đến trễ thuộc action trong execution history",
            "event_episode_clears": "một lần clear của episode theo tenant",
            "event_webhook_targets": "một đích webhook đóng băng trong occurrence",
            "rule_rate_admissions": "một lần admission của trigger hoặc command phải đếm",
        }.get(table["name"], "")).strip()
        nonnull = {column["name"] for column in table["columns"] if column["nullable"] == "NO"}
        keys = []
        for constraint in table["constraints"]:
            match = re.match(r"(?:PRIMARY KEY|UNIQUE) \(([^)]+)\)", constraint["definition"])
            if match:
                columns = tuple(column.strip() for column in match[1].split(","))
                if set(columns) <= nonnull:
                    keys.append(columns)
        table["candidate_keys_under_declared_constraints"] = [list(key) for key in keys if not any(set(other) < set(key) for other in keys)]
        if not table["grain"] or not table["candidate_keys_under_declared_constraints"]:
            raise RuntimeError("Relation lacks grain or declared candidate key: " + table["name"])
    return manifest


# Worksheet khóa/FD ghi rõ namespace/TTL/projection ngoại lệ, không tự chứng nhận BCNF bằng UUID.
def relation_worksheet(manifest):
    """Input
    Param: manifest — metadata cùng grain/candidate keys đã đối chiếu catalog.
    Output: Markdown dictionary cho89 relation, phân biệt FD được constraint chứng minh và giả định.
    """
    lines = ["# Relation worksheet của database canonical", "",
             "Sinh từ catalog và metadata PostgreSQL thật. Cột/type/NULL/default/FK/index đầy đủ ở [manifest.json](manifest.json).",
             "Candidate key dưới đây là PK/UK NOT NULL tối thiểu theo constraints đã khai; partial/nullable unique là key có điều kiện, xem index manifest.",
             "Với mỗi key K, K+ bằng toàn bộ thuộc tính relation dưới FD K→A do uniqueness thực thi. Đây là closure theo FD đã khai, không chứng minh không có business FD khác.",
             "Không chứng nhận mọi bảng đạt BCNF/4NF: namespace, pin, binding, fixed TTL và snapshot/projection có redundancy được liệt kê. AST/presentation/result là document có schema riêng, validator backend vẫn phải kiểm references/shape.", ""]
    for table in manifest["tables"]:
        columns = {column["name"] for column in table["columns"]}
        lines.extend(["## " + table["name"], "", "Grain: " + table["grain"] + ".",
                      "Khóa tối thiểu theo constraints: " + "; ".join("(" + ", ".join(key) + ")" for key in table["candidate_keys_under_declared_constraints"]) + ".",
                      "Thuộc tính: " + ", ".join(column["name"] for column in table["columns"]) + "."])
        exceptions = []
        if "workspace_id" in columns and "device_id" in columns:
            exceptions.append("device_id→workspace_id theo global device registry; workspace lặp có chủ đích để composite FK bảo vệ tenant")
        if "workspace_id" in columns and "api_key_id" in columns:
            exceptions.append("api_key_id→workspace_id theo global key lookup; supporting scoped UK không phải key tối thiểu mới")
        if "rule_version_id" in columns and "rule_id" in columns and table["name"] != "rule_versions":
            exceptions.append("(workspace_id,rule_version_id)→rule_id; bản sao rule binding được composite FK kiểm")
        if "rule_execution_id" in columns and "rule_version_id" in columns and table["name"] != "rule_executions":
            exceptions.append("execution→version trong cùng workspace; version copy phục vụ FK action/version")
        if "session_id" in columns and ("user_id" in columns or "actor_user_id" in columns):
            exceptions.append("session_id→principal với nhánh session không NULL; composite FK giữ binding")
        if "expires_at" in columns:
            exceptions.append("expires_at là deadline lưu bền vững theo policy của aggregate; TTL cố định được CHECK, expiry theo clock vẫn phải kiểm tại admission")
        if table["name"] == "telemetry_points":
            exceptions.append("envelope→device/observed_at/event_at là partial dependency có chủ đích theo Core33; trigger null-safe kiểm authority, không gắn nhãn2NF/3NF thuần")
        if table["name"] in ("push_deliveries", "webhook_deliveries", "rule_execution_snapshots", "execution_actuator_snapshots", "ota_jobs"):
            exceptions.append("snapshot immutable ghi sự thật tại admission, không đồng bộ theo current mutable resource; authority/runtime fence không thay history")
        lines.append("FD/ngoại lệ: " + ("; ".join(exceptions) + "." if exceptions else "các candidate key→thuộc tính còn lại; business FD bổ sung phải review trước đổi schema."))
        lines.append("Delete/NULL: mặc định NO ACTION/RESTRICT; optional FK dùng MATCH SIMPLE và CHECK shape khi cần, chi tiết từng constraint ở manifest. Không cascade lifecycle thành xóa lịch sử.")
        lines.append("")
    return "\n".join(lines)


# Reset schema chỉ nằm trong transaction và được rollback; DB phải trống, không DB test mới.
def temporary_schema_prefix():
    """Output: SQL giữ lock và guard dữ liệu trước dựng schema tạm. Không COMMIT prefix này."""
    return "BEGIN; SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='30s';\n" + EMPTY_GUARD + """
DROP SCHEMA public CASCADE;
DROP SCHEMA migration_control CASCADE;
"""


def template_guard_catalog_check():
    """Trả SQL kiểm owner, ACL và binding trên schema chính, dựng sạch và restore."""
    return """
DO $$
DECLARE
    guard_owner oid := 'iot_template_guard_owner'::regrole;
    guard_function oid := 'public.enforce_template_published_child_insert()'::regprocedure;
BEGIN
    -- Kiểm trực tiếp pg_proc vì chức năng SECURITY DEFINER phụ thuộc chính xác vào owner.
    IF NOT EXISTS (SELECT FROM pg_proc WHERE oid = guard_function AND proowner = guard_owner
                   AND prosecdef AND proconfig = ARRAY['search_path=pg_catalog, pg_temp'])
       OR (SELECT count(*) FROM pg_proc CROSS JOIN LATERAL aclexplode(proacl) AS acl
           WHERE oid = guard_function) <> 1
       OR NOT EXISTS (
           SELECT FROM pg_proc CROSS JOIN LATERAL aclexplode(proacl) AS acl
           WHERE oid = guard_function AND acl.grantee = guard_owner AND acl.grantor = guard_owner
             AND acl.privilege_type = 'EXECUTE' AND NOT acl.is_grantable
       )
       OR (SELECT array_agg(tgrelid ORDER BY tgrelid) FROM pg_trigger WHERE tgfoid = guard_function)
           IS DISTINCT FROM (SELECT array_agg(relation::oid ORDER BY relation::oid)
             FROM unnest(ARRAY['public.datastream_definitions'::regclass,
                               'public.datastream_enum_values'::regclass,
                               'public.datastream_capabilities'::regclass]) AS relation)
       OR EXISTS (SELECT FROM pg_trigger WHERE tgfoid = guard_function
                  AND (tgname <> 'tr_published_child' OR tgtype <> 7 OR tgargs <> ''::bytea
                       OR tgenabled <> 'O' OR tgisinternal OR tgqual IS NOT NULL)) THEN
        RAISE EXCEPTION 'Template guard owner, ACL or trigger binding differs';
    END IF;

    -- Kiểm quyền ngoài SELECT và đường SET/EXECUTE của các lane ứng dụng/inspection.
    IF NOT has_schema_privilege(guard_owner, 'public', 'USAGE')
       OR has_schema_privilege(guard_owner, 'public', 'CREATE,USAGE WITH GRANT OPTION')
       OR has_table_privilege(guard_owner, 'public.template_versions',
                              'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege(guard_owner, 'public.template_versions',
                                   'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
       OR EXISTS (
           SELECT FROM pg_roles WHERE rolname IN ('iot_runtime', 'iot_dbeaver_reader', 'iot_repository_probe')
             AND (has_function_privilege(oid, guard_function, 'EXECUTE')
                  OR pg_has_role(oid, guard_owner, 'MEMBER'))
       )
       OR pg_has_role('iot_migrator', guard_owner, 'USAGE') THEN
        RAISE EXCEPTION 'Template guard effective authority differs';
    END IF;
END $$;
""" + template_guard_assertion("template_guard_parent_acl")


# Kiểm clean DDL cùng DB, không lưu reset vì transaction rollback cả schema/data/ACL.
COMMAND_ATTEMPT_CATALOG_CHECK = """
DO $command_attempt_acl$
BEGIN
    IF (SELECT relowner::regrole::text FROM pg_catalog.pg_class
        WHERE oid='public.command_final_attempts'::regclass) IS DISTINCT FROM 'iot_migrator'
       OR pg_catalog.pg_has_role('iot_runtime','iot_migrator','MEMBER')
       OR pg_catalog.has_any_column_privilege('iot_runtime','public.command_final_attempts','SELECT,INSERT,UPDATE')
       OR pg_catalog.has_table_privilege('iot_runtime','public.command_final_attempts',
          'DELETE,TRUNCATE,REFERENCES,TRIGGER')
       OR pg_catalog.has_column_privilege('iot_runtime','public.command_resolutions','resolution_reason','SELECT,INSERT,UPDATE')
    THEN RAISE EXCEPTION 'Unexpected command attempt or resolution owner/ACL';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname='iot_dbeaver_reader') THEN
        IF pg_catalog.pg_has_role('iot_dbeaver_reader','iot_migrator','MEMBER')
           OR pg_catalog.has_any_column_privilege('iot_dbeaver_reader','public.command_final_attempts','SELECT,INSERT,UPDATE')
           OR pg_catalog.has_table_privilege('iot_dbeaver_reader','public.command_final_attempts',
              'DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR pg_catalog.has_column_privilege('iot_dbeaver_reader','public.command_resolutions','resolution_reason','SELECT')
        THEN RAISE EXCEPTION 'Inspection role can access protected command lineage';
        END IF;
    END IF;
END $command_attempt_acl$;
"""


def verify_clean_schema(expected_fingerprint, inspection_policy=""):
    """Input
    Param: expected_fingerprint — metadata engine đang có.
    Param: inspection_policy — quyền inspection đã được cấp, tái dựng sau numbered DDL để giữ ACL.
    Output: PASS khi dựng sạch đủ DDL/ledger khớp; Errors: RuntimeError nếu drift.
    """
    script = temporary_schema_prefix() + "CREATE SCHEMA public AUTHORIZATION pg_database_owner; GRANT USAGE ON SCHEMA public TO PUBLIC;\n"
    script += (ROOT / "backend/migrations/runner/ledger.sql").read_text(encoding="utf-8")
    for path in sources():
        script += path.read_text(encoding="utf-8") + "\n"
    script += inspection_policy + template_guard_catalog_check() + COMMAND_ATTEMPT_CATALOG_CHECK
    output = sql(script + FINGERPRINT + "\nROLLBACK;").stdout.strip()
    if output != expected_fingerprint:
        raise RuntimeError(f"Clean DDL fingerprint differs: {output} vs {expected_fingerprint}")
    return "PASS:clean_ddl_same_database_rollback"


def template_guard_assertion(block_name):
    """Trích assertion 0026 để kiểm cùng chính sách khi apply, restore và đối chiếu catalog.
    Input
    Param: block_name — tên dollar quote cố định của khối assertion trong migration.
    Output: SQL có thể chạy trong transaction. Errors: RuntimeError nếu thiếu khối nguồn.
    """
    return migration_assertion(TEMPLATE_GUARD_MIGRATION_NAME, block_name)


def migration_assertion(migration_name, block_name):
    """Dùng lại rào quyền của migration khi snapshot dựng schema mà không áp ledger.

    Input
    Param: migration_name — tệp migration nguồn đã đăng ký.
    Param: block_name — dollar quote cố định của rào quyền.
    Output: khối SQL cùng rào quyền gốc.
    Errors: RuntimeError nếu khối nguồn không tồn tại.
    """
    migration = (MIGRATIONS / migration_name).read_text(encoding="utf-8")
    tag = re.escape(f"${block_name}$")
    match = re.search(rf"(?ms)^DO {tag}\n.*?^END {tag};$", migration)
    if not match:
        raise RuntimeError(f"Assertion missing from {migration_name}: {block_name}")
    return match[0] + "\n"


# Dump chỉ schema/ACL; không account/hash/ciphertext hoặc ledger rows thật đi vào artifact.
def snapshot_sql():
    """Output: schema-only PostgreSQL17 dump. Side effects: chỉ đọc metadata qua pg_dump trong container."""
    snapshot = lab.docker("exec", lab.CONTAINER, "pg_dump", "-h", "/tmp", "-U", lab.MIGRATOR,
                          "-d", DATABASE, "--schema-only", "--no-owner", "--schema=public", "--schema=migration_control").stdout
    # pg_dump bỏ ACL mặc định của public; dựng schema mới phải khôi phục USAGE giống initdb.
    snapshot = snapshot.replace("CREATE SCHEMA public;", "CREATE SCHEMA IF NOT EXISTS public AUTHORIZATION pg_database_owner;")
    # Giữ chú thích nguồn cho index 0025 và guard mới vì pg_dump bỏ comment ngoài catalog.
    snapshot = snapshot.replace(
        "CREATE UNIQUE INDEX ux_template_versions_source_revision ",
        "-- Một revision đã biết chỉ xuất bản một lần trong mỗi workspace và family.\n"
        "CREATE UNIQUE INDEX ux_template_versions_source_revision ",
    ).replace(
        "CREATE FUNCTION public.enforce_template_published_child_insert()",
        "-- Kiểm marker của đúng workspace/version trước khi chấp nhận child trong cùng transaction.\n"
        "CREATE FUNCTION public.enforce_template_published_child_insert()",
    )
    return (snapshot + "\n/* Khôi phục ACL mặc định public mà pg_dump có thể lược bỏ. */\n"
            "GRANT USAGE ON SCHEMA public TO PUBLIC;\n" + TEMPLATE_GUARD_OWNER_HANDOFF
            + template_guard_assertion("template_guard_function_acl") + "\n"
            + template_guard_assertion("template_guard_parent_acl") + "\n"
            + migration_assertion(RULE_PROJECTION_MIGRATION_NAME, "rule_projection_owner")
            + RULE_PROJECTION_OWNER_HANDOFF
            + migration_assertion(RULE_PROJECTION_MIGRATION_NAME, "rule_projection_acl")
            + migration_assertion(RULE_PUBLICATION_MIGRATION_NAME, "rule_publication_owner")
            + RULE_PUBLICATION_OWNER_HANDOFF
            + migration_assertion(RULE_PUBLICATION_MIGRATION_NAME, "rule_publication_acl"))


# Restore metadata kiểm cùng DB trống trong transaction, rollback khôi phục ledger và schema gốc.
def verify_snapshot(snapshot, expected_fingerprint):
    """Input
    Param: snapshot — SQL pg_dump schema-only không dữ liệu.
    Param: expected_fingerprint — cấu trúc/ACL/functions/views phải giữ nguyên.
    Output: PASS khi restore khớp. Errors: RuntimeError nếu schema/ACL drift.
    """
    # Public do pg_database_owner sở hữu như initdb; no-owner không được làm khác ACL grantor.
    restore = snapshot.replace("CREATE SCHEMA public;", "CREATE SCHEMA public AUTHORIZATION pg_database_owner;")
    output = sql(temporary_schema_prefix() + restore + template_guard_catalog_check()
                 + COMMAND_ATTEMPT_CATALOG_CHECK + FINGERPRINT + "\nROLLBACK;").stdout.strip()
    if output != expected_fingerprint:
        raise RuntimeError(f"Snapshot restore fingerprint differs: {output} vs {expected_fingerprint}")
    return "PASS:snapshot_restore_same_database_rollback"


# So cả nội dung ledger để rollback không thể thay một version bằng version khác.
LEDGER_CONTENTS = """
SELECT version, checksum, applied_at FROM migration_control.applied_migrations ORDER BY version;
"""


def verify_snapshot_default_acl_drift(snapshot):
    """Kiểm snapshot tự từ chối default EXECUTE ACL ngoài owner.
    Input
    Param: snapshot — SQL schema-only đã sinh, giữ nguyên assertion cuối file.
    Output: PASS khi lỗi P0001 và schema, ledger gốc vẫn nguyên vẹn.
    """
    # Dùng role đọc có sẵn để kiểm cả grant ngoài các lane mà verifier biết tên.
    drift = "ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO pg_read_all_data;\n"
    baseline = sql(FINGERPRINT + LEDGER_CONTENTS).stdout
    result = sql("\\set VERBOSITY verbose\n" + temporary_schema_prefix() + drift
                 + snapshot + "\nROLLBACK;", check=False)
    if (result.returncode != 3
            or not re.search(r"ERROR:\s+P0001:\s+Template publication guard has unexpected privileges", result.stderr)
            or sql(FINGERPRINT + LEDGER_CONTENTS).stdout != baseline):
        raise RuntimeError("Snapshot default function ACL drift did not roll back schema and ledger")
    return "PASS:snapshot_default_function_acl_drift_rolls_back"


def verify_snapshot_parent_acl_drift():
    """Chạy file snapshot bằng psql trên lab rỗng đã bootstrap để kiểm rollback độc lập.
    Output: PASS khi lỗi P0001 giữ nguyên catalog, ledger vắng mặt và default ACL đã commit.
    Errors: RuntimeError nếu đích không rỗng hoặc snapshot không từ chối quyền SELECT rộng.
    """
    # Xác minh đích trống trước khi cài fixture có hiệu lực qua connection riêng.
    ready = sql("""
SELECT to_regnamespace('migration_control') IS NULL
   AND NOT EXISTS (SELECT FROM pg_class WHERE relnamespace = 'public'::regnamespace)
   AND NOT EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'public'::regnamespace)
   AND NOT has_schema_privilege('iot_template_guard_owner', 'public', 'CREATE');
""").stdout.strip()
    if ready != "t":
        raise RuntimeError("Expected a bootstrapped empty platform lab for standalone restore")

    # Lưu cả ACL mặc định độc lập với catalog được tạo trong transaction restore.
    default_acl = """
SELECT defaclrole, defaclnamespace, defaclobjtype, defaclacl FROM pg_default_acl
ORDER BY defaclrole, defaclnamespace, defaclobjtype;
"""
    catalog = """
SELECT nspname, nspowner, nspacl FROM pg_namespace ORDER BY nspname;
SELECT oid, relname, relnamespace, relkind FROM pg_class ORDER BY oid;
SELECT oid, proname, pronamespace FROM pg_proc ORDER BY oid;
SELECT extname, extversion FROM pg_extension ORDER BY extname;
""" + default_acl
    baseline = sql(catalog).stdout
    public_default_select = """
SELECT EXISTS (
    SELECT FROM pg_default_acl CROSS JOIN LATERAL aclexplode(defaclacl) AS acl
    WHERE defaclrole = 'iot_migrator'::regrole AND defaclnamespace = 0 AND defaclobjtype = 'r'
      AND acl.grantee = 0 AND acl.privilege_type = 'SELECT'
);
"""
    if sql(public_default_select).stdout.strip() != "f":
        raise RuntimeError("Expected no existing global PUBLIC table SELECT default")

    # Thư mục do postgres sở hữu để dọn được file Docker chép vào sau khi chạy restore thật.
    directory = lab.docker("exec", lab.CONTAINER, "mktemp", "-d", "/tmp/iot-platform-restore.XXXXXXXXXX").stdout.strip()
    if not re.fullmatch(r"/tmp/iot-platform-restore\.[A-Za-z0-9]{10}", directory):
        raise RuntimeError("Unexpected standalone restore fixture directory")
    target = directory + "/schema.sql"
    try:
        lab.docker("cp", str(MIGRATIONS / "schema.sql"), f"{lab.CONTAINER}:{target}")
        sql("ALTER DEFAULT PRIVILEGES GRANT SELECT ON TABLES TO PUBLIC;")
        try:
            if sql(public_default_select).stdout.strip() != "t":
                raise RuntimeError("PUBLIC table SELECT default fixture was not installed")
            drifted_baseline = sql(catalog).stdout
            result = lab.docker("exec", lab.CONTAINER, "psql", "-X", "-q", "-w",
                                "--single-transaction", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
                                "-h", "/tmp", "-U", lab.MIGRATOR, "-d", DATABASE, "-f", target, check=False)
            if (result.returncode != 3
                    or not re.search(r"ERROR:\s+P0001:\s+Template publication guard has unexpected readable parent columns",
                                     result.stderr)
                    or sql(catalog).stdout != drifted_baseline):
                raise RuntimeError("Standalone restore did not roll back for PUBLIC table SELECT default ACL drift")
        finally:
            sql("ALTER DEFAULT PRIVILEGES REVOKE SELECT ON TABLES FROM PUBLIC;")
    finally:
        lab.docker("exec", lab.CONTAINER, "rm", "-f", target)
        lab.docker("exec", lab.CONTAINER, "rmdir", directory)
    if sql(catalog).stdout != baseline:
        raise RuntimeError("Empty lab catalog or defaults differ after removing the PUBLIC SELECT fixture")
    return "PASS:standalone_snapshot_parent_acl_drift_rolls_back"


def verify_template_guard_upgrade_drift():
    """Chạy runner 0026 trên lab dùng một lần ở 0025 với một cột SELECT kế thừa từ PUBLIC.
    Output: PASS khi schema, ACL và ledger ở 0025 được giữ nguyên.
    Errors: RuntimeError nếu lab sai baseline hoặc runner không từ chối drift.
    """
    sql("BEGIN;\n" + EMPTY_GUARD + "\nROLLBACK;")
    # Cột name ở ngoài allowlist và chưa có quyền hiệu lực trước khi dựng fixture.
    ready = sql("""
SELECT EXISTS (SELECT FROM migration_control.applied_migrations
               WHERE version = 'platform-0025-template-source-revision')
   AND NOT EXISTS (SELECT FROM migration_control.applied_migrations
                   WHERE version = 'platform-0026-template-publication-guard')
   AND to_regprocedure('public.enforce_template_published_child_insert()') IS NULL
   AND NOT has_column_privilege('iot_template_guard_owner', 'public.template_versions', 'name', 'SELECT');
""").stdout.strip()
    if ready != "t":
        raise RuntimeError("Expected a disposable 0025 lab with an ungranted name column")

    baseline = sql(FINGERPRINT + LEDGER_CONTENTS).stdout
    # Grant được commit cho phiên runner khác thấy drift; luôn thu hồi sau khi kiểm.
    sql("GRANT SELECT (name) ON public.template_versions TO PUBLIC;")
    try:
        drifted_baseline = sql(FINGERPRINT + LEDGER_CONTENTS).stdout
        result, _ = run_migration(MIGRATIONS / TEMPLATE_GUARD_MIGRATION_NAME, check=False)
        if (result.returncode != 3
                or not re.search(r"ERROR:\s+P0001:\s+Template publication guard has unexpected readable parent columns",
                                 result.stderr)
                or sql(FINGERPRINT + LEDGER_CONTENTS).stdout != drifted_baseline):
            raise RuntimeError("0026 did not roll back DDL and ledger for inherited parent column ACL drift")
    finally:
        sql("REVOKE SELECT (name) ON public.template_versions FROM PUBLIC;")
    if sql(FINGERPRINT + LEDGER_CONTENTS).stdout != baseline:
        raise RuntimeError("0025 schema or ledger differs after removing the PUBLIC ACL fixture")
    return "PASS:template_guard_inherited_column_acl_drift_rolls_back"


# Chứng minh runner fail drift và rollback toàn DDL+ledger khi SQL lỗi, không thay checksum thật.
def verify_runner():
    """Output: các PASS từ lỗi được chủ động tạo trên engine. Side effects: mọi mutation lỗi rollback."""
    first = sources()[0]
    version, _ = migration_identity(first)
    result = lab.sql(lab.migration_script(first.read_text(encoding="utf-8"), "0"*64, version), database=DATABASE,
                     variables=(("migration_version", version), ("migration_checksum", "0"*64)), check=False)
    if result.returncode == 0 or "migration checksum drift" not in result.stderr:
        raise RuntimeError("Checksum drift was not rejected")
    version = "platform-verification-rollback-check"
    fault = "CREATE TABLE public.migration_rollback_probe(marker integer); SELECT 1/0;"
    checksum = hashlib.sha256(fault.encode()).hexdigest()
    result = lab.sql(lab.migration_script(fault, checksum, version), database=DATABASE,
                     variables=(("migration_version", version), ("migration_checksum", checksum)), check=False)
    remains = sql("SELECT to_regclass('public.migration_rollback_probe') IS NULL AND NOT EXISTS(SELECT 1 FROM migration_control.applied_migrations WHERE version='platform-verification-rollback-check');").stdout.strip()
    if result.returncode == 0 or remains != "t":
        raise RuntimeError("Failed migration left DDL or ledger behind")
    return ["PASS:migration_checksum_drift_rejected", "PASS:migration_fault_rolls_back_ddl_and_ledger"]


# Role phải bị từ chối thật trên engine, không chỉ xem GRANT source hoặc đoán effective ACL.
def verify_permissions():
    """Output: PASS cho SELECT credential, DML, DDL và helper EXECUTE bị deny dưới runtime."""
    results = []
    for name, statement in (
        ("runtime_cannot_read_verifiers", "SELECT token_digest FROM public.sessions;"),
        ("runtime_cannot_update_audit", "UPDATE public.audit_events SET outcome=outcome;"),
        ("runtime_cannot_create_table", "CREATE TABLE public.runtime_permission_probe(marker integer);"),
        ("runtime_cannot_call_owner_worker", "SELECT * FROM public.claim_outbox('TEST',30,1);"),
    ):
        result = sql("\\set VERBOSITY verbose\n" + statement, role=lab.RUNTIME, check=False)
        if result.returncode == 0 or "42501" not in result.stderr:
            raise RuntimeError(f"Unexpected runtime permission outcome: {name}")
        results.append("PASS:" + name)
    return results


# Chỉ duy trì policy của role đã được setup với dấu provenance, không tự cấp role mới khi verify.
def approved_inspection_policy():
    """Output: policy cho role inspection đã setup và có đúng dấu provenance; rỗng nếu chưa có role.
    Errors: RuntimeError nếu role có quyền/nguồn gốc khác, không tự nhận diện role lạ làm role đã được giao.
    """
    state=sql("""SELECT CASE WHEN count(*)=0 THEN 'ABSENT' WHEN bool_and(rolcanlogin AND NOT rolsuper AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolreplication AND NOT rolbypassrls
      AND NOT EXISTS(SELECT 1 FROM pg_auth_members WHERE member=pg_roles.oid)
      AND shobj_description(oid,'pg_authid')='IoT canonical local inspection role; no writer authority') THEN 'APPROVED' ELSE 'UNEXPECTED' END
      FROM pg_roles WHERE rolname='iot_dbeaver_reader';""").stdout.strip()
    if state=="ABSENT":
        return ""
    if state!="APPROVED":
        raise RuntimeError("Inspection role provenance or privileges differ from approved policy")
    return (ROOT/"backend/migrations/lab/dbeaver_permissions.sql").read_text(encoding="utf-8")


# Không gọi provision auth hoặc create_test_database; cả vòng đời mới chỉ dùng DATABASE canonical.
def main():
    """Điều phối apply/status/verify trực tiếp trên PostgreSQL thật.
    Output: summary không secret. Side effects: apply DDL, ghi bundle/snapshot/manifest/evidence.
    Errors: dừng ngay khi identity, dữ liệu, checksum, constraint hoặc restore không khớp.
    """
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("apply", "verify", "status", "verify-template-guard-bootstrap",
                                           "verify-template-guard-upgrade-drift", "verify-snapshot-parent-acl-drift"),
                        nargs="?", default="verify")
    action = parser.parse_args().action
    lab.inspect_lab()
    if action == "verify-template-guard-bootstrap":
        print(verify_template_guard_bootstrap())
        return
    if action == "verify-template-guard-upgrade-drift":
        print(verify_template_guard_upgrade_drift())
        return
    if action == "verify-snapshot-parent-acl-drift":
        print(verify_snapshot_parent_acl_drift())
        return
    if action == "status":
        print(json.dumps(schema_manifest(), ensure_ascii=True))
        return
    lab.bootstrap_database(DATABASE)
    sql("BEGIN;\n" + EMPTY_GUARD + "\nROLLBACK;")
    migrations = apply()
    inspection_policy=approved_inspection_policy()
    if inspection_policy:
        sql(inspection_policy)
    sql(COMMAND_ATTEMPT_CATALOG_CHECK)
    bundle = bundle_sql()
    (ROOT / "backend/migrations/platform.sql").write_text(bundle, encoding="utf-8", newline="\n")
    if action == "apply":
        print(json.dumps({"database": DATABASE, "migrations": migrations}, indent=2))
        return
    fingerprint = sql(FINGERPRINT).stdout.strip()
    manifest = schema_manifest()
    documentation_coverage = documentation.verify_native_comments(sql, manifest)
    sql(template_guard_catalog_check())
    checks = verify_sql() + verify_runner() + verify_permissions()
    projection_acl = (TEST_ROOT.parent / "rule_realtime_projection_acl.sql").read_text(encoding="utf-8")
    if sql(projection_acl).stdout.strip() != "t":
        raise RuntimeError("Rule projection ACL differs")
    checks.append("PASS:rule_projection_owner_and_effective_acl")
    checks.append("PASS:template_guard_owner_acl_and_bindings")
    checks.append("PASS:command_attempt_owner_and_protected_acl")
    checks.append("PASS:all_native_table_view_and_column_comments_match_dictionary")
    checks += platform_concurrency.verify(sql, (TEST_ROOT / "fixture.sql").read_text(encoding="utf-8"))
    checks += publication_checks.verify(sql)
    checks.append(verify_clean_schema(fingerprint,inspection_policy))
    snapshot = source_documentation.annotate_tables(documentation.annotate_snapshot(snapshot_sql(), manifest), manifest)
    checks.append(verify_snapshot(snapshot, fingerprint))
    checks.append(verify_snapshot_default_acl_drift(snapshot))
    # Kiểm chính file tổng hợp trên engine bằng re-run ledger, không chỉ nối text rồi giao.
    bundle_result = sql(bundle).stdout
    if bundle_result.count("ALREADY_APPLIED") != len(SOURCE_NAMES):
        raise RuntimeError("Aggregate SQL did not replay every canonical version")
    checks.append("PASS:aggregate_sql_rerun_verified")
    if sql(FINGERPRINT).stdout.strip() != fingerprint:
        raise RuntimeError("Verification changed the canonical schema")
    sql("BEGIN;\n" + EMPTY_GUARD + "\nROLLBACK;")
    checks.append("PASS:canonical_schema_and_empty_data_preserved")
    lab.validate_sql_results(checks)
    (MIGRATIONS / "schema.sql").write_text(snapshot, encoding="utf-8", newline="\n")
    (MIGRATIONS / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False)+"\n", encoding="utf-8")
    (MIGRATIONS / "relations.md").write_text(relation_worksheet(manifest), encoding="utf-8", newline="\n")
    report = {"timestamp_utc": datetime.now(timezone.utc).isoformat(), "database": DATABASE,
              "server_version": sql("SHOW server_version;").stdout.strip(), "migrations": migrations,
              "table_count": manifest["table_count"], "catalog_table_count": manifest["catalog_table_count"],
              "catalog_input": manifest["catalog_input"],
              "function_count": manifest["function_count"], "trigger_count": manifest["trigger_count"],
              "documentation_coverage": documentation_coverage,
              "fingerprint": fingerprint.splitlines(), "sql_checks": checks, "sql_pass_count": len(checks),
              "aggregate_sha256": hashlib.sha256(bundle.encode()).hexdigest(),
              "scope": "CANONICAL_DATABASE_DDL_VERIFIED", "additional_databases_created": 0,
              "remaining_gates": ["BACKEND_WRITER_AUTHORIZATION", "AST_REFERENCE_BIJECTION", "TEMPLATE_AND_DASHBOARD_VALIDATORS", "CRYPTOGRAPHIC_CUSTODY_AND_VALIDATION",
                                  "PHYSICAL_DEVICE_AND_PROVIDER_RECONCILIATION", "LOAD_30_MINUTES", "PRODUCTION_RPO_RTO"]}
    (ROOT / "ops/database/evidence/platform-latest.json").write_text(json.dumps(report, indent=2)+"\n", encoding="utf-8")
    print(json.dumps({key: value for key, value in report.items() if key not in ("migrations", "sql_checks")}, indent=2))


if __name__ == "__main__":
    main()
