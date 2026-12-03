"""Kiểm tra hợp đồng HTTP và oracle read-only cho lát chấp nhận template 005."""

import json
import sys
import threading
import urllib.error
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import write_acceptance_smoke as smoke
import run_integrated_lab as integrated


class WriteAcceptanceSmokeTests(unittest.TestCase):
    """Giữ protocol âm tính và projection DB độc lập fail-closed."""

    def test_failure_diagnostics_preserve_only_fixed_stage_markers(self):
        """Seed và acceptance chỉ phát marker stage allowlist, không phản chiếu exception."""
        self.assertEqual(
            integrated._fixture_seed_failure_marker(
                RuntimeError("INTEGRATED_LAB_FIXTURE_SEED_VERSION"),
            ),
            "INTEGRATED_LAB_FIXTURE_SEED_VERSION",
        )
        self.assertEqual(
            integrated._fixture_seed_failure_marker(ValueError("synthetic input failure")),
            "INTEGRATED_LAB_FIXTURE_SEED_INPUT",
        )
        self.assertEqual(
            integrated._template_acceptance_failure_marker(
                RuntimeError("WRITE_ACCEPTANCE_POST_DUPLICATE_KEY_HTTP"),
            ),
            "INTEGRATED_LAB_WRITE_ACCEPTANCE_POST_DUPLICATE_KEY_HTTP",
        )
        self.assertEqual(
            integrated._template_acceptance_failure_marker(
                RuntimeError("unexpected synthetic diagnostic"),
            ),
            "INTEGRATED_LAB_WRITE_ACCEPTANCE_INTERNAL",
        )
        self.assertEqual(
            integrated._template_acceptance_failure_marker(
                OSError("synthetic transport failure"),
            ),
            "INTEGRATED_LAB_WRITE_ACCEPTANCE_TRANSPORT",
        )
        self.assertEqual(
            integrated._template_acceptance_failure_marker(RuntimeError(
                "WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_DIFF_SIGNATURE",
            )),
            "INTEGRATED_LAB_WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_DIFF_SIGNATURE",
        )
        self.assertEqual(
            integrated._template_acceptance_failure_marker(RuntimeError(
                "WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_UNLISTED",
            )),
            "INTEGRATED_LAB_WRITE_ACCEPTANCE_INTERNAL",
        )

    def test_sibling_publish_failure_marker_keeps_only_allowlisted_diagnostics(self):
        """Giữ status/mã lỗi HTTP cho phép và loại message, details cùng mã lạ."""
        response = {
            "error": {
                "code": "SERVICE_UNAVAILABLE",
                "message": "diagnostic-canary",
                "details": {"query": "diagnostic-canary"},
                "correlationId": str(uuid4()),
            },
        }

        marker = smoke._sibling_publish_failure_marker(503, response)

        self.assertEqual(
            marker,
            "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH_STATUS_503_SERVICE_UNAVAILABLE",
        )
        self.assertNotIn("diagnostic-canary", marker)
        self.assertEqual(
            integrated._template_acceptance_failure_marker(RuntimeError(marker)),
            "INTEGRATED_LAB_" + marker,
        )
        unlisted = {
            "error": {
                **response["error"],
                "code": "23505",
            },
        }
        self.assertEqual(
            smoke._sibling_publish_failure_marker(418, unlisted),
            "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH_STATUS_OTHER_UNKNOWN",
        )

    def test_read_database_projection_binds_scope_and_uses_read_only_transaction(self):
        """Oracle chỉ đọc selector UUID đã chuẩn hóa và xác minh principal/database."""
        workspace_id, actor_id = uuid4(), uuid4()
        observed = {
            "database": "iot_platform_lab",
            "role": "iot_lab_owner",
            "transactionReadOnly": "on",
            "templates": [],
            "streams": [],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [],
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(return_value=SimpleNamespace(
                returncode=0, stdout=json.dumps(observed),
            )),
        )

        projection = smoke.read_database_projection(
            database, "iot_platform_lab", workspace_id, actor_id,
        )

        self.assertEqual(projection, {key: value for key, value in observed.items()
                                      if key not in {"database", "role", "transactionReadOnly"}})
        arguments = database.docker.call_args.args
        options = database.docker.call_args.kwargs
        self.assertIn(f"workspace_id={workspace_id}", arguments)
        self.assertIn(f"actor_id={actor_id}", arguments)
        self.assertIn("BEGIN READ ONLY;", options["input_text"])
        self.assertIn(":'workspace_id'::uuid", options["input_text"])
        self.assertIn(":'actor_id'::uuid", options["input_text"])
        self.assertIn("current_setting('transaction_read_only')", options["input_text"])
        self.assertNotRegex(options["input_text"], r"(?i)\b(INSERT|UPDATE|DELETE|DROP|ALTER)\b")

    def test_read_database_projection_rejects_unverified_database_role_or_mode(self):
        """Oracle từ chối output nếu DB, role hoặc transaction read-only bị lệch."""
        workspace_id, actor_id = uuid4(), uuid4()
        valid = {
            "database": "iot_platform_lab",
            "role": "iot_lab_owner",
            "transactionReadOnly": "on",
            "templates": [],
            "streams": [],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [],
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(),
        )
        for field, value in (("database", "other_db"), ("role", "iot_repository_probe"),
                             ("transactionReadOnly", "off")):
            with self.subTest(field=field):
                response = {**valid, field: value}
                database.docker.return_value = SimpleNamespace(
                    returncode=0, stdout=json.dumps(response),
                )
                with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_DB_ORACLE$"):
                    smoke.read_database_projection(
                        database, "iot_platform_lab", workspace_id, actor_id,
                    )

    def test_device_projection_binds_both_scopes_serial_and_uses_read_only_owner_query(self):
        """Oracle device ràng buộc hai workspace, actor, pin và serial trong transaction chỉ đọc."""
        workspace_id, secondary_id, actor_id, version_id = (uuid4() for _ in range(4))
        observed = {
            "database": "iot_platform_lab",
            "role": "iot_lab_owner",
            "transactionReadOnly": "on",
            "scopeCounts": [
                {"workspaceId": str(workspace_id), "deviceCount": 0},
                {"workspaceId": str(secondary_id), "deviceCount": 0},
            ],
            "devices": [], "runtimes": [], "actuators": [],
            "capabilities": [{
                "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
            }],
            "auditEvents": [],
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            docker=MagicMock(return_value=SimpleNamespace(
                returncode=0, stdout=json.dumps(observed),
            )),
        )
        serial = "INT0508-DEVICE-0123456789abcdef"

        projection = smoke.read_device_database_projection(
            database, "iot_platform_lab", workspace_id, secondary_id,
            actor_id, version_id, serial,
        )

        self.assertEqual(projection, {
            key: value for key, value in observed.items()
            if key not in {"database", "role", "transactionReadOnly"}
        })
        arguments = database.docker.call_args.args
        sql = database.docker.call_args.kwargs["input_text"]
        for binding in (
                f"workspace_id={workspace_id}",
                f"secondary_workspace_id={secondary_id}",
                f"actor_id={actor_id}",
                f"template_version_id={version_id}",
                f"device_serial={serial}"):
            self.assertIn(binding, arguments)
        self.assertIn("BEGIN READ ONLY;", sql)
        self.assertIn(":'secondary_workspace_id'::uuid", sql)
        self.assertIn(":'device_serial'", sql)
        self.assertIn("a.actor_user_id = :'actor_id'::uuid", sql)
        self.assertIn("a.event_type = 'DEVICE_REGISTERED'", sql)
        self.assertNotRegex(sql, r"(?i)\b(INSERT|UPDATE|DELETE|DROP|ALTER)\b")
        audit_sql = sql[sql.index("'auditEvents'"):sql.index("\n)::text;")]
        self.assertNotRegex(audit_sql, r"(?i)\bJOIN\b|\bEXISTS\s*\(")

    def test_audit_query_keeps_only_scoped_success_actions_without_survivor_filters(self):
        """SQL giữ action audit trong scope actor/workspace mà không phụ thuộc resource còn sống."""
        sql = smoke.READ_ONLY_PROJECTION_SQL
        audit_sql = sql[sql.index("'auditSuccess'"):sql.index("\n)::text;")]

        self.assertIn("a.workspace_id = :'workspace_id'::uuid", audit_sql)
        self.assertIn("a.actor_user_id = :'actor_id'::uuid", audit_sql)
        self.assertIn("a.outcome = 'SUCCESS'", audit_sql)
        self.assertIn(
            "a.event_type IN ('TEMPLATE_CREATED', 'TEMPLATE_DRAFT_CHANGED', 'TEMPLATE_PUBLISHED')",
            audit_sql,
        )
        self.assertIn("'resourceType', a.resource_type", audit_sql)
        self.assertIn("'resourceId', a.resource_id", audit_sql)
        self.assertIn("ORDER BY a.audit_event_id", audit_sql)
        self.assertNotRegex(audit_sql, r"(?i)\bJOIN\b|\bEXISTS\s*\(")
        self.assertNotIn("FROM public.templates", audit_sql)
        self.assertNotRegex(audit_sql, r"(?i)a\.resource_(?:type|id)\s*=")
        self.assertNotRegex(audit_sql, r"(?i)a\.resource_id\s+IN\s*\(")
        self.assertNotRegex(audit_sql, r"(?i)correlation|occurred_at|created_at")

    def test_read_database_projection_retains_orphan_template_version_audit(self):
        """Observer giữ row TEMPLATE_VERSION hợp lệ dù projection không còn root/version."""
        workspace_id, actor_id = uuid4(), uuid4()
        version_audit = {
            "eventId": str(uuid4()),
            "eventType": "TEMPLATE_PUBLISHED",
            "resourceType": "TEMPLATE_VERSION",
            "resourceId": str(uuid4()),
            "outcome": "SUCCESS",
            "reasonCode": "TEMPLATE_PUBLISHED",
        }
        observed = {
            "database": "iot_platform_lab",
            "role": "iot_lab_owner",
            "transactionReadOnly": "on",
            "templates": [],
            "streams": [],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [version_audit],
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(return_value=SimpleNamespace(
                returncode=0, stdout=json.dumps(observed),
            )),
        )

        projection = smoke.read_database_projection(
            database, "iot_platform_lab", workspace_id, actor_id,
        )

        self.assertEqual(projection["templates"], [])
        self.assertEqual(projection["versions"], [])
        self.assertEqual(projection["auditSuccess"], [version_audit])

    def test_read_database_projection_rejects_unknown_or_mismatched_audit_resource(self):
        """Mapping action/resource của audit phải khớp writer sau khi SELECT đọc row."""
        workspace_id, actor_id = uuid4(), uuid4()
        valid = {
            "database": "iot_platform_lab",
            "role": "iot_lab_owner",
            "transactionReadOnly": "on",
            "templates": [],
            "streams": [],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [],
        }
        audit = {
            "eventId": str(uuid4()),
            "eventType": "TEMPLATE_CREATED",
            "resourceType": "TEMPLATE",
            "resourceId": str(uuid4()),
            "outcome": "SUCCESS",
            "reasonCode": "TEMPLATE_CREATED",
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(),
        )
        for mutation in (
                lambda row: {**row, "resourceType": "TEMPLATE_VERSION"},
                lambda row: {**row, "resourceId": None},
                lambda row: {**row, "eventType": "UNEXPECTED_TEMPLATE_ACTION"},
        ):
            with self.subTest(mutation=mutation):
                database.docker.return_value = SimpleNamespace(
                    returncode=0,
                    stdout=json.dumps({**valid, "auditSuccess": [mutation(audit)]}),
                )
                with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_DB_ORACLE$"):
                    smoke.read_database_projection(
                        database, "iot_platform_lab", workspace_id, actor_id,
                    )

    def test_create_audit_positive_control_requires_the_accepted_template_id(self):
        """Positive control khớp root từ POST 201 và fail khi observer thiếu hoặc lệch row."""
        template_id = str(uuid4())
        projection = {"auditSuccess": [{
            "eventId": str(uuid4()),
            "eventType": "TEMPLATE_CREATED",
            "resourceType": "TEMPLATE",
            "resourceId": template_id,
            "outcome": "SUCCESS",
            "reasonCode": "TEMPLATE_CREATED",
        }]}

        smoke._assert_create_audit_present(projection, template_id)
        for invalid in (
                {"auditSuccess": []},
                {"auditSuccess": [{
                    **projection["auditSuccess"][0],
                    "resourceId": str(uuid4()),
                }]},
                {},
        ):
            with self.subTest(invalid=invalid):
                with self.assertRaisesRegex(
                        RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_AUDIT_BASELINE$"):
                    smoke._assert_create_audit_present(invalid, template_id)

    def test_projection_comparison_detects_row_revision_schema_and_audit_changes(self):
        """So sánh toàn projection đã chuẩn hóa để phát hiện mọi commit một phần."""
        before = {
            "templates": [{"revision": 1}],
            "streams": [{"key": "temperature", "revision": 1}],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [{
                "eventId": str(uuid4()),
                "eventType": "TEMPLATE_CREATED",
                "resourceType": "TEMPLATE",
                "resourceId": str(uuid4()),
                "outcome": "SUCCESS",
                "reasonCode": "TEMPLATE_CREATED",
            }],
        }
        smoke.assert_projection_unchanged(before, dict(before))

        for table, change in (
                ("templates", {"revision": 2}),
                ("streams", {"key": "partial"}),
                ("capabilities", {"commandType": "SET_VALUE"}),
                ("auditSuccess", {"eventType": "TEMPLATE_DRAFT_CHANGED"}),
        ):
            with self.subTest(table=table):
                after = json.loads(json.dumps(before))
                after[table].append(change)
                with self.assertRaisesRegex(
                        RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DB_CHANGED$"):
                    smoke.assert_projection_unchanged(before, after)

    def test_projection_comparison_catches_orphan_add_remove_and_same_count_audit_replacement(self):
        """Toàn bộ audit snapshot phát hiện orphan, mất row và thay event dù count giữ nguyên."""
        original = {
            "templates": [],
            "streams": [],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [{
                "eventId": str(uuid4()),
                "eventType": "TEMPLATE_CREATED",
                "resourceType": "TEMPLATE",
                "resourceId": str(uuid4()),
                "outcome": "SUCCESS",
                "reasonCode": "TEMPLATE_CREATED",
            }],
        }
        for event_type, resource_type in (
                ("TEMPLATE_CREATED", "TEMPLATE"),
                ("TEMPLATE_DRAFT_CHANGED", "TEMPLATE"),
                ("TEMPLATE_PUBLISHED", "TEMPLATE_VERSION"),
        ):
            added = json.loads(json.dumps(original))
            added["auditSuccess"].append({
                "eventId": str(uuid4()),
                "eventType": event_type,
                "resourceType": resource_type,
                "resourceId": str(uuid4()),
                "outcome": "SUCCESS",
                "reasonCode": event_type,
            })
            with self.subTest(event_type=event_type):
                with self.assertRaisesRegex(
                        RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DB_CHANGED$"):
                    smoke.assert_projection_unchanged(original, added)

        removed = json.loads(json.dumps(original))
        removed["auditSuccess"] = []
        replaced = json.loads(json.dumps(original))
        replaced["auditSuccess"][0]["eventId"] = str(uuid4())
        self.assertEqual(len(original["auditSuccess"]), len(replaced["auditSuccess"]))
        for after in (removed, replaced):
            with self.assertRaisesRegex(
                    RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DB_CHANGED$"):
                smoke.assert_projection_unchanged(original, after)

    def test_canonical_json_bytes_are_type_aware_and_ordered_by_json_semantics(self):
        """Canonical bytes bỏ khác biệt thứ tự object nhưng giữ type boolean/number và thứ tự list."""
        self.assertEqual(
            smoke._canonical_json_bytes({"outer": {"z": 1, "a": True}}),
            smoke._canonical_json_bytes({"outer": {"a": True, "z": 1}}),
        )
        self.assertNotEqual(
            smoke._canonical_json_bytes({"outer": {"flag": True}}),
            smoke._canonical_json_bytes({"outer": {"flag": 1}}),
        )
        self.assertNotEqual(
            smoke._canonical_json_bytes({"value": 1}),
            smoke._canonical_json_bytes({"value": 1.0}),
        )
        self.assertNotEqual(
            smoke._canonical_json_bytes(["fan", "reported"]),
            smoke._canonical_json_bytes(["reported", "fan"]),
        )
        with self.assertRaises(ValueError):
            smoke._canonical_json_bytes({"nonFinite": float("nan")})

    def test_projection_and_receipt_reject_boolean_numeric_substitutes(self):
        """DB snapshot và receipt phân biệt nested boolean với giá trị số tương đương Python."""
        before = {
            "templates": [],
            "streams": [{"key": "fan", "defaultValue": True}],
            "enumValues": [],
            "capabilities": [{"key": "fan", "safeValue": False}],
            "versions": [],
            "auditSuccess": [],
        }
        after = json.loads(json.dumps(before))
        after["capabilities"][0]["safeValue"] = 0

        with self.assertRaisesRegex(
                RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DB_CHANGED$"):
            smoke.assert_projection_unchanged(before, after)
        self.assertNotEqual(
            smoke.projection_receipt(before)["sha256"],
            smoke.projection_receipt(after)["sha256"],
        )

    def test_draft_validation_rejects_numeric_substitutes_for_boolean_schema_fields(self):
        """Schema typed oracle từ chối 0/1 thay boolean ở stream và command."""
        workspace_id = uuid4()
        expected_streams = [{"key": "fan", "default": True}]
        expected_commands = [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}]
        draft = {
            "id": str(uuid4()),
            "workspaceId": str(workspace_id),
            "status": "DRAFT",
            "schemaVersion": 1,
            "revision": 1,
            "name": "Synthetic typed draft",
            "model": "G1_TEST_MODEL",
            "streams": [{"default": 1, "key": "fan"}],
            "commands": expected_commands,
        }

        with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DTO$"):
            smoke._validate_draft(
                draft, workspace_id, "Synthetic typed draft",
                expected_streams, expected_commands, "DTO",
            )

        draft["streams"] = expected_streams
        draft["commands"] = expected_commands
        draft["schemaVersion"] = True
        with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DTO$"):
            smoke._validate_draft(
                draft, workspace_id, "Synthetic typed draft",
                expected_streams, expected_commands, "DTO",
            )

        draft["streams"] = expected_streams
        draft["commands"] = [{
            "safeValue": 0, "stream": "fan", "type": "SET_VALUE",
        }]
        with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_DTO$"):
            smoke._validate_draft(
                draft, workspace_id, "Synthetic typed draft",
                expected_streams, expected_commands, "DTO",
            )

    def test_projection_receipt_exposes_only_row_counts_and_digest(self):
        """Evidence chỉ trả counts và hash thay vì template ID hoặc nội dung schema."""
        projection = {
            "templates": [{"templateId": "synthetic-row-id", "revision": 1}],
            "streams": [{"key": "temperature"}],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [{"eventType": "TEMPLATE_CREATED"}],
        }

        receipt = smoke.projection_receipt(projection)

        self.assertEqual(receipt["counts"], {
            "templates": 1,
            "streams": 1,
            "enumValues": 0,
            "capabilities": 0,
            "versions": 0,
            "auditSuccess": 1,
        })
        self.assertRegex(receipt["sha256"], r"^[0-9a-f]{64}$")
        self.assertNotIn("synthetic-row-id", json.dumps(receipt))

    def test_validation_response_requires_exact_status_envelope_and_field_error(self):
        """422 receipt chỉ đạt khi code, correlation UUID và field path khớp contract."""
        body = {
            "error": {
                "code": "STREAM_INVALID",
                "message": "The template schema is invalid.",
                "details": {"fieldErrors": [{"path": "/streams/1/key", "code": "DUPLICATE"}]},
                "correlationId": str(uuid4()),
            },
        }

        receipt = smoke.validate_error_response(
            422, body, "/streams/1/key", "DUPLICATE", "POST_DUPLICATE_KEY",
        )

        self.assertEqual(receipt, {
            "status": 422,
            "code": "STREAM_INVALID",
            "field": "/streams/1/key",
            "fieldCode": "DUPLICATE",
            "correlationIdValid": True,
        })
        for status, invalid in (
                (412, body),
                (422, {**body, "error": {**body["error"], "code": "VERSION_CONFLICT"}}),
                (422, {**body, "error": {**body["error"], "details": {
                    "fieldErrors": [{"path": "/streams/0/key", "code": "DUPLICATE"}],
                }}}),
                (422, {**body, "error": {**body["error"], "correlationId": "invalid"}}),
                (422, {**body, "error": {**body["error"], "correlationId": 123}}),
        ):
            with self.subTest(status=status, invalid=invalid):
                with self.assertRaisesRegex(RuntimeError, "^WRITE_ACCEPTANCE_POST_DUPLICATE_KEY_HTTP$"):
                    smoke.validate_error_response(
                        status, invalid, "/streams/1/key", "DUPLICATE", "POST_DUPLICATE_KEY",
                    )

    def test_create_failure_marker_allows_only_known_status_and_error_code(self):
        """Marker non-201 giữ status/code allowlist; envelope hoặc code lạ thành UNKNOWN."""
        valid = {"error": {
            "code": "SERVICE_UNAVAILABLE",
            "message": "Synthetic message",
            "details": {},
            "correlationId": str(uuid4()),
        }}
        self.assertEqual(
            smoke._create_failure_marker(503, valid),
            "WRITE_ACCEPTANCE_TEMPLATE_CREATE_STATUS_503_SERVICE_UNAVAILABLE",
        )
        unknown = {"error": {
            "code": "UNTRUSTED_CODE_CANARY",
            "message": "UNTRUSTED_MESSAGE_CANARY",
            "details": [],
            "correlationId": "invalid",
        }}
        marker = smoke._create_failure_marker(418, unknown)
        self.assertEqual(marker, "WRITE_ACCEPTANCE_TEMPLATE_CREATE_STATUS_OTHER_UNKNOWN")
        self.assertNotIn("CANARY", marker)

        numeric_correlation = {"error": {
            "code": "SERVICE_UNAVAILABLE",
            "message": "Synthetic message",
            "details": {},
            "correlationId": 123,
        }}
        self.assertEqual(
            smoke._create_failure_marker(503, numeric_correlation),
            "WRITE_ACCEPTANCE_TEMPLATE_CREATE_STATUS_503_UNKNOWN",
        )

    def test_validate_draft_rejects_non_string_response_ids_with_fixed_marker(self):
        """DTO oracle từ chối ID không phải chuỗi UUID mà giữ marker lỗi ổn định."""
        workspace_id = uuid4()
        draft = {
            "id": str(uuid4()),
            "workspaceId": str(workspace_id),
            "status": "DRAFT",
            "schemaVersion": 1,
            "revision": 1,
            "name": "Synthetic response ID draft",
            "model": "G1_TEST_MODEL",
            "streams": [],
            "commands": [],
        }

        for field in ("id", "workspaceId"):
            with self.subTest(field=field):
                invalid = {**draft, field: 123}
                with self.assertRaisesRegex(
                        RuntimeError, "^WRITE_ACCEPTANCE_TEMPLATE_CREATE_DTO$"):
                    smoke._validate_draft(
                        invalid, workspace_id, "Synthetic response ID draft",
                        [], [], "CREATE_DTO",
                    )

    def test_numeric_error_correlation_still_reads_post_request_database_snapshot(self):
        """Correlation sai kiểu tạo marker cố định nhưng vẫn chạy projection sau HTTP 422."""
        workspace_id, actor_id, template_id = uuid4(), uuid4(), uuid4()
        user_workspace_id = uuid4()
        self.assertNotEqual(workspace_id, user_workspace_id)
        streams = [
            {"key": "fan", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ_WRITE", "default": True},
            {"key": "reported", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ"},
            {"key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
             "direction": "READ", "unit": "C", "min": -20, "max": 100},
        ]
        commands = [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}]
        draft = {
            "id": str(template_id),
            "workspaceId": str(workspace_id),
            "status": "DRAFT",
            "schemaVersion": 1,
            "revision": 1,
            "latestPublishedVersionId": None,
            "name": "Synthetic 005 acceptance draft",
            "model": "G1_TEST_MODEL",
            "streams": streams,
            "commands": commands,
        }
        malformed_error = {"error": {
            "code": "STREAM_INVALID",
            "message": "Synthetic validation response.",
            "details": {"fieldErrors": [{"path": "/streams/1/key", "code": "DUPLICATE"}]},
            "correlationId": 123,
        }}
        create_audit = {
            "eventId": str(uuid4()),
            "eventType": "TEMPLATE_CREATED",
            "resourceType": "TEMPLATE",
            "resourceId": str(template_id),
            "outcome": "SUCCESS",
            "reasonCode": "TEMPLATE_CREATED",
        }
        projection = {
            "templates": [], "streams": [], "enumValues": [],
            "capabilities": [], "versions": [], "auditSuccess": [create_audit],
        }
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(return_value=SimpleNamespace(
                returncode=0,
                stdout=json.dumps({
                    "database": "iot_platform_lab",
                    "role": "iot_lab_owner",
                    "transactionReadOnly": "on",
                    **projection,
                }),
            )),
        )
        http_json = MagicMock(side_effect=[
            (201, draft),
            (200, draft),
            (422, malformed_error),
        ])

        with self.assertRaisesRegex(
                RuntimeError, "^WRITE_ACCEPTANCE_POST_DUPLICATE_KEY_HTTP$"):
            smoke.run_template_acceptance_smoke(
                database,
                "iot_platform_lab",
                "http://127.0.0.1:3000",
                object(),
                "Synthetic-only-Password-42!",
                {
                    "workspaceId": str(workspace_id),
                    "userWorkspaceId": str(user_workspace_id),
                    "adminUserId": str(actor_id),
                    "adminEmail": "synthetic@example.invalid",
                },
                MagicMock(return_value="synthetic-bearer"),
                http_json,
            )

        self.assertEqual(http_json.call_count, 3)
        self.assertEqual(database.docker.call_count, 2)
        for call in database.docker.call_args_list:
            self.assertIn("BEGIN READ ONLY;", call.kwargs["input_text"])

    def test_create_201_dto_order_or_typed_mismatch_has_distinct_marker_and_stops(self):
        """201 DTO phải khớp chính xác; sai order hoặc typed value dừng trước negative cases."""
        workspace_id, actor_id, template_id = uuid4(), uuid4(), uuid4()
        user_workspace_id = uuid4()
        self.assertNotEqual(workspace_id, user_workspace_id)
        streams = [
            {"key": "fan", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ_WRITE", "default": True},
            {"key": "reported", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ"},
            {"key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
             "direction": "READ", "unit": "C", "min": -20, "max": 100},
        ]
        for mutation, expected in (
                (lambda values: [values[1], values[2], values[0]],
                 "^WRITE_ACCEPTANCE_TEMPLATE_CREATE_DTO_STREAM_ORDER$"),
                (lambda values: [{**values[0], "default": False}, *values[1:]],
                 "^WRITE_ACCEPTANCE_TEMPLATE_CREATE_DTO$"),
        ):
            with self.subTest(expected=expected):
                draft = {
                    "id": str(template_id),
                    "workspaceId": str(workspace_id),
                    "status": "DRAFT",
                    "schemaVersion": 1,
                    "revision": 1,
                    "latestPublishedVersionId": None,
                    "name": "Synthetic 005 acceptance draft",
                    "model": "G1_TEST_MODEL",
                    "streams": mutation(streams),
                    "commands": [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
                }
                database = SimpleNamespace(
                    CONTAINER="a" * 64,
                    ADMIN="iot_lab_owner",
                    docker=MagicMock(),
                )
                http_json = MagicMock(return_value=(201, draft))
                with self.assertRaisesRegex(RuntimeError, expected):
                    smoke.run_template_acceptance_smoke(
                        database,
                        "iot_platform_lab",
                        "http://127.0.0.1:3000",
                        object(),
                        "synthetic-only",
                        {
                            "workspaceId": str(workspace_id),
                            "userWorkspaceId": str(user_workspace_id),
                            "adminUserId": str(actor_id),
                            "adminEmail": "synthetic@example.invalid",
                        },
                        MagicMock(return_value="synthetic-bearer"),
                        http_json,
                    )
                self.assertEqual(http_json.call_count, 1)
                database.docker.assert_not_called()

    def test_template_runner_checks_all_three_negative_cases_without_db_changes(self):
        """Runner enforces POST validation, matching If-Match PATCH and complete DB equality."""
        workspace_id, actor_id, template_id = uuid4(), uuid4(), uuid4()
        user_workspace_id = uuid4()
        self.assertNotEqual(workspace_id, user_workspace_id)
        streams = [
            {"key": "fan", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ_WRITE", "default": True},
            {"key": "reported", "type": "BOOLEAN", "channelKind": "STATE",
             "direction": "READ"},
            {"key": "temperature", "type": "NUMBER", "channelKind": "TELEMETRY",
             "direction": "READ", "unit": "C", "min": -20, "max": 100},
        ]
        draft = {
            "id": str(template_id),
            "workspaceId": str(workspace_id),
            "status": "DRAFT",
            "schemaVersion": 1,
            "revision": 1,
            "latestPublishedVersionId": None,
            "name": "Synthetic 005 acceptance draft",
            "model": "G1_TEST_MODEL",
            "streams": streams,
            "commands": [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
            "createdAt": "2026-12-01T00:00:00Z",
            "updatedAt": "2026-12-01T00:00:00Z",
        }

        def error(path, code):
            """Tạo response contract tổng hợp giữ correlation UUID hợp lệ."""
            return {"error": {
                "code": "STREAM_INVALID",
                "message": "The template schema is invalid.",
                "details": {"fieldErrors": [{"path": path, "code": code}]},
                "correlationId": str(uuid4()),
            }}

        replies = [
            (201, draft),
            (200, draft),
            (422, error("/streams/1/key", "DUPLICATE")),
            (422, error("/commands/0/stream", "INCOMPATIBLE")),
            (200, draft),
            (422, error("/commands/0/stream", "INCOMPATIBLE")),
            (200, draft),
        ]
        create_audit = {
            "eventId": str(uuid4()),
            "eventType": "TEMPLATE_CREATED",
            "resourceType": "TEMPLATE",
            "resourceId": str(template_id),
            "outcome": "SUCCESS",
            "reasonCode": "TEMPLATE_CREATED",
        }
        sibling_template_id, version_id, sibling_version_id, second_version_id = (
            str(uuid4()) for _ in range(4)
        )
        device_id, device_audit_id = str(uuid4()), str(uuid4())
        self.assertNotEqual(str(template_id), sibling_template_id)
        published_name = "Synthetic 006 acceptance publish"
        sibling_name = "Synthetic 006 wrong family"

        def make_draft(template_id_value, name, revision, latest_published_version=None):
            return {
                **draft,
                "id": str(template_id_value),
                "name": name,
                "revision": revision,
                "latestPublishedVersionId": latest_published_version,
            }

        def make_version(version_id_value, template_id_value, name, number, source_revision):
            return {
                "id": str(version_id_value),
                "workspaceId": str(workspace_id),
                "templateId": str(template_id_value),
                "version": number,
                "schemaVersion": 1,
                "status": "PUBLISHED",
                "name": name,
                "model": "G1_TEST_MODEL",
                "streams": streams,
                "commands": draft["commands"],
                "sourceRevision": source_revision,
                "publishedAt": "2026-12-01T00:00:01Z",
            }

        def make_published(template_id_value, root_revision, version):
            return {
                "templateId": str(template_id_value),
                "revision": root_revision,
                "version": version,
            }

        def template_error(code, details=None):
            return {"error": {
                "code": code,
                "message": "The request is invalid.",
                "details": {} if details is None else details,
                "correlationId": str(uuid4()),
            }}

        template_state = {"roots": {}, "versions": [], "auditSuccess": []}

        def make_root(template_id_value, name, status, revision):
            return {
                "templateId": str(template_id_value),
                "name": name,
                "model": "G1_TEST_MODEL",
                "description": None,
                "status": status,
                "createdByUserId": str(actor_id),
                "revision": revision,
                "createdAt": "2026-12-01T00:00:00Z",
                "updatedAt": "2026-12-01T00:00:00Z",
            }

        def add_template_audit(event_type, resource_type, resource_id):
            template_state["auditSuccess"].append({
                "eventId": str(uuid4()),
                "eventType": event_type,
                "resourceType": resource_type,
                "resourceId": str(resource_id),
                "outcome": "SUCCESS",
                "reasonCode": event_type,
            })

        def add_version_row(version_id_value, template_id_value, name, number,
                            source_revision, digest):
            template_state["versions"].append({
                "templateId": str(template_id_value),
                "versionId": str(version_id_value),
                "version": number,
                "sourceRevision": source_revision,
                "name": name,
                "model": "G1_TEST_MODEL",
                "publishedByUserId": str(actor_id),
                "contentDigest": digest,
                "publishedAt": "2026-12-01T00:00:01Z",
            })

        def make_template_projection():
            draft_streams = [
                {
                    "templateId": root_id,
                    "key": stream["key"],
                    "displayName": stream["key"],
                    "type": stream["type"],
                    "direction": stream["direction"],
                    "channelKind": stream["channelKind"],
                    "unit": stream.get("unit"),
                    "min": stream.get("min"),
                    "max": stream.get("max"),
                    "stringMaxLength": stream.get("stringMaxLength"),
                    "defaultValue": stream.get("default"),
                    "revision": root["revision"],
                }
                for root_id, root in template_state["roots"].items()
                for stream in streams
            ]
            draft_capabilities = [
                {
                    "templateId": root_id,
                    "key": command["stream"],
                    "commandType": command["type"],
                    "safeValue": command["safeValue"],
                }
                for root_id in template_state["roots"]
                for command in draft["commands"]
            ]
            return {
                "templates": list(template_state["roots"].values()),
                "streams": draft_streams,
                "enumValues": [],
                "capabilities": draft_capabilities,
                "versions": list(template_state["versions"]),
                "auditSuccess": list(template_state["auditSuccess"]),
            }

        device_state = {"registered": False, "serial": None}

        def make_device_projection():
            capabilities = [{
                "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
            }]
            projection = {
                "scopeCounts": [
                    {"workspaceId": str(workspace_id),
                     "deviceCount": 1 if device_state["registered"] else 0},
                    {"workspaceId": str(user_workspace_id), "deviceCount": 0},
                ],
                "devices": [], "runtimes": [], "actuators": [],
                "capabilities": capabilities, "auditEvents": [],
            }
            if not device_state["registered"]:
                return projection
            projection["devices"] = [{
                "deviceId": device_id,
                "workspaceId": str(workspace_id),
                "templateVersionId": version_id,
                "ownerUserId": str(actor_id),
                "serial": device_state["serial"],
                "name": "Synthetic device acceptance race",
                "model": "G1_TEST_MODEL",
                "lifecycle": "REGISTERED",
                "revision": 1,
                "hardwareRevision": None,
                "firmwareVersion": None,
                "firmwareDigest": None,
                "createdAt": "2026-12-01T00:00:00Z",
                "updatedAt": "2026-12-01T00:00:00Z",
            }]
            projection["runtimes"] = [{
                "workspaceId": str(workspace_id), "deviceId": device_id,
                "presenceState": "UNKNOWN", "ingestionSequence": 0,
                "connectionGeneration": 0, "maintenanceEpoch": 0,
                "maintenance": "NONE", "lastSeenAt": None, "currentBootId": None,
            }]
            projection["actuators"] = [{
                "workspaceId": str(workspace_id), "deviceId": device_id,
                "streamKey": "fan", "templateVersionId": version_id,
                "manualEpoch": 0, "lastReportedValue": None, "lastReportedAt": None,
                "reportedSource": "NONE", "unresolvedCommandId": None,
            }]
            projection["auditEvents"] = [{
                "eventId": device_audit_id,
                "workspaceId": str(workspace_id),
                "actorId": str(actor_id),
                "eventType": "DEVICE_REGISTERED",
                "resourceType": "DEVICE",
                "resourceId": device_id,
                "outcome": "SUCCESS",
                "reasonCode": "DEVICE_REGISTRY_CREATED",
                "redactedDiff": {
                    "schema_version": 1, "phase": "MUTATION", "result": "COMMITTED",
                    "actor_type": "USER", "template_version_id": version_id,
                    "actuator_count": 1,
                },
            }]
            return projection

        template_projection_reads = []
        device_projection_reads = []

        def read_only_docker(*_args, input_text, check):
            self.assertFalse(check)
            if input_text == smoke.READ_ONLY_PROJECTION_SQL:
                template_projection_reads.append(input_text)
                projection = make_template_projection()
            elif input_text == smoke.READ_ONLY_DEVICE_PROJECTION_SQL:
                device_projection_reads.append(input_text)
                projection = make_device_projection()
            else:
                self.fail("unexpected owner observer query")
            return SimpleNamespace(returncode=0, stdout=json.dumps({
                "database": "iot_platform_lab",
                "role": "iot_lab_owner",
                "transactionReadOnly": "on",
                **projection,
            }))

        legacy_version_id = {"value": None}

        def seed_legacy_snapshot(statement, **kwargs):
            self.assertEqual(kwargs, {
                "role": "iot_lab_owner", "database": "iot_platform_lab", "check": False,
            })
            marker = "SELECT workspace_id,'"
            self.assertIn(marker, statement)
            seeded_id = statement.split(marker, 1)[1][:36]
            legacy_version_id["value"] = seeded_id
            add_version_row(seeded_id, template_id, published_name, 3, None, "d" * 64)
            return SimpleNamespace(returncode=0, stdout="")

        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            DATABASE="iot_platform_lab",
            docker=MagicMock(side_effect=read_only_docker),
            sql=MagicMock(side_effect=seed_legacy_snapshot),
        )
        opener = object()
        login = MagicMock(return_value="synthetic-bearer")
        sibling_draft = make_draft(sibling_template_id, sibling_name, 1)
        first_version = make_version(version_id, template_id, published_name, 1, 2)
        sibling_version = make_version(
            sibling_version_id, sibling_template_id, sibling_name, 1, 1,
        )
        second_version = make_version(second_version_id, template_id, published_name, 2, 4)
        initial_stages = [
            "WRITE_ACCEPTANCE_TEMPLATE_CREATE",
            "WRITE_ACCEPTANCE_TEMPLATE_READ_BEFORE",
            "WRITE_ACCEPTANCE_POST_DUPLICATE_KEY",
            "WRITE_ACCEPTANCE_POST_READ_SET_VALUE",
            "WRITE_ACCEPTANCE_TEMPLATE_PATCH_READ_BEFORE",
            "WRITE_ACCEPTANCE_PATCH_MATCHING_REVISION",
            "WRITE_ACCEPTANCE_TEMPLATE_PATCH_READ_AFTER",
        ]
        response_queue = [
            (stage, status, response)
            for stage, (status, response) in zip(initial_stages, replies)
        ]
        response_queue.extend([
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_DRAFT_PATCH", 200,
             make_draft(template_id, published_name, 2)),
            ("WRITE_ACCEPTANCE_TEMPLATE_SIBLING_CREATE", 201, sibling_draft),
            ("WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH", 200,
             make_published(sibling_template_id, 2, sibling_version)),
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_NO_IF_MATCH", 428,
             template_error("PRECONDITION_REQUIRED")),
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_BODY_REJECTED", 422,
             template_error("VALIDATION_ERROR")),
            ("WRITE_ACCEPTANCE_TEMPLATE_REGISTER_DEVICE_PINNED_TO_V1", 201, None),
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_STALE_RETRY", 412,
             template_error("VERSION_CONFLICT")),
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_IMMUTABLE_RETRY", 409,
             template_error("IMMUTABLE_SCHEMA")),
            ("WRITE_ACCEPTANCE_TEMPLATE_VERSION_EXACT_READ", 200, first_version),
            ("WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_EXACT", 200,
             {"items": [first_version], "nextCursor": None}),
            ("WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_WRONG_FAMILY", 200,
             {"items": [], "nextCursor": None}),
            ("WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_MISSING", 200,
             {"items": [], "nextCursor": None}),
            ("WRITE_ACCEPTANCE_TEMPLATE_VERSION_WRONG_FAMILY", 404,
             template_error("RESOURCE_NOT_FOUND")),
            ("WRITE_ACCEPTANCE_TEMPLATE_USER_LIST_DENIED", 403,
             template_error("FORBIDDEN")),
            ("WRITE_ACCEPTANCE_TEMPLATE_USER_EXACT_DENIED", 403,
             template_error("FORBIDDEN")),
            ("WRITE_ACCEPTANCE_TEMPLATE_USER_PUBLISH_DENIED", 403,
             template_error("FORBIDDEN")),
            ("WRITE_ACCEPTANCE_TEMPLATE_CLONE_PUBLISHED_VERSION", 200,
             make_draft(template_id, published_name, 4, version_id)),
            ("WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_SECOND", 200,
             make_published(template_id, 5, second_version)),
            ("WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_SECOND", 200,
             {"items": [second_version], "nextCursor": None}),
            ("WRITE_ACCEPTANCE_TEMPLATE_RECOVERY_FIRST_AFTER_LATER_PUBLISH", 200,
             {"items": [first_version], "nextCursor": None}),
            ("WRITE_ACCEPTANCE_TEMPLATE_VERSIONS_FIRST_PAGE", 200,
             {"items": [first_version], "nextCursor": "cursor-v1"}),
            ("WRITE_ACCEPTANCE_TEMPLATE_CURSOR_FILTER_MISMATCH", 422,
             template_error("CURSOR_INVALID")),
            ("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_SOURCE_CLONE", 200,
             make_draft(template_id, published_name, 6, second_version_id)),
            ("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_EXACT_READ", 200,
             lambda _request: make_version(
                 legacy_version_id["value"], template_id, published_name, 3, None,
             )),
            ("WRITE_ACCEPTANCE_TEMPLATE_LEGACY_FILTER_EMPTY", 200,
             {"items": [], "nextCursor": None}),
        ])
        race_responses = {
            "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_A": (
                200, make_published(template_id, 3, first_version),
            ),
            "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_B": (
                412, template_error("VERSION_CONFLICT"),
            ),
        }
        expected_http_stages = [stage for stage, _status, _response in response_queue]
        expected_http_stages.extend(race_responses)
        seen_http_stages = []
        race_lock = threading.Lock()

        def apply_http_mutation(stage, request):
            if stage == "WRITE_ACCEPTANCE_TEMPLATE_CREATE":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, "Synthetic 005 acceptance draft", "DRAFT", 1,
                )
                template_state["auditSuccess"].append(create_audit)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_DRAFT_PATCH":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, published_name, "DRAFT", 2,
                )
                add_template_audit("TEMPLATE_DRAFT_CHANGED", "TEMPLATE", template_id)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_CREATE":
                template_state["roots"][sibling_template_id] = make_root(
                    sibling_template_id, sibling_name, "DRAFT", 1,
                )
                add_template_audit("TEMPLATE_CREATED", "TEMPLATE", sibling_template_id)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH":
                template_state["roots"][sibling_template_id] = make_root(
                    sibling_template_id, sibling_name, "PUBLISHED", 2,
                )
                add_version_row(
                    sibling_version_id, sibling_template_id, sibling_name, 1, 1, "c" * 64,
                )
                add_template_audit("TEMPLATE_PUBLISHED", "TEMPLATE_VERSION", sibling_version_id)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_A":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, published_name, "PUBLISHED", 3,
                )
                add_version_row(version_id, template_id, published_name, 1, 2, "a" * 64)
                add_template_audit("TEMPLATE_PUBLISHED", "TEMPLATE_VERSION", version_id)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_REGISTER_DEVICE_PINNED_TO_V1":
                request_body = json.loads(request.data)
                self.assertEqual(request_body["templateVersionId"], version_id)
                device_state["registered"] = True
                device_state["serial"] = request_body["serial"]
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_CLONE_PUBLISHED_VERSION":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, published_name, "DRAFT", 4,
                )
                add_template_audit("TEMPLATE_DRAFT_CHANGED", "TEMPLATE", template_id)
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_SECOND":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, published_name, "PUBLISHED", 5,
                )
                add_version_row(
                    second_version_id, template_id, published_name, 2, 4, "b" * 64,
                )
                add_template_audit(
                    "TEMPLATE_PUBLISHED", "TEMPLATE_VERSION", second_version_id,
                )
            elif stage == "WRITE_ACCEPTANCE_TEMPLATE_LEGACY_SOURCE_CLONE":
                template_state["roots"][str(template_id)] = make_root(
                    template_id, published_name, "DRAFT", 6,
                )
                add_template_audit("TEMPLATE_DRAFT_CHANGED", "TEMPLATE", template_id)

        def respond_to_http(_opener, request, stage):
            seen_http_stages.append(stage)
            if stage in race_responses:
                with race_lock:
                    status, response = race_responses[stage]
            else:
                self.assertTrue(response_queue, f"unexpected HTTP stage: {stage}")
                expected_stage, status, response = response_queue.pop(0)
                self.assertEqual(stage, expected_stage)
            if callable(response):
                response = response(request)
            if (stage == "WRITE_ACCEPTANCE_TEMPLATE_REGISTER_DEVICE_PINNED_TO_V1"
                    and response is None):
                request_body = json.loads(request.data)
                response = {
                    "id": device_id,
                    "workspaceId": str(workspace_id),
                    "ownerId": str(actor_id),
                    "templateVersionId": version_id,
                    "serial": request_body["serial"],
                    "name": "Synthetic device acceptance race",
                    "model": "G1_TEST_MODEL",
                    "room": None,
                    "tags": [],
                    "lifecycle": "REGISTERED",
                    "connectivity": "UNKNOWN",
                    "lastSeen": None,
                    "firmwareVersion": None,
                    "firmwareDigest": None,
                    "hardwareRevision": None,
                    "credentialStatus": "PROVISIONING",
                    "maintenance": "NONE",
                    "capabilities": [{
                        "type": "SET_VALUE", "stream": "fan", "safeValue": False,
                    }],
                    "revision": 1,
                    "createdAt": "2026-12-01T00:00:00Z",
                    "updatedAt": "2026-12-01T00:00:00Z",
                    "nextStep": {"type": "SELECT_SETUP_METHOD", "methods": ["USB", "QR_BLE"]},
                }
            apply_http_mutation(stage, request)
            return status, response

        http_json = MagicMock(side_effect=respond_to_http)

        receipt = smoke.run_template_acceptance_smoke(
            database,
            "iot_platform_lab",
            "http://127.0.0.1:3000",
            opener,
            "Synthetic-only-Password-42!",
            {
                "workspaceId": str(workspace_id),
                "userWorkspaceId": str(user_workspace_id),
                "adminUserId": str(actor_id),
                "adminEmail": "synthetic@example.invalid",
            },
            login,
            http_json,
        )

        self.assertEqual([case["scenario"] for case in receipt["cases"]], [
            "POST_DUPLICATE_KEY",
            "POST_READ_SET_VALUE",
            "PATCH_MATCHING_REVISION",
            "PUBLISH_DRAFT_PATCH",
            "SIBLING_SOURCE_REVISION_FIXTURE",
            "PUBLISH_NO_IF_MATCH",
            "PUBLISH_BODY_REJECTED",
            "PUBLISH_SAME_REVISION_RACE",
            "PUBLISH_STALE_RETRY",
            "PUBLISH_IMMUTABLE_RETRY",
            "VERSION_EXACT_READ",
            "RECOVERY_EXACT",
            "RECOVERY_WRONG_FAMILY_EMPTY",
            "RECOVERY_MISSING_EMPTY",
            "VERSION_WRONG_FAMILY_DENIED",
            "USER_LIBRARY_AND_PUBLISH_DENIED",
            "CLONE_PUBLISHED_VERSION",
            "PUBLISH_SECOND_RESPONSE",
            "DEVICE_PIN_AND_SNAPSHOT_STABLE_AFTER_LATER_PUBLISH",
            "RECOVERY_SECOND",
            "RECOVERY_FIRST_AFTER_LATER_PUBLISH",
            "CURSOR_FILTER_MISMATCH_DENIED",
            "LEGACY_NULL_SOURCE_REVISION_SEEDED",
            "LEGACY_EXACT_READ_NULL_SOURCE_REVISION",
            "LEGACY_SOURCE_REVISION_FILTER_EMPTY",
        ])
        self.assertTrue(all(case["databaseUnchanged"] for case in receipt["cases"][:3]))
        self.assertEqual(receipt["cases"][2]["revision"], 1)
        self.assertEqual([case["status"] for case in receipt["cases"][:7]], [
            422, 422, 422, 200, 200, 428, 422,
        ])
        race_case = receipt["cases"][7]
        self.assertEqual(race_case["winnerStatus"], 200)
        self.assertEqual(race_case["loser"]["status"], 412)
        self.assertEqual(race_case["publishSuccessAudits"], 1)
        self.assertEqual(race_case["loserSuccessAudits"], 0)
        self.assertEqual([case["status"] for case in receipt["cases"][8:15]], [
            412, 409, 200, 200, 200, 200, 404,
        ])
        self.assertEqual(
            [request["status"] for request in receipt["cases"][15]["requests"]],
            [403, 403, 403],
        )
        self.assertTrue(receipt["cases"][15]["databaseUnchanged"])
        self.assertEqual([case["status"] for case in receipt["cases"][16:18]], [200, 200])
        device_case = receipt["cases"][18]
        self.assertEqual(device_case["registeredStatus"], 201)
        self.assertTrue(device_case["devicePinStable"])
        self.assertTrue(device_case["snapshotUuidStable"])
        self.assertTrue(device_case["snapshotSourceRevisionStable"])
        self.assertTrue(device_case["snapshotDigestStable"])
        self.assertEqual([case["status"] for case in receipt["cases"][19:22]], [
            200, 200, 422,
        ])
        self.assertEqual(receipt["cases"][22]["version"], 3)
        self.assertIsNone(receipt["cases"][22]["sourceRevision"])
        self.assertEqual([case["status"] for case in receipt["cases"][23:]], [200, 200])
        self.assertEqual(receipt["finalDatabase"]["counts"]["auditSuccess"], 8)
        self.assertEqual(database.docker.call_count, 39)
        self.assertEqual(len(template_projection_reads), 36)
        self.assertEqual(len(device_projection_reads), 3)
        self.assertEqual(database.sql.call_count, 1)
        self.assertEqual(response_queue, [])
        self.assertCountEqual(seen_http_stages, expected_http_stages)
        self.assertEqual(http_json.call_count, 34)
        requests_by_stage = {
            call.args[2]: call.args[1] for call in http_json.call_args_list
        }
        for stage in (
                "WRITE_ACCEPTANCE_TEMPLATE_SIBLING_PUBLISH",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_NO_IF_MATCH",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_A",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_RACE_B",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_STALE_RETRY",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_IMMUTABLE_RETRY",
                "WRITE_ACCEPTANCE_TEMPLATE_USER_PUBLISH_DENIED",
                "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_SECOND"):
            self.assertEqual(requests_by_stage[stage].method, "POST")
            self.assertIsNone(requests_by_stage[stage].data)
        self.assertEqual(json.loads(requests_by_stage[
            "WRITE_ACCEPTANCE_TEMPLATE_PUBLISH_BODY_REJECTED"
        ].data), {})
        create_request = http_json.call_args_list[0].args[1]
        self.assertEqual(create_request.method, "POST")
        self.assertEqual(json.loads(create_request.data), {
            "name": "Synthetic 005 acceptance draft",
            "model": "G1_TEST_MODEL",
            "streams": streams,
            "commands": [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
        })
        patch_request = http_json.call_args_list[5].args[1]
        self.assertEqual(patch_request.method, "PATCH")
        self.assertEqual(patch_request.headers["If-match"], '"1"')
        patch_body = json.loads(patch_request.data)
        self.assertEqual(patch_body["name"], "Synthetic 005 patch candidate")
        self.assertEqual([stream["key"] for stream in patch_body["streams"]], [
            "fan", "reported", "temperature",
        ])
        self.assertEqual(patch_body["streams"][0]["direction"], "READ")
        self.assertNotIn("commands", patch_body)
        login.assert_called_once_with(
            opener, "http://127.0.0.1:3000", "synthetic@example.invalid",
            "Synthetic-only-Password-42!", str(actor_id),
            "WRITE_ACCEPTANCE_TEMPLATE_ADMIN",
        )

    def test_device_runner_rejects_numeric_winner_ids_before_uuid_parsing(self):
        """ID winner numeric phải dừng bằng marker cố định tại cả ranh giới DTO và race."""
        workspace_id, secondary_id, actor_id, version_id = (uuid4() for _ in range(4))
        capabilities = [{
            "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
        }]
        empty_projection = {
            "scopeCounts": [
                {"workspaceId": str(workspace_id), "deviceCount": 0},
                {"workspaceId": str(secondary_id), "deviceCount": 0},
            ],
            "devices": [], "runtimes": [], "actuators": [],
            "capabilities": capabilities, "auditEvents": [],
        }
        serial = "INT0508-DEVICE-0123456789abcdef"
        registered_dto = {
            "id": 123,
            "workspaceId": str(workspace_id),
            "ownerId": str(actor_id),
            "templateVersionId": str(version_id),
            "serial": serial,
            "name": "Synthetic device acceptance race",
            "model": "G1_TEST_MODEL",
            "room": None,
            "tags": [],
            "lifecycle": "REGISTERED",
            "connectivity": "UNKNOWN",
            "lastSeen": None,
            "firmwareVersion": None,
            "firmwareDigest": None,
            "hardwareRevision": None,
            "credentialStatus": "PROVISIONING",
            "maintenance": "NONE",
            "capabilities": [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
            "revision": 1,
            "createdAt": "2026-12-01T00:00:00Z",
            "updatedAt": "2026-12-01T00:00:00Z",
            "nextStep": {"type": "SELECT_SETUP_METHOD", "methods": ["USB", "QR_BLE"]},
        }
        scope_error = {"error": {
            "code": "VALIDATION_ERROR",
            "message": "The request is invalid.",
            "details": {"fieldErrors": [{"path": "/workspaceId", "code": "UNKNOWN"}]},
            "correlationId": str(uuid4()),
        }}
        conflict = {"error": {
            "code": "DEVICE_EXISTS",
            "message": "A device with this serial already exists.",
            "details": {},
            "correlationId": str(uuid4()),
        }}

        def http_json(client, request, stage):
            """Trả envelope scope hoặc hai kết quả race với ID winner cố ý sai kiểu."""
            if stage == "WRITE_ACCEPTANCE_DEVICE_SCOPE":
                return 422, scope_error
            if stage == "WRITE_ACCEPTANCE_DEVICE_RACE_ONE":
                return 201, registered_dto
            return 409, conflict

        first_client, second_client = object(), object()
        database = SimpleNamespace()
        read_projection = MagicMock(return_value=empty_projection)
        fixture = {
            "workspaceId": str(workspace_id),
            "userWorkspaceId": str(secondary_id),
            "adminUserId": str(actor_id),
            "templateVersionId": str(version_id),
            "deviceAcceptanceSerial": serial,
            "adminEmail": "synthetic@example.invalid",
        }
        with patch.object(smoke, "read_device_database_projection", read_projection):
            with self.assertRaisesRegex(
                    RuntimeError, "^WRITE_ACCEPTANCE_DEVICE_RACE_OUTCOMES$"):
                smoke.run_device_acceptance_smoke(
                    database, "iot_platform_lab", "http://127.0.0.1:3000",
                    first_client, "Synthetic-only-Password-42!", fixture,
                    MagicMock(return_value="synthetic-bearer"), http_json,
                    opener_factory=MagicMock(return_value=second_client),
                )

        self.assertEqual(read_projection.call_count, 4)
        self.assertEqual(type(registered_dto["id"]), int)
        for field in ("id", "workspaceId", "ownerId", "templateVersionId"):
            with self.subTest(dto_id_field=field):
                invalid_dto = {**registered_dto, field: 123}
                with self.assertRaisesRegex(
                        RuntimeError, "^WRITE_ACCEPTANCE_DEVICE_RACE_DTO$"):
                    smoke._validate_registered_device(
                        invalid_dto, workspace_id, actor_id, version_id,
                        serial, registered_dto["capabilities"], include_next_step=True,
                    )

    def test_device_scope_error_body_timeout_still_reads_post_request_snapshot(self):
        """Timeout khi đọc HTTPError 422 vẫn phải kiểm tra snapshot DB sau request."""
        workspace_id, secondary_id, actor_id, version_id = (uuid4() for _ in range(4))
        serial = "INT0508-DEVICE-0123456789abcdef"
        empty_projection = {
            "scopeCounts": [
                {"workspaceId": str(workspace_id), "deviceCount": 0},
                {"workspaceId": str(secondary_id), "deviceCount": 0},
            ],
            "devices": [], "runtimes": [], "actuators": [], "auditEvents": [],
            "capabilities": [{
                "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
            }],
        }
        response_error = urllib.error.HTTPError(
            "http://127.0.0.1:3000/api/v1/devices", 422, "synthetic response", {},
            SimpleNamespace(close=MagicMock()),
        )
        response_error.read = MagicMock(side_effect=TimeoutError("synthetic body timeout"))
        opener = SimpleNamespace(open=MagicMock(side_effect=response_error))
        first_client, second_client = object(), object()
        database = SimpleNamespace()
        read_projection = MagicMock(side_effect=[empty_projection, empty_projection])
        fixture = {
            "workspaceId": str(workspace_id),
            "userWorkspaceId": str(secondary_id),
            "adminUserId": str(actor_id),
            "templateVersionId": str(version_id),
            "deviceAcceptanceSerial": serial,
            "adminEmail": "synthetic@example.invalid",
        }
        with patch.object(smoke, "read_device_database_projection", read_projection):
            with self.assertRaisesRegex(
                    RuntimeError, "^WRITE_ACCEPTANCE_DEVICE_SCOPE_UNAVAILABLE$"):
                smoke.run_device_acceptance_smoke(
                    database, "iot_platform_lab", "http://127.0.0.1:3000",
                    opener, "Synthetic-only-Password-42!", fixture,
                    MagicMock(return_value="synthetic-bearer"),
                    integrated._denial_http_json,
                    opener_factory=MagicMock(return_value=second_client),
                )

        self.assertEqual(response_error.read.call_count, 1)
        self.assertEqual(read_projection.call_count, 2)
        self.assertEqual(read_projection.call_args_list[0].args[0], database)

    def test_device_runner_rejects_scope_field_and_serializes_one_concurrent_registration(self):
        """Kiểm scope 422 không đổi DB rồi race hai client thành đúng một registration."""
        workspace_id, secondary_id, actor_id, version_id = (uuid4() for _ in range(4))
        device_id, audit_id = uuid4(), uuid4()
        serial = "INT0508-DEVICE-0123456789abcdef"
        capabilities = [{
            "streamKey": "fan", "commandType": "SET_VALUE", "safeValue": False,
        }]
        empty_projection = {
            "scopeCounts": [
                {"workspaceId": str(workspace_id), "deviceCount": 0},
                {"workspaceId": str(secondary_id), "deviceCount": 0},
            ],
            "devices": [], "runtimes": [], "actuators": [],
            "capabilities": capabilities, "auditEvents": [],
        }
        device_row = {
            "deviceId": str(device_id),
            "workspaceId": str(workspace_id),
            "templateVersionId": str(version_id),
            "ownerUserId": str(actor_id),
            "serial": serial,
            "name": "Synthetic device acceptance race",
            "model": "G1_TEST_MODEL",
            "lifecycle": "REGISTERED",
            "revision": 1,
            "hardwareRevision": None,
            "firmwareVersion": None,
            "firmwareDigest": None,
            "createdAt": "2026-12-01T00:00:00Z",
            "updatedAt": "2026-12-01T00:00:00Z",
        }
        runtime_row = {
            "workspaceId": str(workspace_id),
            "deviceId": str(device_id),
            "presenceState": "UNKNOWN",
            "ingestionSequence": 0,
            "connectionGeneration": 0,
            "maintenanceEpoch": 0,
            "maintenance": "NONE",
            "lastSeenAt": None,
            "currentBootId": None,
        }
        actuator_row = {
            "workspaceId": str(workspace_id),
            "deviceId": str(device_id),
            "streamKey": "fan",
            "templateVersionId": str(version_id),
            "manualEpoch": 0,
            "lastReportedValue": None,
            "lastReportedAt": None,
            "reportedSource": "NONE",
            "unresolvedCommandId": None,
        }
        audit_row = {
            "eventId": str(audit_id),
            "workspaceId": str(workspace_id),
            "actorId": str(actor_id),
            "eventType": "DEVICE_REGISTERED",
            "resourceType": "DEVICE",
            "resourceId": str(device_id),
            "outcome": "SUCCESS",
            "reasonCode": "DEVICE_REGISTRY_CREATED",
            "redactedDiff": {
                "schema_version": 1,
                "phase": "MUTATION",
                "result": "COMMITTED",
                "actor_type": "USER",
                "template_version_id": str(version_id),
                "actuator_count": 1,
            },
        }
        final_projection = {
            "scopeCounts": [
                {"workspaceId": str(workspace_id), "deviceCount": 1},
                {"workspaceId": str(secondary_id), "deviceCount": 0},
            ],
            "devices": [device_row], "runtimes": [runtime_row],
            "actuators": [actuator_row], "capabilities": capabilities,
            "auditEvents": [audit_row],
        }
        db_results = []
        patched_projection = {
            **final_projection,
            "devices": [{**device_row, "revision": 2, "updatedAt": "2026-12-01T00:00:02+00:00"}],
        }
        for projection in (empty_projection, empty_projection, empty_projection,
                           final_projection, patched_projection):
            db_results.append(SimpleNamespace(
                returncode=0,
                stdout=json.dumps({
                    "database": "iot_platform_lab",
                    "role": "iot_lab_owner",
                    "transactionReadOnly": "on",
                    **projection,
                }),
            ))
        run_id = uuid4()
        nonowner_id = uuid4()
        admin_email = f"integrated-{run_id}-0@example.invalid"
        nonowner_email = f"integrated-{run_id}-3@example.invalid"
        database = SimpleNamespace(
            CONTAINER="a" * 64,
            ADMIN="iot_lab_owner",
            docker=MagicMock(side_effect=db_results),
            sql=MagicMock(side_effect=[
                SimpleNamespace(
                    returncode=0,
                    stdout=f"{nonowner_id}|{nonowner_email}\n",
                ),
                SimpleNamespace(returncode=0, stdout=""),
            ]),
        )
        nonowner_client = SimpleNamespace()
        first_client = SimpleNamespace()
        second_client = object()
        opener_factory = MagicMock(side_effect=[second_client, nonowner_client])
        login = MagicMock(side_effect=[
            "synthetic-token-one", "synthetic-token-two", "synthetic-token-nonowner",
        ])
        http_barrier = threading.Barrier(2)
        request_lock = threading.Lock()
        race_count = [0]

        def error_response(code, path, field_code):
            """Tạo envelope validation tổng hợp với correlation UUID đúng contract."""
            return {"error": {
                "code": code,
                "message": "The request is invalid.",
                "details": {"fieldErrors": [{"path": path, "code": field_code}]},
                "correlationId": str(uuid4()),
            }}

        registered_dto = {
            "id": str(device_id),
            "workspaceId": str(workspace_id),
            "ownerId": str(actor_id),
            "templateVersionId": str(version_id),
            "serial": serial,
            "name": "Synthetic device acceptance race",
            "model": "G1_TEST_MODEL",
            "room": None,
            "tags": [],
            "lifecycle": "REGISTERED",
            "connectivity": "UNKNOWN",
            "lastSeen": None,
            "firmwareVersion": None,
            "firmwareDigest": None,
            "hardwareRevision": None,
            "credentialStatus": "PROVISIONING",
            "maintenance": "NONE",
            "capabilities": [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
            "revision": 1,
            "createdAt": "2026-12-01T00:00:00Z",
            "updatedAt": "2026-12-01T00:00:00Z",
            "nextStep": {"type": "SELECT_SETUP_METHOD", "methods": ["USB", "QR_BLE"]},
        }
        detail_dto = {key: value for key, value in registered_dto.items() if key != "nextStep"}
        detail_dto.update({
            "templateSnapshot": {
                "id": str(version_id),
                "schemaVersion": 1,
                "model": "G1_TEST_MODEL",
                "streams": [{
                    "key": "fan", "type": "BOOLEAN", "channelKind": "STATE",
                    "direction": "READ_WRITE", "default": True,
                }],
                "commands": [{
                    "type": "SET_VALUE", "stream": "fan", "safeValue": False,
                }],
            },
            "snapshotAt": "2026-12-01T00:00:01Z",
        })

        class DetailResponse:
            """Trả JSON local cùng header để kiểm helper không bỏ qua Cache-Control."""
            def __init__(self, status, value):
                self.status = status
                self.value = value
                self.headers = {"Cache-Control": "private, no-store"}

            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return None

            def getcode(self):
                return self.status

            def read(self, _limit):
                return json.dumps(self.value).encode("utf-8")

        patched_detail = None

        def detail_open(request, timeout):
            """Mô phỏng riêng transport helper; luồng provider thật chạy qua disposable lab."""
            self.assertEqual(timeout, 15)
            request_headers = {name.lower(): value for name, value in request.header_items()}
            requested_id = request.full_url.rsplit("/", 1)[-1]
            if (requested_id == str(device_id)
                    and request_headers["x-workspace-id"] == str(workspace_id)
                    and request_headers["authorization"] == "Bearer synthetic-token-one"):
                nonlocal patched_detail
                if request.method == "PATCH":
                    self.assertEqual(request_headers["if-match"], '"1"')
                    self.assertEqual(json.loads(request.data),
                                     {"room": "Synthetic metadata room", "tags": ["stock-cas"]})
                    patched = {
                        **detail_dto, **json.loads(request.data), "revision": 2,
                        "updatedAt": "2026-12-01T00:00:02Z",
                    }
                    patched_detail = patched
                    return DetailResponse(200, {key: value for key, value in patched.items()
                                                if key in smoke.DEVICE_DETAIL_BASE_FIELDS})
                return DetailResponse(200, patched_detail or detail_dto)
            return DetailResponse(404, {
                "error": {
                    "code": "RESOURCE_NOT_FOUND",
                    "message": "The requested resource was not found.",
                    "details": {},
                    "correlationId": str(uuid4()),
                },
            })

        first_client.open = MagicMock(side_effect=detail_open)
        nonowner_client.open = MagicMock(side_effect=detail_open)

        def http_json(client, request, stage):
            """Mô phỏng response scoped và buộc cả hai request race vào cùng barrier."""
            body = json.loads(request.data) if request.data is not None else None
            if request.method == "POST" and "workspaceId" in body:
                return 422, error_response("VALIDATION_ERROR", "/workspaceId", "UNKNOWN")
            if request.method == "POST":
                http_barrier.wait(timeout=5)
                with request_lock:
                    race_count[0] += 1
                    winner = race_count[0] == 1
                if winner:
                    return 201, registered_dto
                return 409, {
                    "error": {
                        "code": "DEVICE_EXISTS",
                        "message": "A device with this serial already exists.",
                        "details": {},
                        "correlationId": str(uuid4()),
                    },
                }
            return 200, {
                "items": [{key: value for key, value in registered_dto.items()
                            if key != "nextStep"}],
                "nextCursor": None,
            }

        http_client = MagicMock(side_effect=http_json)
        receipt = smoke.run_device_acceptance_smoke(
            database,
            "iot_platform_lab",
            "http://127.0.0.1:3000",
            first_client,
            "Synthetic-only-Password-42!",
            {
                "workspaceId": str(workspace_id),
                "userWorkspaceId": str(secondary_id),
                "adminUserId": str(actor_id),
                "templateVersionId": str(version_id),
                "deviceAcceptanceSerial": serial,
                "adminEmail": admin_email,
            },
            login,
            http_client,
            opener_factory=opener_factory,
        )

        self.assertEqual(receipt["phase"], "device")
        self.assertEqual(receipt["scopeCase"]["status"], 422)
        self.assertEqual(receipt["scopeCase"]["field"], "/workspaceId")
        self.assertEqual(receipt["scopeCase"]["fieldCode"], "UNKNOWN")
        self.assertTrue(receipt["scopeCase"]["databaseUnchanged"])
        self.assertEqual(receipt["race"]["statuses"], [201, 409])
        self.assertTrue(receipt["race"]["oneDeviceRuntimeActuatorSetAudit"])
        self.assertTrue(receipt["race"]["secondaryScopeEmpty"])
        self.assertTrue(receipt["race"]["recoveryMatchesWinner"])
        self.assertEqual(receipt["detail"]["status"], 200)
        self.assertEqual(receipt["detail"]["cacheControl"], "private, no-store")
        self.assertTrue(receipt["detail"]["pinMatchesDevice"])
        self.assertTrue(receipt["detail"]["capabilitiesMatchPinnedCommands"])
        self.assertEqual(receipt["detailDenials"]["missingStatus"], 404)
        self.assertEqual(receipt["detailDenials"]["foreignStatus"], 404)
        self.assertEqual(receipt["detailDenials"]["sameWorkspaceNonOwnerStatus"], 404)
        self.assertTrue(receipt["detailDenials"]["sameResourceNotFound"])
        self.assertEqual(receipt["metadataCas"], {
            "status": 200, "cacheControl": "private, no-store",
            "revisionIncremented": True, "pinnedReadback": True,
        })
        self.assertEqual(database.docker.call_count, 5)
        self.assertEqual(database.sql.call_count, 2)
        self.assertIn(
            "AND NOT account.must_change_password",
            database.sql.call_args_list[0].args[0],
        )
        self.assertEqual(login.call_count, 3)
        self.assertIsNot(login.call_args_list[0].args[0], login.call_args_list[1].args[0])
        self.assertEqual(login.call_args_list[2].args[2], nonowner_email)
        self.assertEqual(login.call_args_list[2].args[4], str(nonowner_id))
        self.assertEqual(race_count[0], 2)
        self.assertEqual(len(http_client.call_args_list), 4)
        self.assertEqual(first_client.open.call_count, 5)
        nonowner_client.open.assert_called_once()
        self.assertIn("'USER',1", database.sql.call_args_list[1].args[0])
        self.assertNotRegex(database.sql.call_args_list[1].args[0], r"(?i)\b(devices|device_runtime|actuators)\b")
        requests = [call.args[1] for call in http_client.call_args_list]
        invalid_request = next(
            request for request in requests
            if request.method == "POST" and "workspaceId" in json.loads(request.data)
        )
        self.assertEqual(json.loads(invalid_request.data)["workspaceId"], str(secondary_id))
        registration_requests = [
            request for request in requests
            if request.method == "POST" and "workspaceId" not in json.loads(request.data)
        ]
        self.assertEqual(len(registration_requests), 2)
        self.assertTrue(all(json.loads(request.data)["serial"] == serial
                            for request in registration_requests))
        self.assertEqual(
            {id(call.args[0]) for call in http_client.call_args_list
             if "DEVICE_RACE" in call.args[2]},
            {id(first_client), id(second_client)},
        )
        for call in database.docker.call_args_list:
            sql = call.kwargs["input_text"]
            self.assertIn("BEGIN READ ONLY;", sql)
            self.assertNotRegex(sql, r"(?i)\b(INSERT|UPDATE|DELETE|DROP|ALTER)\b")

        self.assertEqual(
            smoke._assert_device_race_projection(
                final_projection, workspace_id, secondary_id, actor_id,
                version_id, serial, str(device_id),
            ),
            [{"type": "SET_VALUE", "stream": "fan", "safeValue": False}],
        )
        invalid_audit_diffs = {
            "missing_key": {
                key: value for key, value in audit_row["redactedDiff"].items()
                if key != "actor_type"
            },
            "extra_key": {
                **audit_row["redactedDiff"], "unexpected": "synthetic",
            },
            "boolean_schema_version": {
                **audit_row["redactedDiff"], "schema_version": True,
            },
            "float_actuator_count": {
                **audit_row["redactedDiff"], "actuator_count": 1.0,
            },
            "wrong_phase_type": {
                **audit_row["redactedDiff"], "phase": 1,
            },
            "wrong_result": {
                **audit_row["redactedDiff"], "result": "DENIED",
            },
            "wrong_actor_type": {
                **audit_row["redactedDiff"], "actor_type": "ANONYMOUS",
            },
            "wrong_template_version": {
                **audit_row["redactedDiff"], "template_version_id": str(uuid4()),
            },
        }
        for case, redacted_diff in invalid_audit_diffs.items():
            with self.subTest(audit_diff_case=case):
                invalid_projection = json.loads(json.dumps(final_projection))
                invalid_projection["auditEvents"][0]["redactedDiff"] = redacted_diff
                with self.assertRaisesRegex(
                        RuntimeError,
                        "^WRITE_ACCEPTANCE_DEVICE_RACE_CHECK_AUDIT_DIFF_SIGNATURE$"):
                    smoke._assert_device_race_projection(
                        invalid_projection, workspace_id, secondary_id, actor_id,
                        version_id, serial, str(device_id),
                    )

    def test_integrated_runner_rejects_unverified_port_and_unimplemented_phase_before_preflight(self):
        """Mode server-only fail-closed trước Docker nếu verify, port hoặc phase không đúng."""
        with patch.object(integrated, "ensure_denial_port_available") as port_check:
            cases = (
                ((False, 3000), {"write_acceptance_smoke": "template"}, "requires verified mode"),
                ((True, 3001), {"write_acceptance_smoke": "template"}, "requires verified mode"),
                ((True, 3001), {"write_acceptance_smoke": "device"}, "requires verified mode"),
                ((True, 3000), {"write_acceptance_smoke": "publish"}, "Unsupported integrated"),
                ((True, 3000), {
                    "denial_smoke": True, "write_acceptance_smoke": "template",
                }, "mutually exclusive"),
            )
            for arguments, options, expected in cases:
                with self.subTest(arguments=arguments, options=options):
                    with self.assertRaisesRegex(ValueError, expected):
                        integrated.run(*arguments, **options)
            port_check.assert_not_called()


if __name__ == "__main__":
    unittest.main()
