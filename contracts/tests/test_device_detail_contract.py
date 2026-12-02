"""Ki?m tra contract GET scoped cho device v? immutable template pin."""

import json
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
            set(schema.get("required", [])) <= value.keys()
            and (schema.get("additionalProperties") is not False or value.keys() <= properties.keys())
            and all(matches_schema(value[key], rule, document_path)
                    for key, rule in properties.items() if key in value)
        )
    if isinstance(value, list):
        return (
            schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", len(value))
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
    """Kh?a contract c?a m?t GET scoped, 007 DTO, pin v? l?i 404 kh?ng ph?n bi?t."""

    @classmethod
    def setUpClass(cls):
        """N?p contract c?ng schema/fixture g?c c?a FEAT-TN-007."""
        cls.openapi = load_json(OPENAPI_PATH)
        cls.fixture = load_json(FIXTURE_PATH)
        cls.device_schema = load_json(DEVICE_SCHEMA_PATH)
        cls.device_fixture = load_json(DEVICE_FIXTURE_PATH)
        cls.scenarios = {case["id"]: case for case in cls.fixture["scenarios"]}
        cls.operations = {
            operation["operationId"]: (path, method, operation)
            for path, methods in cls.openapi["paths"].items()
            for method, operation in methods.items()
            if isinstance(operation, dict) and "operationId" in operation
        }

    def test_fixture_responses_match_get_schema_and_private_no_store(self):
        """Mỗi golden response khớp status, schema, workspace header và `private, no-store`."""
        self.assertEqual(self.fixture["contractVersion"], self.openapi["info"]["version"])
        self.assertEqual(set(self.operations), {"getDeviceDetail"})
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

    def test_contract_excludes_unapproved_presence_telemetry_and_mutation(self):
        """Contract v1 core ch? khai b?o UUID GET, kh?ng khai b?o write ho?c projection ch?a duy?t."""
        self.assertEqual(set(self.openapi["paths"]), {"/api/v1/devices/{id}"})
        self.assertEqual(set(self.openapi["paths"]["/api/v1/devices/{id}"]) - {"parameters"}, {"get"})
        detail_fields = set(self.openapi["components"]["schemas"]["DeviceDetailDTO"]["properties"])
        self.assertTrue({"presenceVersion", "clockStatus", "latestTelemetry"}.isdisjoint(detail_fields))
        deferred = " ".join(self.openapi["info"]["description"].lower().split())
        for marker in ("latest telemetry", "presenceversion", "clockstatus", "metadata mutation"):
            self.assertIn(marker, deferred)


if __name__ == "__main__":
    unittest.main()
