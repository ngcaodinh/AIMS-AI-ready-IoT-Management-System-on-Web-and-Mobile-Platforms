"""Kiểm tra schema và fixture tổng hợp của Batch 1 mà không gọi provider."""
import csv
import hashlib
import io
import json
import math
import re
import unittest
from datetime import datetime
from itertools import combinations
from pathlib import Path
from uuid import UUID


CONTRACTS = Path(__file__).resolve().parents[1]
OPENAPI = CONTRACTS / "openapi" / "batch-1.v1.json"
LANES = ("telemetry", "command", "dashboard")
JSON_TYPES = {
    "object": lambda x: type(x) is dict,
    "array": lambda x: type(x) is list,
    "string": lambda x: type(x) is str,
    "integer": lambda x: type(x) is int or type(x) is float and x.is_integer(),
    "number": lambda x: type(x) is int or type(x) is float and math.isfinite(x),
    "boolean": lambda x: type(x) is bool,
    "null": lambda x: x is None,
}


def load(path):
    """Đọc JSON UTF-8 từ các artifact đã pin."""
    return json.loads(path.read_text(encoding="utf-8"))


def resolve(path, reference):
    """Đọc đích tham chiếu nội bộ và giải mã từng đoạn JSON Pointer."""
    file, _, pointer = reference.partition("#")
    target = (path.parent / file).resolve() if file else path
    value = load(target)
    for segment in pointer.split("/")[1:]:
        value = value[segment.replace("~1", "/").replace("~0", "~")]
    return target, value


def accepts(value, schema, path):
    """Đối chiếu fixture với các từ khóa schema đang dùng trong Batch 1."""
    if "$ref" in schema:
        target, rule = resolve(path, schema["$ref"])
        if not accepts(value, rule, target):
            return False
    for key, test in (
        ("allOf", all), ("anyOf", any), ("oneOf", lambda items: sum(items) == 1)
    ):
        if key in schema and not test(accepts(value, rule, path) for rule in schema[key]):
            return False
    if "not" in schema and accepts(value, schema["not"], path):
        return False
    if "if" in schema:
        selected = "then" if accepts(value, schema["if"], path) else "else"
        if not accepts(value, schema.get(selected, {}), path):
            return False
    kinds = schema.get("type", [])
    if isinstance(kinds, str):
        kinds = [kinds]
    if kinds and not any(JSON_TYPES[kind](value) for kind in kinds):
        return False
    if "const" in schema:
        expected = schema["const"]
        if type(value) is not type(expected) or value != expected:
            return False
    if "enum" in schema and not any(type(value) is type(item) and value == item for item in schema["enum"]):
        return False
    if type(value) is dict:
        props = schema.get("properties", {})
        if not set(schema.get("required", ())) <= value.keys():
            return False
        if not schema.get("minProperties", 0) <= len(value) <= schema.get("maxProperties", len(value)):
            return False
        for name, item in value.items():
            if not accepts(name, schema.get("propertyNames", {}), path):
                return False
            rule = props.get(name, schema.get("additionalProperties", {}))
            if rule is False or not accepts(item, rule, path):
                return False
    if type(value) is list:
        if not schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", len(value)):
            return False
        if not all(accepts(item, schema.get("items", {}), path) for item in value):
            return False
    if type(value) is str:
        if not schema.get("minLength", 0) <= len(value) <= schema.get("maxLength", len(value)):
            return False
        if "pattern" in schema and not re.search(schema["pattern"], value):
            return False
        if schema.get("format") == "date-time":
            try:
                datetime.fromisoformat(value)
            except ValueError:
                return False
    if type(value) in (int, float):
        return schema.get("minimum", value) <= value <= schema.get("maximum", value)
    return True


def references(value):
    """Duyệt các tham chiếu để phát hiện đường dẫn hoặc đích đã đổi tên."""
    if isinstance(value, dict):
        if "$ref" in value:
            yield value["$ref"]
        for child in value.values():
            yield from references(child)
    if isinstance(value, list):
        for child in value:
            yield from references(child)


def fixtures(lane):
    """Đọc fixture và xác định đường dẫn schema mà consumer dùng."""
    path = CONTRACTS / "fixtures" / "api" / f"{lane}.v1.json"
    fixture = load(path)
    return fixture, (path.parent / fixture["schema"]).resolve()


def candidate_issue(widgets, given):
    """Kiểm các bất biến layout và ví dụ binding ngoài khả năng JSON Schema."""
    if len({widget["id"] for widget in widgets}) != len(widgets):
        return "DUPLICATE_ID"
    if len({widget["mobileOrder"] for widget in widgets}) != len(widgets):
        return "DUPLICATE_ORDER"
    layouts = [widget["layout"] for widget in widgets]
    if any(box["x"] + box["w"] > 12 or box["y"] + box["h"] > 1000 for box in layouts):
        return "OUT_OF_GRID"
    for first, second in combinations(layouts, 2):
        if all(first[axis] < second[axis] + second[size] and
               second[axis] < first[axis] + first[size] for axis, size in (("x", "w"), ("y", "h"))):
            return "OVERLAP"
    for widget in widgets:
        cfg = widget.get("config", {})
        if widget["type"] == "GAUGE" and "min" in cfg and cfg["min"] >= cfg["max"]:
            return "INVALID_GAUGE_BOUNDS"
        if widget["type"] == "SWITCH" and given and (
            given["streamDirection"] == "READ" or given["streamType"] != "BOOLEAN"
        ):
            return "BINDING_UNAVAILABLE"
    return None


class BatchOneContractTests(unittest.TestCase):
    """Kiểm version, fixture và quan hệ có ý nghĩa giữa nhiều boundary."""

    def test_schema_references_and_negative_examples(self):
        """Mọi tham chiếu phải tồn tại, mỗi ví dụ hợp lệ hoặc bị từ chối như khai báo."""
        paths = [OPENAPI]
        for lane in LANES:
            fixture, path = fixtures(lane)
            schema = load(path)
            self.assertEqual(fixture["contractVersion"], schema["x-contract-version"])
            paths.append(path)
            for example in fixture["examples"]:
                with self.subTest(lane=lane, case=example["name"]):
                    rule = schema["$defs"][example["definition"]]
                    self.assertEqual(example["valid"], accepts(example["payload"], rule, path))
        for path in paths:
            for reference in references(load(path)):
                with self.subTest(file=path.name, reference=reference):
                    resolve(path, reference)

    def test_http_errors_match_operations(self):
        """Mỗi lỗi fixture nằm trong status và enum code của operation liên quan."""
        spec = load(OPENAPI)
        operations = {
            operation["operationId"]: operation
            for path in spec["paths"].values()
            for operation in path.values()
        }
        for lane in LANES:
            fixture, _ = fixtures(lane)
            for operation, status, code in fixture["httpErrors"]:
                response = operations[operation]["responses"][str(status)]
                rule = response["content"]["application/json"]["schema"]
                details = {"currentRevision": 5} if operation in ("patchDashboard", "deleteDashboard") and status == 412 else {}
                payload = {"error": {
                    "code": code, "message": "Synthetic", "details": details, "correlationId": "synthetic",
                }}
                with self.subTest(operation=operation, status=status, code=code):
                    self.assertTrue(accepts(payload, rule, OPENAPI))

    def test_unknown_pinned_stream_error_is_specific_to_history(self):
        """FEAT014 §8.3 uses INVALID_STREAM while FEAT015 §12 keeps field validation."""
        paths = load(OPENAPI)["paths"]
        route = "/api/v1/devices/{id}/telemetry"
        error = {"error": {
            "code": "INVALID_STREAM", "message": "Synthetic", "details": {}, "correlationId": "synthetic",
        }}
        for path, expected in ((route, True), (route + "/export", False)):
            schema = paths[path]["get"]["responses"]["422"]["content"]["application/json"]["schema"]
            self.assertEqual(accepts(error, schema, OPENAPI), expected)

    def test_command_replay_and_reconciliation(self):
        """Admission cũ giữ TTL, Get thấy revision mới và ACK không viết lại UNKNOWN."""
        fixture, _ = fixtures("command")
        examples = {case["name"]: case["payload"] for case in fixture["examples"]}
        replay = fixture["replay"]
        original, retry, current = (examples[replay[key]] for key in ("original", "retry", "lookup"))
        self.assertEqual(original, retry)
        self.assertEqual(original["id"], current["id"])
        self.assertGreater(current["revision"], original["revision"])
        self.assertEqual(original["expiresAt"], current["expiresAt"])
        ttl = datetime.fromisoformat(original["expiresAt"]) - datetime.fromisoformat(original["issuedAt"])
        self.assertEqual(ttl.total_seconds(), 10)
        ack = examples["manual-resolution-keeps-unknown"]
        late = examples["late-proof-keeps-unknown"]
        self.assertEqual(ack["manualObservation"], late["manualObservation"])
        self.assertIsNone(late["reported"])
        self.assertEqual(late["outcome"], "UNKNOWN")
        self.assertEqual(late["lateEvidence"][0]["reported"], {"fan": True})

    def test_failed_applied_at_alone_does_not_supply_rest_observation(self):
        """Packet FAILED chỉ có appliedAt không thể cấp read-back hoặc provenance cho REST."""
        fixture, path = fixtures("command")
        examples = {case["name"]: case["payload"] for case in fixture["examples"]}
        packet = examples["failed-applied-at-without-readback-ignored"]
        no_readback = examples["failed-no-readback"]
        genuine = examples["failed-readback-without-applied-at"]
        rule = load(path)["$defs"]["CommandDTO"]
        self.assertNotIn("reported", packet)
        self.assertEqual(packet["commandId"], no_readback["id"])
        with_matching_code = {**no_readback, "resultCode": packet["resultCode"]}
        self.assertTrue(accepts(with_matching_code, rule, path))
        self.assertFalse(accepts({**with_matching_code, "observedAt": packet["appliedAt"]}, rule, path))
        self.assertFalse(accepts({**with_matching_code, "provenance": "DEVICE_RESULT"}, rule, path))
        self.assertEqual(genuine["reported"], {genuine["actuatorKey"]: False})
        self.assertEqual(genuine["provenance"], "DEVICE_RESULT")
        self.assertIsNone(genuine["observedAt"])

    def test_dashboard_capabilities_and_value_cases(self):
        """Kiểm sáu kiểu, thứ tự rời và phân biệt zero, null và thiếu mẫu."""
        fixture, path = fixtures("dashboard")
        examples = {case["name"]: case["payload"] for case in fixture["examples"]}
        widgets = examples["six-widgets-sparse-mobile-order"]["widgets"]
        self.assertEqual({widget["type"] for widget in widgets}, load(path)["x-widget-capability-matrix"].keys())
        self.assertIsNone(candidate_issue(widgets, None))
        mobile_widgets = sorted(widgets, key=lambda widget: widget["mobileOrder"])
        self.assertEqual([widget["mobileOrder"] for widget in mobile_widgets], fixture["expectedMobileWidgetOrder"])
        self.assertEqual([widget["id"] for widget in mobile_widgets], fixture["expectedMobileWidgetIds"])
        self.assertEqual({widget["id"]: widget for widget in mobile_widgets},
                         {widget["id"]: widget for widget in widgets})
        for case in fixture["candidateChecks"]:
            with self.subTest(case=case["reason"]):
                self.assertEqual(case["reason"], candidate_issue(case["widgets"], case.get("given")))
        telemetry, _ = fixtures("telemetry")
        series = {case["name"]: case["payload"] for case in telemetry["examples"]}
        for case in fixture["valueScenarios"]:
            with self.subTest(case=case["expected"]):
                points = series[case["sample"]]["items"]
                if "pointIndex" in case:
                    point = points[case["pointIndex"]]
                    self.assertEqual(point["value"], 0 if case["expected"] == "VALUE_ZERO" else None)
                else:
                    self.assertEqual(points, [])

    def test_dashboard_cas_conflict_and_retry_contract(self):
        """Ràng buộc lỗi header, revision giới hạn và nội dung 412 không làm lộ draft."""
        dashboard = load(OPENAPI)["paths"]["/api/v1/dashboards/{id}"]
        for method in ("patch", "delete"):
            with self.subTest(method=method):
                operation = dashboard[method]
                header = next(parameter for parameter in operation["parameters"] if parameter.get("name") == "If-Match")
                self.assertTrue(header["required"])
                responses = operation["responses"]
                for status, code in (("400", "INVALID_IF_MATCH"), ("409", "REVISION_LIMIT_REACHED"),
                                     ("428", "PRECONDITION_REQUIRED")):
                    error = responses[status]["content"]["application/json"]["schema"]
                    self.assertIn(code, error["properties"]["error"]["properties"]["code"]["enum"])
                stale = responses["412"]["content"]["application/json"]["schema"]
                details = stale["properties"]["error"]["properties"]["details"]
                self.assertTrue(accepts({"currentRevision": 5}, details, OPENAPI))
                for payload in ({}, {"currentRevision": 0}, {"currentRevision": 9007199254740992},
                                {"currentRevision": 5, "widgets": []}):
                    self.assertFalse(accepts(payload, details, OPENAPI))
        self.assertIn("same If-Match can return 412", dashboard["patch"]["description"])
        self.assertIn("replay can return 404", dashboard["delete"]["description"])

    def test_dashboard_lost_create_and_cursor_scope(self):
        """Khôi phục qua list/get chỉ thấy dashboard còn hiệu lực của đúng owner."""
        fixture, _ = fixtures("dashboard")
        examples = {entry["name"]: entry["payload"] for entry in fixture["examples"]}
        for case in fixture["listScenarios"]:
            with self.subTest(case=case["name"]):
                scope = case["scope"]
                visible = [
                    row for row in case["given"]
                    if not row.get("deleted") and all(row[key] == value for key, value in scope.items())
                ]
                self.assertCountEqual([row["id"] for row in visible], case["eligibleIds"])
                self.assertEqual(len({row["name"] for row in visible}), 1)
                self.assertGreater(len(visible), case["limit"])
                self.assertEqual(case["sort"], {"keys": ["createdAt", "id"], "direction": "DESC"})
                ordered = sorted(visible, key=lambda row: (
                    datetime.fromisoformat(row["createdAt"]), UUID(row["id"]),
                ), reverse=True)
                self.assertEqual(ordered[0]["createdAt"], ordered[1]["createdAt"])
                self.assertNotEqual(ordered[1]["createdAt"], ordered[2]["createdAt"])
                pages = [examples[name] for name in case["pageFixtures"]]
                self.assertTrue(all(len(page["items"]) == case["limit"] for page in pages))
                self.assertTrue(all(page["nextCursor"] for page in pages[:-1]))
                self.assertIsNone(pages[-1]["nextCursor"])
                self.assertEqual([item["id"] for page in pages for item in page["items"]],
                                 case["expectedOrderedIds"])
                self.assertEqual([row["id"] for row in ordered], case["expectedOrderedIds"])
                self.assertEqual(examples["lost-create-scoped-detail"]["id"], case["selectedDetailId"])
                self.assertFalse(case["nameMatchIsConclusive"])
                self.assertEqual(case["nextAction"], "SCOPED_GET")
                self.assertEqual(case["automaticPostCount"], 0)

    def test_telemetry_canonical_vector_and_receipt_semantics(self):
        """Kiểm byte/hash mẫu và receipt fixture, không thay canonicalizer của provider."""
        fixture, _ = fixtures("telemetry")
        for vector in fixture["canonicalBodyVectors"]:
            for wire in vector["wireInputs"]:
                self.assertEqual(json.loads(wire), json.loads(vector["canonicalBody"]))
            self.assertEqual(hashlib.sha256(vector["canonicalBody"].encode()).hexdigest(), vector["sha256"])
        for vector in fixture["canonicalConflictVectors"]:
            with self.subTest(vector=vector["name"]):
                first, second = map(json.loads, vector["canonicalBodies"])
                self.assertEqual((first["bootId"], first["messageId"]), (second["bootId"], second["messageId"]))
                actual = [hashlib.sha256(body.encode()).hexdigest() for body in vector["canonicalBodies"]]
                self.assertEqual(actual, vector["sha256"])
                self.assertNotEqual(*actual)
        outcomes = fixture["receiptSemantics"]
        self.assertEqual([case["expectedReceipt"] for case in outcomes],
                         ["STORED", "MESSAGE_ID_CONFLICT", "APPLICATION_BLOCKED", None])
        self.assertTrue(all(case["newEnvelopeCount"] == 0 for case in outcomes[:3]))

    def test_csv_record_count_and_encoding(self):
        """Đếm bản ghi CSV thay vì newline và giữ riêng zero, null và văn bản."""
        fixture, path = fixtures("telemetry")
        profile = load(path)["x-csv"]
        csv_fixture = fixture["csv"]
        stream = io.StringIO(newline="")
        stream.write("\ufeff")
        writer = csv.writer(stream, quoting=csv.QUOTE_ALL, lineterminator=profile["recordSeparator"])
        writer.writerow(profile["rawColumns"])
        writer.writerows(csv_fixture["rawRecords"])
        data = stream.getvalue().encode("utf-8")
        reader = csv.DictReader(io.StringIO(data.decode("utf-8-sig"), newline=""))
        records = list(reader)
        self.assertEqual(len(records), int(csv_fixture["responseHeaders"]["X-Export-Row-Count"]))
        self.assertEqual(records[0]["value"], "0")
        self.assertEqual((records[1]["value"], records[1]["quality"]), ("", "NULL"))
        self.assertEqual(records[2]["value"], csv_fixture["rawRecords"][2][4])
        self.assertTrue(records[2]["value"].startswith(profile["textPrefix"]))
        coverage = {case["name"]: case for case in csv_fixture["coverageScenarios"]}
        self.assertFalse(coverage["full"]["retentionTruncated"])
        self.assertEqual(coverage["full"]["requestedRange"], coverage["full"]["coverageRange"])
        self.assertTrue(coverage["partial"]["retentionTruncated"])
        self.assertGreater(coverage["partial"]["coverageRange"]["from"],
                           coverage["partial"]["requestedRange"]["from"])
        self.assertIsNone(coverage["empty"]["coverageRange"])
        self.assertEqual(coverage["empty"]["rowCount"], 0)
        self.assertEqual(coverage["full"]["rowCount"], 0)
        wire = load(OPENAPI)["paths"]["/api/v1/devices/{id}/telemetry/export"]["get"]["responses"]["200"]["headers"]
        header_rule = load(path)["$defs"]["CsvCoverageHeaders"]
        for name in header_rule["required"]:
            self.assertTrue(wire[name]["required"])
            target, rule = resolve(OPENAPI, wire[name]["schema"]["$ref"])
            self.assertEqual((target, rule), (path, header_rule["properties"][name]))
        for case in coverage.values():
            with self.subTest(case=case["name"]):
                headers = case["headers"]
                self.assertEqual(headers["X-Export-Requested-Range"],
                                 "/".join(case["requestedRange"][key] for key in ("from", "to")))
                interval = case["coverageRange"]
                self.assertEqual(headers["X-Export-Coverage-Range"],
                                 "none" if interval is None else "/".join(interval[key] for key in ("from", "to")))
                self.assertEqual(headers["X-Export-Retention-Truncated"],
                                 str(case["retentionTruncated"]).lower())
                self.assertEqual(headers["X-Export-Row-Count"], str(case["rowCount"]))

    def test_command_invalidation_is_scoped_metadata(self):
        """Khớp command ID/revision và chỉ lấy lại DTO trong scope hiện tại."""
        fixture, _ = fixtures("command")
        examples = {entry["name"]: entry["payload"] for entry in fixture["examples"]}
        dto = examples["late-proof-keeps-unknown"]
        for case in fixture["invalidationScenarios"]:
            with self.subTest(case=case["name"]):
                event = examples[case["event"]]
                self.assertEqual(event["type"], "command.updated")
                self.assertEqual(event["data"], {"deviceId": dto["deviceId"]})
                self.assertEqual(event["resourceId"], dto["id"])
                self.assertEqual(event["workspaceId"], dto["workspaceId"])
                self.assertEqual(event["revision"], dto["revision"])
                should_refetch = (case["sameGeneration"] and case["sameWorkspace"]
                                  and event["revision"] > case["currentRevision"])
                self.assertEqual(case["expected"], "SCOPED_GET" if should_refetch else "IGNORE")
                self.assertEqual(case["expectedWebhookCount"], 0)
