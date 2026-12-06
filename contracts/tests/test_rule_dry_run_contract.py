"""Kiểm schema ứng viên FEAT029 độc lập với route và hạ tầng runtime."""

import hashlib
import json
from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


ROOT = Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "schemas/rule/dry-run.v1.json"
FIXTURE = ROOT / "fixtures/rule/dry-run.v1.json"


class RuleDryRunContractTests(unittest.TestCase):
    """Đối chiếu wire, điều kiện lỗi và hash của fixture tổng hợp."""

    @classmethod
    def setUpClass(cls):
        """Nạp schema và fixture UTF-8 từ worktree hiện hành."""
        cls.schema = load_json(SCHEMA)
        cls.defs = cls.schema["$defs"]
        cls.fixture = load_json(FIXTURE)

    def test_examples_reuse_typed_draft_and_condition_trace(self):
        """Các ví dụ kết quả dùng trace FEAT024, no-store và prediction hợp lệ."""
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        self.assertEqual(self.schema["x-contract-status"], "candidate")
        for case in self.fixture["success"]:
            with self.subTest(case=case["id"]):
                request, response = case["request"], case["response"]
                self.assertTrue(matches_schema(request["body"], self.defs["Request"], SCHEMA))
                self.assertEqual(response["headers"], {"Cache-Control": "no-store"})
                result = response["body"]
                self.assertTrue(matches_schema(result, self.defs["Result"], SCHEMA))
                self.assertEqual(result["evaluatedAt"], result["conditionTrace"]["evaluationAt"])
                if "draft" in request["body"]:
                    self.assertEqual(request["headers"]["If-Match"], f'"{result["source"]["revision"]}"')
                else:
                    self.assertEqual(request["body"]["versionId"], result["source"]["versionId"])
                if result["conditionTrace"]["rootTruth"] == "UNKNOWN":
                    self.assertEqual(result["conditionTrace"]["nodes"][-1]["reasonCode"], "CLOCK_UNSYNCED")
                    self.assertEqual(result["actionTimeline"], [])
                self.assertEqual(case["expect"], dict(domainWrites=0, auditWrites=0, outboxWrites=0, dispatchCalls=0))

    def test_input_xors_caps_and_untrusted_fields(self):
        """Từ chối nguồn trộn, loại clock/quality sai và mẫu vượt giới hạn."""
        draft = self.fixture["success"][0]["request"]["body"]
        live = self.fixture["success"][1]["request"]["body"]
        sample = draft["samples"][0]
        request_def = self.defs["Request"]
        for request in (dict(draft, versionId=live["versionId"]), dict(draft, liveSnapshot=True),
                        {"samples": []}, {"versionId": live["versionId"]}, dict(draft, workspaceId=sample["deviceId"]),
                        dict(draft, simulation=False), dict(draft, samples=[dict(sample, value={"number": 32})]),
                        dict(draft, samples=[dict(sample, timeBasis="SERVER")]),
                        dict(draft, samples=[dict(sample, observedAt=None)]),
                        dict(draft, samples=[sample] * 1001)):
            self.assertFalse(matches_schema(request, request_def, SCHEMA))
        self.assertTrue(matches_schema(dict(draft, samples=[sample] * 1000), request_def, SCHEMA))

    def test_prediction_shape_excludes_effects_and_raw_values(self):
        """Timeline dự báo không chấp nhận ID thật, kết quả vật lý hay raw sample."""
        result = self.fixture["success"][0]["response"]["body"]
        step = result["actionTimeline"][0]
        for body in (dict(result, simulation=False), dict(result, executionId="canary"),
                     dict(result, actionTimeline=[dict(step, commandId="canary")]),
                     dict(result, actionTimeline=[dict(step, predictedOutcome="SUCCEEDED")]),
                     dict(result, actionTimeline=[{k: v for k, v in step.items() if k != "waitUntil"}]),
                     dict(result, conditionTrace=dict(result["conditionTrace"], sampleValue=32))):
            self.assertFalse(matches_schema(body, self.defs["Result"], SCHEMA))

    def test_denial_and_budget_vectors_remain_effect_free(self):
        """Cố định policy vectors, không suy rằng HTTP đã được kiểm."""
        outcomes = {case["id"]: case["expected"] for case in self.fixture["policyCases"]}
        for case in ("NON-OWNER-ADMIN", "FOREIGN-RULE", "FOREIGN-VERSION", "REVOKED-OWNER", "UNAUTHORIZED-BINDING"):
            self.assertEqual((outcomes[case]["status"], outcomes[case]["code"]), (404, "RULE_NOT_FOUND"))
        for case, status in (("MISSING-IF-MATCH", 428), ("STALE-IF-MATCH", 412), ("OVER-BODY", 413),
                             ("OVER-COUNT", 422), ("TYPE-MISMATCH", 422), ("BUDGET-EXCEEDED", 503)):
            self.assertEqual(outcomes[case]["status"], status)
        self.assertEqual(outcomes["BUDGET-EXCEEDED"]["details"], {"reason": "SIMULATION_BUDGET_EXCEEDED"})
        self.assertTrue(all(not row["traceVisible"] and row["cacheControl"] == "no-store" for row in outcomes.values()))
        self.assertTrue(all(all(row[key] == 0 for key in ("domainWrites", "auditWrites", "outboxWrites", "dispatchCalls"))
                            for row in outcomes.values()))

    def test_proposed_hash_pins_one_canonical_byte_vector(self):
        """Kiểm byte và digest cho vector dùng array, chuỗi ASCII và giá trị tagged decimal."""
        vector = self.fixture["inputHashVector"]
        self.assertEqual(vector["status"], "proposed")
        canonical = json.dumps(vector["normalized"], separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.assertEqual(canonical, vector["canonicalUtf8"].encode("utf-8"))
        self.assertEqual(hashlib.sha256(canonical).hexdigest(), vector["sha256"])

    def test_live_hash_binds_latest_marker_and_exact_origin(self):
        """Kiểm digest của snapshot LIVE kể cả provenance khi payload mới nhất là NULL."""
        vector = self.fixture["liveInputHashVector"]
        normalized = vector["normalized"]
        canonical = json.dumps(normalized, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.assertEqual(canonical, vector["canonicalUtf8"].encode("utf-8"))
        self.assertEqual(hashlib.sha256(canonical).hexdigest(), vector["sha256"])
        # Chỉ đổi marker mới nhất; bản ghi eligible cũ và payload đang dùng vẫn như trước.
        updated = json.loads(canonical)
        updated[6][1][0][3] = "7"
        changed = json.dumps(updated, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.assertEqual(hashlib.sha256(changed).hexdigest(), vector["changedMarkerSequenceSha256"])
        self.assertNotEqual(hashlib.sha256(changed).hexdigest(), vector["sha256"])
