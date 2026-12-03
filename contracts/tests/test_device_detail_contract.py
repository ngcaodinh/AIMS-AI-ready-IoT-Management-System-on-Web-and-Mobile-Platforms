"""Ki?m tra contract GET scoped cho device v? immutable template pin."""

import hashlib
import json
import re
import unittest
from pathlib import Path
from uuid import UUID


CONTRACTS = Path(__file__).resolve().parents[1]
OPENAPI_PATH = CONTRACTS / "openapi" / "device-detail.v1.json"
FIXTURE_PATH = CONTRACTS / "fixtures" / "api" / "device-detail.v1.json"
DEVICE_SCHEMA_PATH = CONTRACTS / "schemas" / "device" / "template-device-provisioning.v1.json"
DEVICE_FIXTURE_PATH = CONTRACTS / "fixtures" / "api" / "templates-devices.v1.json"
JSON_TYPES = {
    "object": (dict,),
    "array": (list,),
    "string": (str,),
    "integer": (int,),
    "number": (int, float),
    "boolean": (bool,),
    "null": (type(None),),
}
BASE_DEVICE_FIELDS = (
    "id", "workspaceId", "ownerId", "templateVersionId", "serial", "name", "model",
    "room", "tags", "lifecycle", "connectivity", "lastSeen", "firmwareVersion",
    "firmwareDigest", "hardwareRevision", "credentialStatus", "maintenance", "capabilities",
    "revision", "createdAt", "updatedAt",
)
DETAIL_FIELDS = ("templateSnapshot", "snapshotAt")
FORBIDDEN_FIELDS = {
    "password", "username", "clientid", "token", "secret", "fingerprint", "escrowciphertext",
    "brokeradmin",
}


def load_json(path):
    """??c JSON UTF-8 t? fixture ho?c schema ?? pin trong contract."""
    return json.loads(path.read_text(encoding="utf-8"))


def canonical_json_sha256(value):
    """Tính SHA-256 JSON chuẩn để khóa component GET theo commit dev đã pin."""
    canonical = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def resolve_reference(document_path, reference):
    """Resolve file JSON Reference v? JSON Pointer m? kh?ng suy ki?u t? t?n field."""
    relative, pointer = reference.split("#", 1)
    if relative:
        document_path = document_path.parent / relative
    value = load_json(document_path)
    for token in pointer.split("/")[1:]:
        value = value[token.replace("~1", "/").replace("~0", "~")]
    return document_path, value


def matches_schema(value, schema, document_path):
    """Ki?m tra c?c keyword schema ???c d?ng b?i DTO GET, kh?ng th?m dependency."""
    if "$ref" in schema:
        target_path, target_schema = resolve_reference(document_path, schema["$ref"])
        if not matches_schema(value, target_schema, target_path):
            return False
    if "allOf" in schema and not all(
            matches_schema(value, part, document_path) for part in schema["allOf"]):
        return False
    if "const" in schema and (type(value) is not type(schema["const"]) or value != schema["const"]):
        return False
    if "enum" in schema and value not in schema["enum"]:
        return False
    value_types = schema.get("type")
    if isinstance(value_types, str):
        value_types = [value_types]
    if value_types is not None and not any(type(value) in JSON_TYPES[kind] for kind in value_types):
        return False
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        return (
            schema.get("minProperties", 0) <= len(value) <= schema.get("maxProperties", len(value))
            and
            set(schema.get("required", [])) <= value.keys()
            and (schema.get("additionalProperties") is not False or value.keys() <= properties.keys())
            and all(matches_schema(value[key], rule, document_path)
                    for key, rule in properties.items() if key in value)
        )
    if isinstance(value, list):
        return (
            schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", len(value))
            and (not schema.get("uniqueItems") or len(value) == len({json.dumps(item, sort_keys=True) for item in value}))
            and all(matches_schema(item, schema.get("items", {}), document_path) for item in value)
        )
    if isinstance(value, str):
        if schema.get("format") == "uuid":
            try:
                UUID(value)
            except (ValueError, TypeError):
                return False
        return schema.get("minLength", 0) <= len(value) <= schema.get("maxLength", len(value))
    if type(value) in (int, float):
        return schema.get("minimum", value) <= value <= schema.get("maximum", value)
    return True


def contains_forbidden_field(value):
    """T?m field credential ho?c secret kh?ng thu?c response device."""
    if isinstance(value, dict):
        for key, child in value.items():
            normalized = key.replace("_", "").lower()
            if normalized in FORBIDDEN_FIELDS or normalized.endswith("secret"):
                return True
            if contains_forbidden_field(child):
                return True
    if isinstance(value, list):
        return any(contains_forbidden_field(item) for item in value)
    return False


class DeviceDetailContractTests(unittest.TestCase):
    """Khóa contract GET scoped của 010 và G1 metadata PATCH, DTO 007 cùng event pin."""

    @classmethod
    def setUpClass(cls):
        """N?p contract c?ng schema/fixture g?c c?a FEAT-TN-007."""
        cls.openapi = load_json(OPENAPI_PATH)
        cls.fixture = load_json(FIXTURE_PATH)
        cls.device_schema = load_json(DEVICE_SCHEMA_PATH)
        cls.device_fixture = load_json(DEVICE_FIXTURE_PATH)
        cls.scenarios = {case["id"]: case for case in cls.fixture["scenarios"]}
        cls.metadata_scenarios = {
            case["id"]: case for case in cls.fixture["metadataScenarios"]
        }
        cls.operations = {
            operation["operationId"]: (path, method, operation)
            for path, methods in cls.openapi["paths"].items()
            for method, operation in methods.items()
            if isinstance(operation, dict) and "operationId" in operation
        }

    def test_fixture_responses_match_get_schema_and_private_no_store(self):
        """Mỗi golden response khớp status, schema, workspace header và `private, no-store`."""
        self.assertEqual(self.fixture["contractVersion"], self.openapi["info"]["version"])
        self.assertEqual(set(self.operations), {"getDeviceDetail", "patchDeviceMetadata"})
        for case in self.scenarios.values():
            with self.subTest(case=case["id"]):
                path, method, operation = self.operations[case["operationId"]]
                self.assertEqual((path, method), ("/api/v1/devices/{id}", "get"))
                status = str(case["response"]["status"])
                response = operation["responses"][status]
                response_path = OPENAPI_PATH
                if "$ref" in response:
                    response_path, response = resolve_reference(response_path, response["$ref"])
                schema = response["content"]["application/json"]["schema"]
                schema_path = response_path
                if "$ref" in schema:
                    schema_path, schema = resolve_reference(schema_path, schema["$ref"])
                self.assertTrue(matches_schema(case["response"]["body"], schema, schema_path))
                self.assertEqual(
                    response["headers"]["Cache-Control"]["schema"]["const"],
                    "private, no-store",
                )
                self.assertEqual(
                    case["response"]["headers"]["Cache-Control"], "private, no-store",
                )
                if case["response"]["status"] >= 400:
                    code = case["response"]["body"]["error"]["code"]
                    self.assertIn(code, operation["x-error-codes"][status])
                path_item = self.openapi["paths"][path]
                request_valid = True
                for parameter in [*path_item.get("parameters", []), *operation.get("parameters", [])]:
                    parameter_path = OPENAPI_PATH
                    if "$ref" in parameter:
                        parameter_path, parameter = resolve_reference(parameter_path, parameter["$ref"])
                    if parameter["in"] == "path":
                        value = case["request"].get("path", {}).get(parameter["name"])
                    elif parameter["in"] == "header":
                        value = case["request"].get("headers", {}).get(parameter["name"])
                    else:
                        value = case["request"].get(parameter["in"], {}).get(parameter["name"])
                    if value is None:
                        request_valid = request_valid and not parameter.get("required", False)
                    elif "schema" in parameter:
                        request_valid = request_valid and matches_schema(value, parameter["schema"], parameter_path)
                self.assertEqual(request_valid, case["expectedRequestValid"])

    def test_response_preserves_007_device_fields_and_exact_pinned_snapshot(self):
        """Detail gi? ?? DTO 007 v? snapshot c? version UUID tr?ng pin c?a device."""
        base_schema = self.device_schema["$defs"]["Device"]
        detail_schema = self.openapi["components"]["schemas"]["DeviceDetailDTO"]
        registration = next(case for case in self.device_fixture["scenarios"]
                            if case["id"] == "CT-DEVICE-REGISTERED")
        published = next(case for case in self.device_fixture["scenarios"]
                         if case["id"] == "CT-PUBLISH-001")
        base_device = registration["response"]["body"]
        detail = self.scenarios["CT-DETAIL-OWNER-200"]["response"]["body"]
        snapshot = detail["templateSnapshot"]
        expected_snapshot = published["response"]["body"]["version"]

        self.assertEqual(set(base_schema["properties"]), set(BASE_DEVICE_FIELDS))
        self.assertEqual(set(detail_schema["properties"]), set(BASE_DEVICE_FIELDS) | set(DETAIL_FIELDS))
        self.assertEqual(set(detail_schema["required"]), set(base_schema["required"]) | set(DETAIL_FIELDS))
        for field in BASE_DEVICE_FIELDS:
            self.assertEqual(
                detail_schema["properties"][field]["$ref"],
                f"../schemas/device/template-device-provisioning.v1.json#/$defs/Device/properties/{field}",
            )
            self.assertEqual(detail[field], base_device[field])
        self.assertEqual(snapshot["id"], detail["templateVersionId"])
        self.assertEqual(snapshot["id"], self.fixture["compatibility"]["pinnedTemplateVersionId"])
        self.assertEqual(snapshot["model"], detail["model"])
        self.assertEqual(snapshot, {key: expected_snapshot[key]
                                    for key in ("id", "schemaVersion", "model", "streams", "commands")})
        self.assertEqual(detail["capabilities"], snapshot["commands"])
        self.assertEqual(set(detail), set(BASE_DEVICE_FIELDS) | set(DETAIL_FIELDS))
        self.assertFalse(contains_forbidden_field(detail))

    def test_protected_read_references_the_shared_auth_context_header(self):
        operation = self.operations["getDeviceDetail"][2]
        auth_context_ref = "./auth.v1.json#/components/parameters/AuthContext"
        parameter_references = [parameter.get("$ref") for parameter in operation["parameters"]]

        self.assertIn(auth_context_ref, parameter_references)
        _, auth_context = resolve_reference(OPENAPI_PATH, auth_context_ref)
        self.assertEqual(auth_context["name"], "X-Auth-Context-Id")
        self.assertEqual(auth_context["in"], "header")
        self.assertFalse(auth_context["required"])

    def test_get_operation_and_shared_error_components_match_pinned_dev(self):
        """Khóa operation GET và mọi error component dùng chung đúng SHA của dev 5edc960."""
        pins = self.fixture["getCompatibilityPins"]
        self.assertEqual(pins["sourceCommit"], "5edc960ac20e3fd00d50c656ce97e4518cf12f09")
        pinned_components = pins["canonicalJsonSha256"]
        get_path = self.openapi["paths"]["/api/v1/devices/{id}"]
        components = {
            "operation.get": get_path["get"],
            "parameters.DeviceId": self.openapi["components"]["parameters"]["DeviceId"],
            "parameters.WorkspaceContext": self.openapi["components"]["parameters"]["WorkspaceContext"],
            "schemas.DeviceDetailDTO": self.openapi["components"]["schemas"]["DeviceDetailDTO"],
            "schemas.DeviceFieldError": self.openapi["components"]["schemas"]["DeviceFieldError"],
            "schemas.DeviceErrorEnvelope": self.openapi["components"]["schemas"]["DeviceErrorEnvelope"],
        }
        for name in (
            "BadRequest", "Unauthorized", "Forbidden", "NotFound", "ContextMismatch",
            "InvalidPinnedTemplate", "ServiceUnavailable",
        ):
            components[f"responses.{name}"] = self.openapi["components"]["responses"][name]

        self.assertEqual(set(components), set(pinned_components))
        for name, component in components.items():
            with self.subTest(component=name):
                self.assertEqual(canonical_json_sha256(component), pinned_components[name])

    def test_malformed_utf8_path_uses_safe_json_validation_envelope(self):
        case = self.scenarios["CT-DETAIL-MALFORMED-UTF8-400"]
        error = case["response"]["body"]["error"]

        self.assertEqual(case["request"]["path"]["id"], "%FF")
        self.assertFalse(case["expectedRequestValid"])
        self.assertEqual(case["response"]["status"], 400)
        self.assertEqual(error["code"], "VALIDATION_ERROR")
        self.assertEqual(error["details"]["fieldErrors"], [{"path": "/id", "code": "FORMAT"}])
        self.assertNotIn("%FF", json.dumps(error))

    def test_missing_foreign_and_nonowner_share_one_public_404(self):
        """UUID thi?u, foreign v? USER kh?ng s? h?u ??u tr? c?ng error public."""
        cases = [self.scenarios[f"CT-DETAIL-{name}-404"]
                 for name in ("MISSING", "FOREIGN", "NONOWNER")]
        signatures = []
        for case in cases:
            self.assertEqual(case["response"]["status"], 404)
            error = case["response"]["body"]["error"]
            signatures.append({key: value for key, value in error.items() if key != "correlationId"})
            self.assertNotIn(case["request"]["path"]["id"], json.dumps(error))
            self.assertFalse(contains_forbidden_field(error))
        self.assertEqual(signatures[0], signatures[1])
        self.assertEqual(signatures[1], signatures[2])

    def test_error_responses_cover_runtime_codes_and_remain_private_no_store(self):
        """Mọi lỗi runtime đã ánh xạ đều có `private, no-store` và code nằm trong envelope."""
        operation = self.operations["getDeviceDetail"][2]
        codes = set().union(*operation["x-error-codes"].values())
        envelope_codes = set(
            self.openapi["components"]["schemas"]["DeviceErrorEnvelope"]["properties"]
            ["error"]["properties"]["code"]["enum"]
        )
        self.assertTrue(codes <= envelope_codes)
        for status in operation["x-error-codes"]:
            with self.subTest(status=status):
                self.assertIn(status, operation["responses"])
                _, response = resolve_reference(
                    OPENAPI_PATH, operation["responses"][status]["$ref"],
                )
                self.assertEqual(
                    response["headers"]["Cache-Control"]["schema"]["const"],
                    "private, no-store",
                )

    def test_patch_contract_keeps_get_scope_and_separates_admin_write_authority(self):
        """PATCH dùng Admin và CAS riêng; GET 010 vẫn giữ read scope, DTO pin và no-store."""
        path_item = self.openapi["paths"]["/api/v1/devices/{id}"]
        get_operation = path_item["get"]
        patch_operation = path_item["patch"]

        self.assertEqual(get_operation["operationId"], "getDeviceDetail")
        self.assertEqual(
            get_operation["x-authorization"],
            "ADMIN in the resolved workspace, or USER whose id equals the device ownerId.",
        )
        self.assertEqual(
            get_operation["responses"]["200"]["content"]["application/json"]["schema"]["$ref"],
            "#/components/schemas/DeviceDetailDTO",
        )
        self.assertIn("ADMIN", patch_operation["x-authorization"])
        self.assertIn("GET owner access does not grant PATCH", patch_operation["x-authorization"])
        self.assertEqual(
            patch_operation["x-validation-precedence"],
            [
                "session-and-current-account",
                "web-csrf-and-auth-context",
                "active-workspace-and-membership",
                "scoped-device-read-visibility",
                "workspace-admin-write-role",
                "if-match-and-body-validation",
                "compare-and-swap-revision",
                "archived-state",
            ],
        )

        references = {parameter.get("$ref") for parameter in patch_operation["parameters"]}
        self.assertIn("./auth.v1.json#/components/parameters/AuthContext", references)
        self.assertIn("./auth.v1.json#/components/parameters/CsrfToken", references)
        self.assertIn("#/components/parameters/IfMatch", references)
        if_match = self.openapi["components"]["parameters"]["IfMatch"]
        self.assertTrue(if_match["required"])
        self.assertIn("9223372036854775807", if_match["schema"]["pattern"])
        self.assertEqual(if_match["schema"]["minLength"], 3)
        self.assertEqual(if_match["schema"]["maxLength"], 21)
        self.assertEqual(if_match["schema"]["x-parsed-integer"], "positive signed 64-bit bigint")
        self.assertEqual(if_match["schema"]["x-maximum"], 9223372036854775807)
        pattern = if_match["schema"]["pattern"]
        for header in ('"1"', '"9223372036854775807"'):
            self.assertIsNotNone(re.fullmatch(pattern, header))
        for header in ('"0"', '1', 'W/"1"', '*', '"1", "2"'):
            self.assertIsNone(re.fullmatch(pattern, header))
        overflow_header = '"9223372036854775808"'
        self.assertEqual(str(int('"9223372036854775807"'[1:-1]) + 1), overflow_header[1:-1])
        self.assertIsNone(re.fullmatch(pattern, overflow_header))

        patch_schema = self.openapi["components"]["schemas"]["DevicePatch"]
        self.assertEqual(set(patch_schema["properties"]), {"name", "room", "tags"})
        self.assertEqual(patch_schema["minProperties"], 1)
        self.assertFalse(patch_schema["additionalProperties"])
        self.assertIn("workspaceId", patch_schema["x-immutable-fields"])
        self.assertEqual(
            patch_schema["x-immutable-field-error"],
            "422 top-level FIELD_IMMUTABLE; details.fieldErrors identifies the immutable path.",
        )
        self.assertEqual(patch_schema["properties"]["room"]["type"], ["string", "null"])
        self.assertEqual(patch_schema["properties"]["tags"]["x-order-significant"], True)
        self.assertEqual(patch_schema["properties"]["tags"]["x-duplicate-policy"], "REJECT_AFTER_NFC_TRIM_CASE_SENSITIVE")
        self.assertEqual(patch_schema["properties"]["tags"]["maxItems"], 10)
        self.assertIn("U+0000 returns 422 VALIDATION_ERROR/FORMAT", patch_schema["description"])
        field_codes = self.openapi["components"]["schemas"]["DeviceMutationFieldError"]["properties"]["code"]["enum"]
        self.assertIn("MAX_ITEMS", field_codes)

        self.assertEqual(
            patch_operation["responses"]["200"]["content"]["application/json"]["schema"]["$ref"],
            "#/components/schemas/DeviceDTO",
        )
        self.assertNotIn("ETag", patch_operation["responses"]["200"].get("headers", {}))
        self.assertEqual(self.openapi["info"]["x-contract-status"], "INTEGRATED_LAB_ONLY")
        status = self.fixture["metadataContractStatus"]
        self.assertEqual(patch_operation["x-implementation-status"], "MOUNTED_INTEGRATED_LAB_ONLY")
        self.assertEqual(status["implementation"], patch_operation["x-implementation-status"])
        scope = {
            "router": "integrated_lab_router",
            "feature": "integrated-lab",
            "migrationNumber": "0028",
            "productionActivation": False,
        }
        self.assertEqual(patch_operation["x-runtime-scope"], scope)
        description = patch_operation["description"]
        self.assertIn(
            f'Mounted only by the {scope["feature"]} router with migration {scope["migrationNumber"]}.',
            description,
        )
        self.assertNotIn("contract-only", description.lower())
        self.assertNotIn("route publication is blocked", description.lower())
        self.assertEqual({key: status[key] for key in scope}, scope)
        self.assertIs(status["runtimeEvidence"], True)
        self.assertEqual(status["atomicityGate"], "VERIFIED_INTEGRATED_LAB_ONLY")

    def test_metadata_fixtures_match_response_contract_and_error_precedence(self):
        """Fixture G1 khóa error precedence, If-Match, JSON body và Cache-Control."""
        operation = self.operations["patchDeviceMetadata"][2]
        if_match_pattern = self.openapi["components"]["parameters"]["IfMatch"]["schema"]["pattern"]
        envelope_codes = set(
            self.openapi["components"]["schemas"]["DeviceMutationErrorEnvelope"]["properties"]
            ["error"]["properties"]["code"]["enum"]
        )
        declared_codes = set().union(*operation["x-error-codes"].values())
        self.assertTrue(declared_codes <= envelope_codes)
        self.assertEqual(set(operation["responses"]) - {"200"}, set(operation["x-error-codes"]))
        for status, response_ref in operation["responses"].items():
            if status == "200":
                response = response_ref
            else:
                _, response = resolve_reference(OPENAPI_PATH, response_ref["$ref"])
            self.assertEqual(response["headers"]["Cache-Control"]["schema"]["const"], "private, no-store")
        for case in self.metadata_scenarios.values():
            with self.subTest(case=case["id"]):
                status = str(case["response"]["status"])
                response = operation["responses"][status]
                response_path = OPENAPI_PATH
                if "$ref" in response:
                    response_path, response = resolve_reference(response_path, response["$ref"])
                    self.assertEqual(
                        response["content"]["application/json"]["schema"]["$ref"],
                        "#/components/schemas/DeviceMutationErrorEnvelope",
                    )
                schema = response["content"]["application/json"]["schema"]
                schema_path = response_path
                if "$ref" in schema:
                    schema_path, schema = resolve_reference(schema_path, schema["$ref"])
                self.assertTrue(matches_schema(case["response"]["body"], schema, schema_path))
                self.assertEqual(response["headers"]["Cache-Control"]["schema"]["const"], "private, no-store")
                self.assertEqual(case["response"]["headers"]["Cache-Control"], "private, no-store")
                if case["response"]["status"] >= 400:
                    error = case["response"]["body"]["error"]
                    self.assertIn(error["code"], operation["x-error-codes"][status])
                    self.assertIn(error["code"], envelope_codes)
                if case["expectedRequestValid"]:
                    request_schema = operation["requestBody"]["content"]["application/json"]["schema"]
                    request_path = OPENAPI_PATH
                    if "$ref" in request_schema:
                        request_path, request_schema = resolve_reference(request_path, request_schema["$ref"])
                    self.assertTrue(matches_schema(case["request"]["body"], request_schema, request_path))
                    self.assertIsNotNone(re.fullmatch(
                        if_match_pattern, case["request"]["headers"]["If-Match"],
                    ))

        self.assertEqual(self.metadata_scenarios["CT-META-AUTH-INVALID-401"]["response"]["status"], 401)
        self.assertIsNone(re.fullmatch(
            if_match_pattern,
            self.metadata_scenarios["CT-META-AUTH-INVALID-401"]["request"]["headers"]["If-Match"],
        ))
        self.assertEqual(self.metadata_scenarios["CT-META-READABLE-NONADMIN-403"]["response"]["status"], 403)
        self.assertIsNone(re.fullmatch(
            if_match_pattern,
            self.metadata_scenarios["CT-META-READABLE-NONADMIN-403"]["request"]["headers"]["If-Match"],
        ))
        self.assertEqual(self.metadata_scenarios["CT-META-HIDDEN-404"]["response"]["status"], 404)
        hidden = self.metadata_scenarios["CT-META-HIDDEN-404"]
        self.assertEqual(hidden["context"]["deviceVisibility"], "FOREIGN_WORKSPACE")
        self.assertEqual(hidden["context"]["membership"], "ACTIVE")
        self.assertEqual(hidden["context"]["role"], "ADMIN")
        self.assertEqual(hidden["context"]["deviceId"], hidden["request"]["path"]["id"])
        self.assertEqual(hidden["context"]["requestWorkspaceId"], hidden["request"]["headers"]["X-Workspace-Id"])
        self.assertNotEqual(hidden["context"]["deviceWorkspaceId"], hidden["request"]["headers"]["X-Workspace-Id"])
        self.assertNotEqual(
            hidden["request"]["path"]["id"],
            self.scenarios["CT-DETAIL-OWNER-200"]["request"]["path"]["id"],
        )
        self.assertIsNone(re.fullmatch(if_match_pattern, hidden["request"]["headers"]["If-Match"]))
        precedence = operation["x-validation-precedence"]
        self.assertLess(precedence.index("scoped-device-read-visibility"), precedence.index("if-match-and-body-validation"))
        self.assertEqual(self.metadata_scenarios["CT-META-STALE-ARCHIVED-412"]["response"]["body"]["error"]["code"], "VERSION_CONFLICT")
        self.assertEqual(self.metadata_scenarios["CT-META-CURRENT-ARCHIVED-409"]["response"]["body"]["error"]["code"], "DEVICE_STATE_CONFLICT")

        owner_id = self.scenarios["CT-DETAIL-OWNER-200"]["response"]["body"]["ownerId"]
        workspace_id = self.scenarios["CT-DETAIL-OWNER-200"]["response"]["body"]["workspaceId"]
        for case_id, field, current_value in (
            ("CT-META-IMMUTABLE-OWNER-SAME-VALUE-422", "ownerId", owner_id),
            ("CT-META-IMMUTABLE-WORKSPACE-SAME-VALUE-422", "workspaceId", workspace_id),
        ):
            case = self.metadata_scenarios[case_id]
            error = case["response"]["body"]["error"]
            self.assertEqual(case["response"]["status"], 422)
            self.assertEqual(case["request"]["body"][field], current_value)
            self.assertEqual(error["code"], "FIELD_IMMUTABLE")
            self.assertEqual(error["details"]["fieldErrors"], [{"path": f"/{field}", "code": "FIELD_IMMUTABLE"}])

        overflow_case = self.metadata_scenarios["CT-META-IF-MATCH-BIGINT-OVERFLOW-400"]
        self.assertEqual(overflow_case["response"]["status"], 400)
        self.assertEqual(overflow_case["response"]["body"]["error"]["code"], "INVALID_IF_MATCH")
        self.assertIsNone(re.fullmatch(if_match_pattern, overflow_case["request"]["headers"]["If-Match"]))

    def test_normalization_and_accepted_noop_fixtures_pin_revision_semantics(self):
        """Normalization giữ clear, NFC, thứ tự tag và no-op CAS tăng revision đúng một lần."""
        cases = {case["id"]: case for case in self.fixture["normalizationCases"]}
        self.assertEqual(cases["CT-META-NORMALIZE-NAME-NFC-TRIM"]["normalized"], "Café fan")
        self.assertEqual(cases["CT-META-NORMALIZE-ROOM-EMPTY-CLEAR"]["normalized"], None)
        self.assertEqual(cases["CT-META-NORMALIZE-TAGS-ORDERED-CASE-SENSITIVE"]["normalized"], ["fan", "Fan", "café"])
        self.assertFalse(cases["CT-META-TAGS-NORMALIZED-DUPLICATE-REJECT"]["valid"])
        self.assertFalse(cases["CT-META-TAGS-NULL-REJECT"]["valid"])

        noop = self.metadata_scenarios["CT-META-NORMALIZED-NOOP-200"]
        self.assertEqual(noop["expectedSemantics"]["revisionDelta"], 1)
        self.assertTrue(noop["expectedSemantics"]["auditNoOp"])
        self.assertEqual(noop["expectedSemantics"]["auditChangedFields"], [])
        self.assertEqual(noop["expectedSemantics"]["outboxChangedFields"], [])
        self.assertEqual(noop["response"]["body"]["revision"], 2)
        original = self.scenarios["CT-DETAIL-OWNER-200"]["response"]["body"]
        self.assertNotEqual(noop["response"]["body"]["updatedAt"], original["updatedAt"])

    def test_redacted_device_updated_producer_consumer_trace_pins_067_and_009_split(self):
        """Trace tổng hợp pin outbox đỏ nhạy cảm, envelope 067 và revision độc lập với 009."""
        trace = self.fixture["deviceUpdatedProducerConsumerLog"]
        schemas = self.openapi["components"]["schemas"]
        intent_schema = schemas["DeviceUpdatedOutboxIntent"]
        event_schema = schemas["DeviceUpdatedEvent"]
        intent = trace["producer"]["durableOutboxIntent"]
        event = trace["adapter"]["websocketEnvelope"]
        noop_intent = trace["producer"]["noOpDurableOutboxIntent"]

        self.assertTrue(matches_schema(intent, intent_schema, OPENAPI_PATH))
        self.assertTrue(matches_schema(noop_intent, intent_schema, OPENAPI_PATH))
        self.assertTrue(matches_schema(event, event_schema, OPENAPI_PATH))
        self.assertEqual(
            set(event),
            {"eventId", "type", "workspaceId", "resourceId", "revision", "occurredAt", "data"},
        )
        self.assertEqual(event["eventId"], intent["outboxEventId"])
        self.assertEqual(event["type"], intent["eventType"])
        self.assertEqual(event["workspaceId"], intent["workspaceId"])
        self.assertEqual(event["resourceId"], intent["payload"]["deviceId"])
        self.assertEqual(event["revision"], intent["payload"]["revision"])
        self.assertEqual(event["occurredAt"], intent["createdAt"])
        self.assertTrue(event["occurredAt"].endswith("Z"))
        self.assertEqual(event["data"], intent["payload"]["data"])
        self.assertEqual(trace["producer"]["atomicCommitWrites"][-1], "durable-outbox-intent")
        self.assertTrue(trace["producer"]["atomicityRequired"])
        self.assertFalse(trace["producer"]["redaction"]["metadataValuesIncluded"])
        self.assertFalse(trace["producer"]["redaction"]["deviceDtoIncluded"])
        self.assertTrue(trace["consumer"]["presenceVersionIndependent"])
        contract_status = self.fixture["metadataContractStatus"]
        self.assertNotIn("deliveryGate", contract_status)
        self.assertEqual(contract_status["scopedDeviceUpdatedDelivery067"], "NOT_RUN_FEAT_TN_067_SCOPED_DELIVERY")
        self.assertEqual(contract_status["presenceCoexistenceFullDetail009"], "NOT_RUN_FEAT_TN_009_PRESENCE_COEXISTENCE_FULL_DETAIL_PROOF")
        self.assertNotIn("deliveryGate", trace["consumer"])
        self.assertEqual(trace["consumer"]["scopedDeviceUpdatedDelivery067"], "NOT_RUN")
        self.assertEqual(trace["consumer"]["presenceCoexistenceFullDetail009"], "NOT_RUN_FEAT_TN_009_PRESENCE_COEXISTENCE_FULL_DETAIL_PROOF")
        self.assertIn("WsDevicePresenceChangedEvent", self.fixture["contractPins"]["websocketEnvelopeShape"])
        self.assertEqual(noop_intent["payload"]["data"]["changedFields"], [])
        self.assertNotIn("presenceVersion", json.dumps(intent))
        self.assertNotIn("presenceVersion", json.dumps(event))
        for excluded in trace["producer"]["redaction"]["excludedPayloadProperties"]:
            self.assertNotIn(excluded, intent["payload"])
        self.assertEqual(
            [case["decision"] for case in trace["consumer"]["revisionCases"]],
            ["INVALIDATE_AND_REFETCH", "IGNORE_STALE", "IGNORE_DUPLICATE"],
        )

    def test_contract_excludes_unapproved_presence_and_telemetry_projection(self):
        """Contract giữ GET 010 và metadata PATCH, nhưng không thêm presence hoặc telemetry projection."""
        self.assertEqual(set(self.openapi["paths"]), {"/api/v1/devices/{id}"})
        self.assertEqual(set(self.openapi["paths"]["/api/v1/devices/{id}"]) - {"parameters"}, {"get", "patch"})
        detail_fields = set(self.openapi["components"]["schemas"]["DeviceDetailDTO"]["properties"])
        self.assertTrue({"presenceVersion", "clockStatus", "latestTelemetry"}.isdisjoint(detail_fields))
        deferred = " ".join(self.openapi["info"]["description"].lower().split())
        for marker in ("latest telemetry", "presenceversion", "clockstatus"):
            self.assertIn(marker, deferred)


if __name__ == "__main__":
    unittest.main()
