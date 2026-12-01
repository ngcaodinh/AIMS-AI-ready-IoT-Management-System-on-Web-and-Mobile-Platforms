"""Kiểm tra hợp đồng HTTP và oracle read-only cho lát chấp nhận template 005."""

import json
import sys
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

    def test_projection_comparison_detects_row_revision_schema_and_audit_changes(self):
        """So sánh toàn projection đã chuẩn hóa để phát hiện mọi commit một phần."""
        before = {
            "templates": [{"revision": 1}],
            "streams": [{"key": "temperature", "revision": 1}],
            "enumValues": [],
            "capabilities": [],
            "versions": [],
            "auditSuccess": [{"eventType": "TEMPLATE_CREATED"}],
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

    def test_create_201_dto_order_or_typed_mismatch_has_distinct_marker_and_stops(self):
        """201 DTO phải khớp chính xác; sai order hoặc typed value dừng trước negative cases."""
        workspace_id, actor_id, template_id = uuid4(), uuid4(), uuid4()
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
        projection = {
            "templates": [], "streams": [], "enumValues": [],
            "capabilities": [], "versions": [], "auditSuccess": [],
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
        opener = object()
        login = MagicMock(return_value="synthetic-bearer")
        http_json = MagicMock(side_effect=replies)

        receipt = smoke.run_template_acceptance_smoke(
            database,
            "iot_platform_lab",
            "http://127.0.0.1:3000",
            opener,
            "Synthetic-only-Password-42!",
            {
                "workspaceId": str(workspace_id),
                "adminUserId": str(actor_id),
                "adminEmail": "synthetic@example.invalid",
            },
            login,
            http_json,
        )

        self.assertEqual([case["scenario"] for case in receipt["cases"]], [
            "POST_DUPLICATE_KEY", "POST_READ_SET_VALUE", "PATCH_MATCHING_REVISION",
        ])
        self.assertTrue(all(case["databaseUnchanged"] for case in receipt["cases"]))
        self.assertEqual(receipt["cases"][2]["revision"], 1)
        self.assertEqual(receipt["finalDatabase"]["counts"]["auditSuccess"], 0)
        self.assertEqual(database.docker.call_count, 6)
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

    def test_integrated_runner_rejects_unverified_port_and_unimplemented_phase_before_preflight(self):
        """Mode server-only fail-closed trước Docker nếu verify, port hoặc phase không đúng."""
        with patch.object(integrated, "ensure_denial_port_available") as port_check:
            cases = (
                ((False, 3000), {"write_acceptance_smoke": "template"}, "requires verified mode"),
                ((True, 3001), {"write_acceptance_smoke": "template"}, "requires verified mode"),
                ((True, 3000), {"write_acceptance_smoke": "device"}, "Unsupported integrated"),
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
