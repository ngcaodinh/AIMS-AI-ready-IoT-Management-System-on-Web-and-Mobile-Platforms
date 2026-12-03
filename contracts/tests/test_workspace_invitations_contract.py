"""Kiểm tính nhất quán của lát cắt hợp đồng FEAT-TN-066 M1 bằng fixture tổng hợp."""

import base64
import copy
import re
import unittest
from datetime import datetime, timedelta
from pathlib import Path

from contracts.tests.test_templates_devices_contract import load_json, matches_schema, resolve_reference


CONTRACTS = Path(__file__).resolve().parents[1]
OPENAPI = CONTRACTS / "openapi/workspace-invitations.v1.json"
MEMBERS = CONTRACTS / "openapi/members.v1.json"
AUTH = CONTRACTS / "openapi/auth.v1.json"
FIXTURES = CONTRACTS / "fixtures/members/workspace-invitations.json"
WORKSPACE_PATH = "/api/v1/workspaces/{id}"
INVITATIONS_PATH = f"{WORKSPACE_PATH}/invitations"
REVOKE_PATH = f"{INVITATIONS_PATH}/{{invitationId}}"
ACCEPT_PATH = "/api/v1/workspace-invitations/{token}/accept"
MEMBERS_PATH = f"{WORKSPACE_PATH}/members"
PATCH_PATH = f"{MEMBERS_PATH}/{{userId}}"
JSON = "application/json"
HTTP_METHODS = {"get", "post", "patch", "delete"}


def resolve_object(document, value):
    """Mở tham chiếu OpenAPI để giữ file gốc cho các tham chiếu lồng bên trong.

    Input
    Param: document — file chứa đối tượng hoặc tham chiếu ban đầu.
    Param: value — đối tượng OpenAPI hoặc Reference Object cần đọc.

    Output
    File chứa nội dung đích và đối tượng đã phân giải.
    """
    if "$ref" in value:
        return resolve_reference(document, value["$ref"])
    return document, value


def iter_references(value):
    """Duyệt cây JSON để kiểm mọi tham chiếu cục bộ và liên file được khai báo.

    Input
    Param: value — nút hoặc cây JSON từ tài liệu OpenAPI.

    Output
    Lần lượt trả về JSON Pointer của từng Reference Object hoặc schema.
    """
    if isinstance(value, dict):
        if "$ref" in value:
            yield value["$ref"]
        for child in value.values():
            yield from iter_references(child)
    elif isinstance(value, list):
        for child in value:
            yield from iter_references(child)


def header_values(request, name):
    """Đọc đủ các dòng header của fixture để kiểm trường hợp gửi trùng.

    Input
    Param: request — request tổng hợp có headers thông thường hoặc headerLines giữ thứ tự.
    Param: name — tên header HTTP cần đối chiếu không phân biệt hoa thường.

    Output
    Danh sách giá trị gốc theo thứ tự gửi, giữ riêng từng dòng.
    """
    lines = request.get("headerLines", request.get("headers", {}).items())
    return [value for field, value in lines if field.casefold() == name.casefold()]


class WorkspaceInvitationsContractTests(unittest.TestCase):
    """Đối chiếu ví dụ HTTP và bất biến đã được chọn cho 066 với nguồn upstream."""

    # Nạp fixture và các operation từ đúng file để giữ scope của JSON Pointer.
    @classmethod
    def setUpClass(cls):
        cls.openapi = load_json(OPENAPI)
        cls.members = load_json(MEMBERS)
        cls.auth = load_json(AUTH)
        cls.fixtures = load_json(FIXTURES)
        cls.examples = cls.fixtures["examples"]
        cls.scenarios = {case["id"]: case for case in cls.fixtures["scenarios"]}
        cls.operations = {}
        for template, path_item in cls.openapi["paths"].items():
            document, resolved = resolve_object(OPENAPI, path_item)
            for method in HTTP_METHODS & resolved.keys():
                cls.operations[(method, template)] = (document, resolved[method])

    def test_invitation_list_keeps_origin_denial_in_403(self):
        """Giữ mã Origin guard của GET trong tập lỗi 403 mà client decode."""
        _, operation = self.operations[("get", INVITATIONS_PATH)]
        self.assertIn("CSRF_INVALID", operation["x-error-codes"]["403"])

    def test_source_routes_and_references(self):
        """Giữ sáu thao tác nguồn và dùng đúng định nghĩa route member của 003."""
        self.assertEqual(self.openapi["openapi"], "3.1.0")
        self.assertEqual(self.fixtures["contract"], OPENAPI.name)
        self.assertEqual(self.fixtures["contractVersion"], self.openapi["info"]["version"])
        self.assertEqual(self.openapi["info"]["x-contract-status"], "DRAFT_G1")
        self.assertEqual(self.fixtures["status"], "SPECIFICATION_ONLY_NOT_EXECUTED")
        self.assertEqual(len(self.scenarios), len(self.fixtures["scenarios"]))
        self.assertEqual(set(self.operations), {
            ("post", INVITATIONS_PATH), ("get", INVITATIONS_PATH), ("delete", REVOKE_PATH),
            ("post", ACCEPT_PATH), ("get", MEMBERS_PATH), ("patch", PATCH_PATH),
        })
        for reference in iter_references(self.openapi):
            with self.subTest(reference=reference):
                document, value = resolve_reference(OPENAPI, reference)
                self.assertIn(document.resolve(), {OPENAPI, AUTH, MEMBERS})
                self.assertIsInstance(value, dict)
        for method, path in (("get", MEMBERS_PATH), ("patch", PATCH_PATH)):
            document, operation = self.operations[(method, path)]
            self.assertEqual(document, MEMBERS)
            self.assertEqual(operation, self.members["paths"][path][method])
        aliases = self.openapi["x-upstream-member-aliases"]
        for alias, path in (("list", "/api/v1/users"), ("patch", "/api/v1/users/{id}")):
            self.assertEqual(resolve_object(OPENAPI, aliases[alias]), (MEMBERS, self.members["paths"][path]))

    def test_fixtures_match_declared_operations_and_wire(self):
        """Đối chiếu request, mã lỗi, body và no-store của từng ví dụ với OpenAPI."""
        covered = set()
        for case in self.scenarios.values():
            with self.subTest(case=case["id"]):
                request = case["request"]
                expected = case["expected"]
                status = str(expected["status"])
                paths = [
                    (method, template)
                    for method, template in self.operations
                    if request["method"].lower() == method
                    and re.fullmatch(re.sub(r"\\\{[^{}]+?\\\}", r"[^/]+", re.escape(template)), request["path"])
                ]
                self.assertEqual(len(paths), 1)
                route = paths[0]
                covered.add(route)
                document, operation = self.operations[route]
                if "requestBody" in operation:
                    request_schema = operation["requestBody"]["content"][JSON]["schema"]
                    self.assertEqual(matches_schema(request.get("body"), request_schema, document), status != "422")
                else:
                    self.assertNotIn("body", request)

                response_file, response = resolve_object(document, operation["responses"][status])
                _, cache_control = resolve_object(response_file, response["headers"]["Cache-Control"])
                self.assertEqual(cache_control["schema"]["const"], "no-store")
                self.assertEqual(expected["headers"], {"Cache-Control": "no-store"})
                if status == "204":
                    self.assertNotIn("content", response)
                    self.assertNotIn("bodyRef", expected)
                    continue

                response_schema = response["content"][JSON]["schema"]
                if expected["status"] >= 400:
                    payload = expected.get("body")
                    if payload is None:
                        payload = copy.deepcopy(self.examples["errorEnvelope"])
                        payload["error"]["code"] = expected["errorCode"]
                    code = payload["error"]["code"]
                    if document == OPENAPI:
                        self.assertIn(code, operation["x-error-codes"][status])
                    else:
                        self.assertIn(code, response["description"])
                else:
                    payload = dict(self.examples[expected["bodyRef"]])
                    if "syntheticTokenField" in expected:
                        self.assertEqual((route, status), (("post", INVITATIONS_PATH), "201"))
                        self.assertEqual(expected["syntheticTokenField"], "invitationToken")
                        payload["invitationToken"] = base64.urlsafe_b64encode(bytes(32)).decode().rstrip("=")
                self.assertTrue(matches_schema(payload, response_schema, response_file))
        self.assertEqual(covered, set(self.operations))

    def test_session_scope_token_redaction_and_headers(self):
        """Chỉ session hợp lệ được gọi route, còn accept dùng scope của lời mời và che token."""
        security = [{"WebSession": []}, {"AppBearer": []}]
        for (method, path), (document, operation) in self.operations.items():
            with self.subTest(method=method, path=path):
                self.assertEqual(operation.get("security", self.openapi["security"]), security)
                parameters = {
                    value["name"]: value
                    for parameter in operation["parameters"]
                    for _, value in [resolve_object(document, parameter)]
                }
                self.assertIn("X-Auth-Context-Id", parameters)
                self.assertEqual("X-CSRF-Token" in parameters, method != "get")
                self.assertEqual("X-Workspace-Id" in parameters, path != ACCEPT_PATH)
                self.assertEqual("Idempotency-Key" in parameters, method == "post")
                self.assertEqual("If-Match" in parameters, method in {"delete", "patch"})
                if "Idempotency-Key" in parameters:
                    self.assertTrue(parameters["Idempotency-Key"]["required"])
                if "If-Match" in parameters:
                    self.assertTrue(parameters["If-Match"]["required"])
                    if method == "patch":
                        self.assertEqual(parameters["If-Match"], self.members["components"]["parameters"]["IfMatch"])
        _, accept = self.operations[("post", ACCEPT_PATH)]
        self.assertEqual(accept["x-redact-path-parameters"], ["token"])
        self.assertNotIn("requestBody", accept)
        for case in self.scenarios.values():
            request = case["request"]
            self.assertNotIn("invitationToken", str(case["given"]))
            if request["path"].startswith("/api/v1/workspace-invitations/"):
                self.assertEqual(request["path"], ACCEPT_PATH)
                self.assertRegex(request["tokenRef"], r"^[A-Z_]+$")
        self.assertFalse(any("invitationToken" in str(value) for value in self.examples.values()))

    def test_invitation_idempotency_key_boundary_and_negative_goldens(self):
        """Khóa profile byte 018 và mã lỗi riêng cho cả hai POST trước khi tạo receipt."""
        key_schema = self.openapi["components"]["parameters"]["IdempotencyKey"]["schema"]
        for size in (15, 16, 128, 129):
            with self.subTest(size=size):
                self.assertEqual(matches_schema("!" + "~" * (size - 1), key_schema, OPENAPI), 16 <= size <= 128)
        for character in (" ", "\t", "\x00", "\x7f", "é", "\n"):
            with self.subTest(character=character):
                self.assertFalse(matches_schema("a" * 16 + character, key_schema, OPENAPI))
        error_codes = {
            "missing": "IDEMPOTENCY_KEY_REQUIRED",
            "space": "IDEMPOTENCY_KEY_INVALID",
            "duplicate": "IDEMPOTENCY_KEY_INVALID",
        }
        for prefix, template in (("create", INVITATIONS_PATH), ("accept", ACCEPT_PATH)):
            _, operation = self.operations[("post", template)]
            self.assertEqual(set(operation["x-error-codes"]["400"]), {"VALIDATION_ERROR", *error_codes.values()})
            for suffix, code in error_codes.items():
                with self.subTest(operation=prefix, condition=suffix):
                    case = self.scenarios[f"{prefix}-key-{suffix}"]
                    values = header_values(case["request"], "Idempotency-Key")
                    self.assertEqual(len(values), {"missing": 0, "space": 1, "duplicate": 2}[suffix])
                    self.assertEqual([matches_schema(value, key_schema, OPENAPI) for value in values],
                                     {"missing": [], "space": [False], "duplicate": [True, True]}[suffix])
                    self.assertEqual((case["expected"]["status"], case["expected"]["errorCode"]), (400, code))

    def test_invitation_if_match_bigint_boundary(self):
        """Kiểm chuỗi ETag ở biên signed bigint, giữ dạng quoted và OWS ngoài giá trị."""
        revision_schema = self.openapi["components"]["parameters"]["InvitationIfMatch"]["schema"]
        max_revision = 2**63 - 1
        for value in ('"1"', f'"{max_revision}"', ' \t"7"\t '):
            with self.subTest(value=value):
                self.assertTrue(matches_schema(value, revision_schema, OPENAPI))
        for value in (
            f'"{max_revision + 1}"', f'"{max_revision * 10}"', '"0"', '"-1"', '"+1"',
            '"01"', '"1.0"', '1', '" 1"', 'W/"1"', '*', '"1", "2"', '"1"\n',
        ):
            with self.subTest(value=value):
                self.assertFalse(matches_schema(value, revision_schema, OPENAPI))

        # Đối chiếu các nhánh regex theo tiền tố để phát hiện khoảng giá trị bị bỏ sót.
        maximum_digits = str(max_revision)
        for position in range(len(maximum_digits)):
            prefix = maximum_digits[:position]
            suffix_length = len(maximum_digits) - position - 1
            for digit in "0123456789":
                candidate = prefix + digit + "0" * suffix_length
                self.assertEqual(matches_schema(f'"{candidate}"', revision_schema, OPENAPI),
                                 not candidate.startswith("0") and int(candidate) <= max_revision)

    def test_invitation_revoke_cas_precedence_goldens(self):
        """Giữ lỗi visibility trước parse, và giữ stale CAS trước kiểm trạng thái USED."""
        revision_schema = self.openapi["components"]["parameters"]["InvitationIfMatch"]["schema"]
        cases = {
            "revoke-max-revision-noop": (204, None, [True]),
            "revoke-overflow-precedes-used": (400, "INVALID_IF_MATCH", [False]),
            "revoke-duplicate-if-match": (400, "INVALID_IF_MATCH", [True, True]),
            "revoke-foreign-malformed-revision": (404, "RESOURCE_NOT_FOUND", [False]),
            "revoke-lost-admin-malformed-revision": (403, "FORBIDDEN", [False]),
            "revoke-missing-revision": (428, "PRECONDITION_REQUIRED", []),
            "revoke-stale": (412, "VERSION_CONFLICT", [True]),
            "revoke-used": (409, "INVALID_TRANSITION", [True]),
            "revoke-web-auth-context-mismatch": (409, "AUTH_CONTEXT_MISMATCH", [True]),
        }
        for case_id, (status, code, schema_results) in cases.items():
            with self.subTest(case=case_id):
                case = self.scenarios[case_id]
                values = header_values(case["request"], "If-Match")
                self.assertEqual([matches_schema(value, revision_schema, OPENAPI) for value in values], schema_results)
                expected = case["expected"]
                actual_code = expected["body"]["error"]["code"] if "body" in expected else expected.get("errorCode")
                self.assertEqual((expected["status"], actual_code), (status, code))
        self.assertEqual(self.scenarios["revoke-stale"]["given"]["invitationStatus"], "USED")
        used = self.scenarios["revoke-used"]
        self.assertEqual(used["given"]["invitationStatus"], "USED")
        self.assertEqual(header_values(used["request"], "If-Match"), [f'"{used["given"]["currentRevision"]}"'])

    def test_used_revoke_pins_shared_conflict_envelope(self):
        """Kiểm đủ envelope của USED theo quyết định 281 và giữ nhánh lỗi Web riêng."""
        used = self.scenarios["revoke-used"]
        payload = used["expected"]["body"]
        self.assertEqual(payload, {"error": {
            "code": "INVALID_TRANSITION",
            "message": "Không thể thu hồi lời mời đã được sử dụng.",
            "details": {},
            "correlationId": used["given"]["requestCorrelationId"],
        }})
        _, operation = self.operations[("delete", REVOKE_PATH)]
        self.assertEqual(set(operation["x-error-codes"]["409"]), {"AUTH_CONTEXT_MISMATCH", "INVALID_TRANSITION"})
        response_file, response = resolve_object(OPENAPI, operation["responses"]["409"])
        schema = response["content"][JSON]["schema"]
        self.assertEqual(schema["$ref"], "./members.v1.json#/components/schemas/MemberErrorEnvelope")
        self.assertTrue(matches_schema(payload, schema, response_file))
        for forbidden_change in (
            {"code": "INVITATION_UNAVAILABLE"},
            {"message": "Yêu cầu bị từ chối."},
            {"details": {"fieldErrors": []}},
            {"invitationToken": "<redacted>"},
        ):
            with self.subTest(change=forbidden_change):
                altered = {"error": dict(payload["error"], **forbidden_change)}
                self.assertFalse(matches_schema(altered, schema, response_file))
        accept = self.scenarios["accept-used-new-key"]["expected"]
        self.assertEqual((accept["status"], accept["errorCode"]), (410, "INVITATION_UNAVAILABLE"))

    def test_invitation_metadata_and_create_shapes(self):
        """Kiểm allowlist metadata, thời hạn và token chỉ xuất hiện trong lần tạo đầu."""
        schemas = self.openapi["components"]["schemas"]
        initial = self.scenarios["create-limited-recipient"]
        body = self.examples[initial["expected"]["bodyRef"]]
        invitation = body["invitation"]
        self.assertEqual(set(invitation), {
            "id", "workspaceId", "email", "role", "status", "expiresAt", "usedAt", "revokedAt", "revision",
        })
        self.assertEqual(invitation["email"], initial["request"]["body"]["email"].strip().lower())
        self.assertEqual(
            datetime.fromisoformat(invitation["expiresAt"]) - datetime.fromisoformat(initial["given"]["now"]),
            timedelta(hours=24),
        )
        self.assertEqual((invitation["status"], invitation["usedAt"], invitation["revokedAt"]), ("PENDING", None, None))
        replay = self.examples["invitationReplay"]
        self.assertEqual(replay, {"invitation": invitation, "secretAvailable": False})
        self.assertEqual(self.examples["revokedReplay"]["invitation"]["expiresAt"], invitation["expiresAt"])
        token_schema = schemas["InvitationToken"]
        token = base64.urlsafe_b64encode(bytes(32)).decode().rstrip("=")
        self.assertTrue(matches_schema(token, token_schema, OPENAPI))
        for invalid in (token + "=", "0" * 64, token[:-1] + "B"):
            self.assertFalse(matches_schema(invalid, token_schema, OPENAPI))
        self.assertFalse(matches_schema(dict(replay, invitationToken=token), schemas["InvitationCreateReplay"], OPENAPI))
        self.assertFalse(matches_schema(dict(invitation, tokenDigest="redacted"), schemas["InvitationDTO"], OPENAPI))
        self.assertFalse(matches_schema(dict(invitation, issuerGrantGeneration=3), schemas["InvitationDTO"], OPENAPI))
        self.assertFalse(matches_schema(dict(invitation, targetAdmissionEpoch=3), schemas["InvitationDTO"], OPENAPI))
        self.assertFalse(matches_schema({"items": [dict(invitation, invitationToken=token)], "nextCursor": None},
                                        schemas["InvitationPage"], OPENAPI))

    def test_pagination_and_input_authority(self):
        """Giữ filter riêng theo tài nguyên và dùng lại policy phân trang, email và role."""
        schemas = self.openapi["components"]["schemas"]
        parameters = self.openapi["components"]["parameters"]
        self.assertEqual(schemas["InvitationStatus"]["enum"], ["PENDING", "USED", "REVOKED", "EXPIRED"])
        self.assertEqual(parameters["InvitationStatusFilter"]["schema"]["default"], "PENDING")
        for case_id, status in (("list-default-pending", "PENDING"), ("list-used", "USED"),
                                ("list-revoked", "REVOKED"), ("list-expired-at-deadline", "EXPIRED")):
            case = self.scenarios[case_id]
            page = self.examples[case["expected"]["bodyRef"]]
            self.assertEqual([item["status"] for item in page["items"]], [status])
            self.assertTrue(all(item["workspaceId"] in case["request"]["path"] for item in page["items"]))
        self.assertEqual(self.examples["expiredPage"]["items"][0]["revision"], self.examples["invitationReplay"]["invitation"]["revision"])
        _, operation = self.operations[("get", INVITATIONS_PATH)]
        self.assertIn({"$ref": "./members.v1.json#/components/parameters/Limit"}, operation["parameters"])
        self.assertIn({"$ref": "./members.v1.json#/components/parameters/Cursor"}, operation["parameters"])
        member_filter = self.members["components"]["parameters"]["MemberStatusFilter"]
        self.assertIn("Mặc định ACTIVE", member_filter["description"])
        create = schemas["InvitationCreate"]
        email = "recipient@example.test"
        self.assertTrue(matches_schema({"email": email, "role": "ADMIN"}, create, OPENAPI))
        for invalid in ({"email": email}, {"email": None, "role": "USER"}, {"email": email, "role": "OWNER"},
                        {"email": email, "role": "USER", "userId": "untrusted"}):
            self.assertFalse(matches_schema(invalid, create, OPENAPI))

    def test_accept_current_grant_and_original_timestamp_examples(self):
        """Replay đủ quyền phản ánh role mới, còn grant cũ không mở đường tái gia nhập."""
        first = self.examples["accepted"]
        replay = self.examples["replayCurrent"]
        self.assertEqual(replay["acceptedAt"], first["acceptedAt"])
        self.assertEqual(replay["membership"]["userId"], first["membership"]["userId"])
        self.assertEqual(replay["membership"]["workspaceId"], first["membership"]["workspaceId"])
        self.assertNotEqual(replay["membership"]["role"], first["membership"]["role"])
        self.assertEqual(replay["membership"]["status"], "ACTIVE")
        accepted_schema = self.openapi["components"]["schemas"]["InvitationAccepted"]
        self.assertFalse(matches_schema(
            dict(first, membership=dict(first["membership"], status="SUSPENDED")),
            accepted_schema,
            OPENAPI,
        ))
        rejoin_case = self.scenarios["accept-rejoin-new-grant"]
        rejoined = self.examples[rejoin_case["expected"]["bodyRef"]]["membership"]
        for counter in ("revision", "authzVersion"):
            self.assertGreater(rejoined[counter], rejoin_case["given"][counter])
        self.assertEqual(rejoined["status"], "ACTIVE")
        for name, status in (("suspended", 403), ("removed", 410), ("replaced-grant", 410), ("workspace-suspended", 409)):
            case = self.scenarios[f"accept-replay-{name}"]
            self.assertEqual(case["expected"]["status"], status)
            self.assertNotIn("bodyRef", case["expected"])
        for name in ("used-new-key", "used-expired-receipt", "stale-issuer", "stale-target-epoch"):
            self.assertEqual(self.scenarios[f"accept-{name}"]["expected"]["errorCode"], "INVITATION_UNAVAILABLE")

    def test_member_alias_mapping_and_revision_fence_examples(self):
        """Hai spelling được kiểm riêng và chỉ đổi quyền thực sự mới tăng authzVersion."""
        schemas = self.members["components"]["schemas"]
        scoped = schemas["ScopedMemberPatch"]
        alias = schemas["AliasMemberPatch"]
        self.assertEqual(scoped["properties"]["status"], alias["properties"]["membershipStatus"])
        for schema, field, wrong in ((scoped, "status", "membershipStatus"), (alias, "membershipStatus", "status")):
            self.assertTrue(matches_schema({field: "REMOVED"}, schema, MEMBERS))
            self.assertTrue(matches_schema({"alias": None}, schema, MEMBERS))
            for invalid in ({}, {wrong: "REMOVED"}, {field: "REMOVED", wrong: "REMOVED"},
                            {field: "REMOVED", "email": "recipient@example.test"}, {field: None}):
                self.assertFalse(matches_schema(invalid, schema, MEMBERS))
        for case_id in ("member-current-noop", "member-alias-only"):
            case = self.scenarios[case_id]
            before = case["given"]["current"]
            after = self.examples[case["expected"]["bodyRef"]]
            self.assertEqual(after["revision"], before["revision"] + 1)
            self.assertEqual(after["authzVersion"], before["authzVersion"])
        removed = self.scenarios["member-remove-w1"]
        after = self.examples[removed["expected"]["bodyRef"]]
        self.assertEqual(after["authzVersion"], removed["given"]["authzVersion"] + 1)
        self.assertNotEqual(after["workspaceId"], removed["given"]["unaffectedWorkspaceId"])
        self.assertEqual(self.scenarios["member-stale-noop"]["expected"]["status"], 412)
        self.assertEqual(self.scenarios["member-last-eligible-admin"]["expected"]["errorCode"], "LAST_ADMIN_REQUIRED")

    def test_local_error_envelope_and_pending_gates(self):
        """Mã riêng 066 giữ envelope chung và chưa biến kiểm tĩnh thành bằng chứng runtime."""
        accepted_codes = self.auth["components"]["schemas"]["ErrorEnvelope"]["properties"]["error"]["properties"]["code"]["enum"]
        member_codes = self.members["components"]["schemas"]["MemberErrorEnvelope"]["properties"]["error"]["properties"]["code"]["enum"]
        known_local_codes = set()
        for document, operation in self.operations.values():
            if document == OPENAPI:
                self.assertTrue(set(operation["x-error-codes"]) <= operation["responses"].keys())
                known_local_codes.update(code for codes in operation["x-error-codes"].values() for code in codes)
        self.assertEqual(known_local_codes - set(member_codes), {
            "INVITATION_RECIPIENT_MISMATCH", "WORKSPACE_UNAVAILABLE", "IDEMPOTENCY_KEY_REQUIRED",
            "IDEMPOTENCY_KEY_INVALID", "INVALID_IF_MATCH",
        })
        self.assertNotIn("INVITATION_RECIPIENT_MISMATCH", accepted_codes)
        self.assertEqual(set(self.openapi["x-source-decisions"]), {f"OQ-WSMEM-{index:03d}" for index in range(1, 5)})
        self.assertGreaterEqual(len(self.openapi["x-open-gates"]), 6)
        self.assertTrue({f"AT-WF-066-{index:02d}" for index in range(1, 4)} <= self.fixtures["runtimeVerificationPending"].keys())
