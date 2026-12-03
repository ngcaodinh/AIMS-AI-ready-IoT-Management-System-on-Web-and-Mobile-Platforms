"""Kiểm hợp đồng FEAT-TN-065-A với DTO workspace đang dùng ở client."""

import json
import unittest
from datetime import datetime
from pathlib import Path
from unicodedata import normalize
from uuid import UUID

try:
    from test_templates_devices_contract import (
        load_json,
        matches_schema,
        resolve_reference,
    )
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import (
        load_json,
        matches_schema,
        resolve_reference,
    )


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
OPENAPI_PATH = CONTRACTS_ROOT / "openapi" / "workspaces.v1.json"
AUTH_OPENAPI_PATH = CONTRACTS_ROOT / "openapi" / "auth.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures" / "api" / "workspaces.v1.json"


class WorkspaceContractTests(unittest.TestCase):
    """Khóa workspace create và active detail trên cùng wire contract v1."""

    @classmethod
    def setUpClass(cls):
        """Nạp companion contract, auth baseline và fixture tổng hợp một lần."""
        cls.openapi = load_json(OPENAPI_PATH)
        cls.auth = load_json(AUTH_OPENAPI_PATH)
        cls.fixtures = load_json(FIXTURE_PATH)
        cls.operations = {
            operation["operationId"]: operation
            for path in cls.openapi["paths"].values()
            for operation in path.values()
        }
        cls.scenarios = {
            scenario["id"]: scenario for scenario in cls.fixtures["scenarios"]
        }

    def _response_schema(self, operation_id, status):
        """Resolve schema phản hồi theo tài liệu sở hữu reference để kiểm đúng body."""
        response = self.operations[operation_id]["responses"][str(status)]
        document = OPENAPI_PATH
        if "$ref" in response:
            document, response = resolve_reference(OPENAPI_PATH, response["$ref"])
        return document, response["content"]["application/json"]["schema"]

    def test_companion_paths_and_security_match_auth_v1(self):
        """Giữ route, security và response model hiện hành khi thêm contract riêng."""
        self.assertEqual(self.openapi["openapi"], "3.1.0")
        self.assertEqual(self.openapi["info"]["version"], self.fixtures["contractVersion"])
        self.assertEqual(self.openapi["info"]["x-contract-status"], "DRAFT_G1")
        self.assertEqual(
            set(self.openapi["paths"]),
            {"/api/v1/workspaces", "/api/v1/workspaces/{id}"},
        )
        self.assertEqual(set(self.operations), {"createWorkspace", "getWorkspaceDetail"})

        baseline = {
            operation["operationId"]: operation
            for path in self.auth["paths"].values()
            for operation in path.values()
        }
        for operation_id in self.operations:
            with self.subTest(operation=operation_id):
                self.assertEqual(
                    self.operations[operation_id]["security"],
                    baseline[operation_id]["security"],
                )
        self.assertEqual(
            self.openapi["components"]["schemas"]["WorkspaceDetail"],
            {"$ref": "./auth.v1.json#/components/schemas/WorkspaceDetail"},
        )

    def test_create_request_is_strict_and_uses_global_authority(self):
        """Khóa input create không nhận authority và không lấy scope từ header cũ."""
        schema = self.openapi["components"]["schemas"]["WorkspaceCreateRequest"]
        baseline = self.auth["components"]["schemas"]["CreateWorkspaceRequest"]
        self.assertEqual(set(schema["properties"]), set(baseline["properties"]))
        self.assertEqual(schema["required"], baseline["required"])
        self.assertFalse(schema["additionalProperties"])
        for field in ("type", "minLength", "maxLength"):
            self.assertEqual(
                schema["properties"]["name"].get(field),
                baseline["properties"]["name"].get(field),
            )
        self.assertEqual(schema["properties"]["description"]["maxLength"], 500)
        self.assertFalse(
            {"creatorId", "role", "status", "workspaceId"}
            & set(schema["properties"])
        )

        valid_body = {"name": "Lab", "defaultTimezone": "Asia/Bangkok"}
        self.assertTrue(matches_schema(valid_body, schema, OPENAPI_PATH))
        self.assertTrue(
            matches_schema(
                dict(valid_body, description=None),
                schema,
                OPENAPI_PATH,
            )
        )
        self.assertFalse(
            matches_schema(
                dict(valid_body, workspaceId="33333333-3333-4333-8333-333333333333"),
                schema,
                OPENAPI_PATH,
            )
        )

        create_parameters = self.operations["createWorkspace"]["parameters"]
        names = set()
        for parameter in create_parameters:
            if "$ref" in parameter:
                _, parameter = resolve_reference(OPENAPI_PATH, parameter["$ref"])
            names.add(parameter["name"])
        self.assertNotIn("X-Workspace-Id", names)
        self.assertIn("Idempotency-Key", names)
        idempotency = next(
            parameter
            for parameter in create_parameters
            if parameter.get("name") == "Idempotency-Key"
        )
        self.assertTrue(idempotency["required"])
        self.assertEqual(idempotency["schema"]["minLength"], 16)
        self.assertEqual(idempotency["schema"]["maxLength"], 128)

    def test_create_name_length_is_semantic_after_nfc_and_trim(self):
        """Giới hạn tên áp sau canonicalization ở provider; wire schema nhận tên thô."""
        schema = self.openapi["components"]["schemas"]["WorkspaceCreateRequest"]
        name_description = schema["properties"]["name"]["description"]
        self.assertIn("NFC and trim", name_description)
        self.assertIn("1–100 Unicode code point", name_description)

        for count, accepted in ((100, True), (101, False)):
            with self.subTest(normalized_code_points=count):
                raw = " " + "e\u0301" * count + " "
                body = {"name": raw, "defaultTimezone": "Asia/Bangkok"}
                self.assertGreater(len(raw), 100)
                self.assertTrue(matches_schema(body, schema, OPENAPI_PATH))
                normalized = normalize("NFC", raw).strip()
                self.assertEqual(normalized, "é" * count)
                self.assertEqual(1 <= len(normalized) <= 100, accepted)

    def test_create_text_rejects_nul_in_timezone_and_description(self):
        """Từ chối NUL trong hai trường text, giữ null và xuống dòng ở mô tả."""
        schema = self.openapi["components"]["schemas"]["WorkspaceCreateRequest"]
        body = {"name": "Lab", "defaultTimezone": "Asia/Bangkok"}
        self.assertTrue(matches_schema(dict(body, description="room\nnotes"), schema, OPENAPI_PATH))
        self.assertTrue(matches_schema(dict(body, description=None), schema, OPENAPI_PATH))
        for field, invalid in (
            ("defaultTimezone", "Asia/Bangkok\0"),
            ("description", "room\0notes"),
        ):
            with self.subTest(field=field):
                request = dict(body, **{field: invalid})
                self.assertFalse(matches_schema(request, schema, OPENAPI_PATH))

    def test_active_detail_keeps_the_existing_client_shape(self):
        """Giữ đủ version workspace/membership mà Android detail parser yêu cầu."""
        required = [
            "id",
            "name",
            "description",
            "defaultTimezone",
            "status",
            "revision",
            "role",
            "creatorId",
            "membershipStatus",
            "authzVersion",
            "membershipRevision",
            "membershipAuthzVersion",
            "createdAt",
            "archivedAt",
        ]
        detail_schema = self.auth["components"]["schemas"]["WorkspaceDetail"]
        self.assertEqual(detail_schema["required"], required)
        self.assertNotEqual(
            detail_schema["properties"]["authzVersion"]["description"],
            detail_schema["properties"]["membershipAuthzVersion"]["description"],
        )
        self.assertIsNot(detail_schema.get("additionalProperties"), False)

        detail = self.scenarios["CT-WSCRT-DETAIL-ACTIVE-USER"]["response"]["body"]
        self.assertTrue(matches_schema(detail, {"$ref": "./auth.v1.json#/components/schemas/WorkspaceDetail"}, OPENAPI_PATH))
        self.assertEqual(detail["status"], "ACTIVE")
        self.assertEqual(detail["membershipStatus"], "ACTIVE")
        self.assertEqual(detail["role"], "USER")
        self.assertIn("authzVersion", detail)
        self.assertIn("membershipAuthzVersion", detail)
        UUID(detail["id"])
        UUID(detail["creatorId"])
        datetime.fromisoformat(detail["createdAt"].replace("Z", "+00:00"))

        extended = dict(detail, futureDisplayHint="ignored by the current scalar parser")
        self.assertTrue(
            matches_schema(
                extended,
                {"$ref": "./auth.v1.json#/components/schemas/WorkspaceDetail"},
                OPENAPI_PATH,
            )
        )

        detail_parameters = self.operations["getWorkspaceDetail"]["parameters"]
        resolved = {}
        for parameter in detail_parameters:
            if "$ref" in parameter:
                _, parameter = resolve_reference(OPENAPI_PATH, parameter["$ref"])
            resolved[parameter["name"]] = parameter
        self.assertTrue(resolved["id"]["required"])
        self.assertEqual(resolved["id"]["in"], "path")
        self.assertFalse(resolved["X-Workspace-Id"]["required"])

    def test_fixture_responses_match_the_documented_operations(self):
        """Mỗi ví dụ status/body phải thuộc operation và schema được khai báo."""
        self.assertEqual(len(self.scenarios), len(self.fixtures["scenarios"]))
        for scenario in self.fixtures["scenarios"]:
            with self.subTest(scenario=scenario["id"]):
                operation = self.operations[scenario["operationId"]]
                response = scenario["response"]
                status = str(response["status"])
                self.assertIn(status, operation["responses"])
                declared_response = operation["responses"][status]
                if "$ref" in declared_response:
                    _, declared_response = resolve_reference(
                        OPENAPI_PATH,
                        declared_response["$ref"],
                    )
                self.assertEqual(
                    declared_response["headers"]["Cache-Control"]["schema"]["const"],
                    "no-store",
                )
                document, schema = self._response_schema(
                    scenario["operationId"],
                    response["status"],
                )
                self.assertTrue(matches_schema(response["body"], schema, document))
                self.assertEqual(response["headers"]["Cache-Control"], "no-store")
                self.assertNotIn("Set-Cookie", response["headers"])
                if response["status"] >= 400:
                    self.assertNotIn("token", json.dumps(response["body"]).lower())
                    self.assertIn(
                        response["body"]["error"]["code"],
                        operation["x-error-codes"][status],
                    )

    def test_create_replay_quota_and_failure_fixtures_are_distinct(self):
        """Phân biệt canonical replay, quota, body conflict và quyền đọc receipt."""
        request_schema = self.openapi["components"]["schemas"]["WorkspaceCreateRequest"]
        for scenario in self.fixtures["scenarios"]:
            if scenario["operationId"] != "createWorkspace":
                continue
            headers = scenario["request"]["headers"]
            self.assertIn("Idempotency-Key", headers)
            self.assertTrue(
                matches_schema(
                    headers["Idempotency-Key"],
                    next(
                        parameter["schema"]
                        for parameter in self.operations["createWorkspace"]["parameters"]
                        if parameter.get("name") == "Idempotency-Key"
                    ),
                    OPENAPI_PATH,
                )
            )
            request_matches = matches_schema(
                scenario["request"]["body"],
                request_schema,
                OPENAPI_PATH,
            )
            if scenario["id"] == "CT-WSCRT-CREATE-SCOPE-INJECTION":
                self.assertFalse(request_matches)
            else:
                self.assertTrue(request_matches)

        created = self.scenarios["CT-WSCRT-CREATE-201"]
        replay = self.scenarios["CT-WSCRT-CREATE-REPLAY"]
        changed = self.scenarios["CT-WSCRT-CREATE-IDEMPOTENCY-CONFLICT"]
        quota = self.scenarios["CT-WSCRT-CREATE-QUOTA-CONFLICT"]
        injected = self.scenarios["CT-WSCRT-CREATE-SCOPE-INJECTION"]
        revoked = self.scenarios["CT-WSCRT-CREATE-REPLAY-REVOKED"]

        workspace = created["response"]["body"]
        self.assertEqual(created["response"]["status"], 201)
        self.assertEqual(workspace["status"], "ACTIVE")
        self.assertEqual(workspace["role"], "ADMIN")
        self.assertEqual(workspace["membershipStatus"], "ACTIVE")
        self.assertEqual(workspace["revision"], 1)
        self.assertEqual(workspace["authzVersion"], 1)
        self.assertEqual(workspace["membershipAuthzVersion"], 1)
        self.assertIsNone(workspace["description"])
        self.assertNotIn("workspaceId", workspace)

        self.assertEqual(
            created["request"]["headers"]["Idempotency-Key"],
            replay["request"]["headers"]["Idempotency-Key"],
        )
        self.assertEqual(created["request"]["body"]["name"], replay["request"]["body"]["name"])
        self.assertEqual(workspace, replay["response"]["body"])
        self.assertEqual(changed["response"]["status"], 409)
        self.assertEqual(changed["response"]["body"]["error"]["code"], "IDEMPOTENCY_CONFLICT")
        self.assertEqual(quota["response"]["status"], 409)
        self.assertEqual(quota["response"]["body"]["error"]["code"], "WORKSPACE_LIMIT_EXCEEDED")
        self.assertEqual(injected["response"]["status"], 422)
        self.assertEqual(revoked["response"]["status"], 404)

    def test_foreign_detail_and_missing_membership_share_not_found_shape(self):
        """Không tiết lộ workspace tồn tại qua khác biệt giữa hai lỗi detail."""
        foreign = self.scenarios["CT-WSCRT-DETAIL-FOREIGN"]["response"]
        missing = self.scenarios["CT-WSCRT-DETAIL-NO-MEMBERSHIP"]["response"]
        mismatch = self.scenarios["CT-WSCRT-DETAIL-HEADER-MISMATCH"]["response"]
        self.assertEqual(foreign["status"], 404)
        self.assertEqual(missing["status"], 404)
        for key in ("code", "message", "details"):
            with self.subTest(field=key):
                self.assertEqual(
                    foreign["body"]["error"][key],
                    missing["body"]["error"][key],
                )
        self.assertEqual(mismatch["status"], 403)
        self.assertEqual(mismatch["body"]["error"]["code"], "FORBIDDEN")


if __name__ == "__main__":
    unittest.main()
