"""Kiểm tra hợp đồng audit và invalidation nội bộ của FEAT023."""

from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = CONTRACTS_ROOT / "schemas/rule/draft-write-effects.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures/rule/draft-write-effects.v1.json"


class RuleDraftWriteEffectsTests(unittest.TestCase):
    """Khóa audit typed, frame tối thiểu và vector quyền trước khi chạy tích hợp."""

    @classmethod
    def setUpClass(cls):
        """Nạp schema và fixture synthetic cho audit, outbox và WS."""
        cls.schema = load_json(SCHEMA_PATH)
        cls.defs = cls.schema["$defs"]
        cls.fixture = load_json(FIXTURE_PATH)
        cls.cases = {case["id"]: case for case in cls.fixture["cases"]}

    def test_one_occurrence_per_commit_uses_aggregate_revision(self):
        """Đối chiếu correlation riêng và khóa workspace/Rule/revision sau mỗi save."""
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        self.assertEqual(self.fixture["fixtureKind"], "synthetic-contract-example")
        for case in self.fixture["committed"]:
            with self.subTest(case=case["id"]):
                audit, outbox, frame = (case[key] for key in ("audit", "outbox", "frame"))
                for value in (audit, outbox, frame):
                    self.assertTrue(matches_schema(value, self.schema, SCHEMA_PATH))
                payload = outbox["payload"]
                self.assertEqual(payload, dict(frame, correlationId=audit["correlationId"]))
                self.assertEqual((audit["workspaceId"], audit["resourceId"], audit["occurredAt"]),
                                 (frame["workspaceId"], frame["resourceId"], frame["occurredAt"]))
                self.assertNotEqual(audit["auditEventId"], frame["eventId"])
                self.assertNotEqual(audit["correlationId"], frame["eventId"])
                self.assertEqual(frame["revision"], audit["redactedDiff"]["revision_after"])
                self.assertEqual(outbox["eventKey"], f"rule:{frame['resourceId']}:{frame['revision']}")
                self.assertEqual(case["expected"], {"auditRows": 1, "outboxRows": 1, "runtimeEffects": 0})

    def test_create_and_patch_audit_keep_redacted_diff_and_noop(self):
        """Chỉ ghi tên field hợp lệ và tăng hai revision ngay cả khi dữ liệu không đổi."""
        created, changed, noop = (case["audit"] for case in self.fixture["committed"])
        self.assertEqual(created["eventType"], "RULE_DRAFT_CREATED")
        self.assertEqual(created["redactedDiff"]["diff"], ["name", "trigger", "conditions", "actions", "policy"])
        self.assertIsNone(created["redactedDiff"]["revision_before"])
        self.assertIsNone(created["redactedDiff"]["draft_revision_before"])
        self.assertFalse(created["redactedDiff"]["noOp"])
        for audit in (changed, noop):
            detail = audit["redactedDiff"]
            self.assertEqual(audit["eventType"], "RULE_DRAFT_CHANGED")
            self.assertEqual(audit["eventType"], audit["reasonCode"])
            self.assertEqual(detail["revision_after"], detail["revision_before"] + 1)
            self.assertEqual(detail["draft_revision_after"], detail["draft_revision_before"] + 1)
            self.assertNotEqual(detail["revision_after"], detail["draft_revision_after"])
            self.assertEqual(detail["noOp"], not detail["diff"])
        self.assertEqual(changed["redactedDiff"]["diff"], ["name", "actions"])
        self.assertEqual(noop["redactedDiff"]["diff"], [])

    def test_wire_does_not_accept_private_or_dashboard_data(self):
        """Giữ audit và storage riêng khỏi frame công khai, kể cả khi Rule và Dashboard trùng UUID."""
        frame = self.fixture["committed"][0]["frame"]
        for field in ("correlationId", "ownerId", "bindings", "draft", "changedFields"):
            with self.subTest(field=field):
                self.assertFalse(matches_schema(dict(frame, **{field: "canary"}), self.defs["RuleFrame"], SCHEMA_PATH))
                self.assertFalse(matches_schema(
                    dict(frame, data=dict(frame["data"], **{field: "canary"})), self.defs["RuleFrame"], SCHEMA_PATH
                ))
        audit = self.fixture["committed"][1]["audit"]
        invalid_detail = dict(audit["redactedDiff"], diff=["actions", "deviceId"])
        self.assertFalse(matches_schema(invalid_detail, self.defs["AuditDiff"], SCHEMA_PATH))
        collision = self.cases["067-DASHBOARD-ID-COLLISION"]
        self.assertEqual(collision["given"]["dashboardId"], frame["resourceId"])
        self.assertEqual(collision["given"]["dashboardFrame"]["resourceId"], frame["resourceId"])
        self.assertEqual(collision["given"]["dashboardFrame"]["data"], {
            "resourceType": "DASHBOARD", "changeKind": "DELETED",
        })
        self.assertFalse(matches_schema(collision["given"]["dashboardFrame"], self.defs["RuleFrame"], SCHEMA_PATH))
        self.assertEqual(collision["expect"], {
            "deliverRuleFrame": False, "legacyReadFoundRule": False, "dashboardFramePreserved": True,
        })

    def test_owner_scope_revoke_and_rollback_vectors(self):
        """Đối chiếu kết quả không lộ tồn tại, reauthorize trước gửi và rollback nguyên tử."""
        denied = [
            self.cases[case_id]["expect"]
            for case_id in ("023-NON-OWNER-USER", "023-NON-OWNER-ADMIN", "023-FOREIGN-WORKSPACE")
        ]
        for expect in denied:
            self.assertEqual(expect, denied[0])
            self.assertEqual((expect["restStatus"], expect["restCode"]), (404, "RULE_NOT_FOUND"))
            self.assertEqual(expect["subscribeError"], "RESOURCE_NOT_FOUND")
            self.assertFalse(expect["registerAnyPair"] or expect["deliver"])
        owner_subscription = self.cases["067-OWNER-SUBSCRIBE"]
        self.assertTrue(owner_subscription["given"]["authorizationCurrent"])
        self.assertEqual(owner_subscription["expect"]["ackType"], "subscribe.ack")
        self.assertTrue(owner_subscription["expect"]["deliver"])
        self.assertEqual(self.cases["067-REVOKE-BEFORE-SEND"]["expect"], {"deliver": False, "closePolicyCode": 1008})
        self.assertEqual(self.cases["067-OLD-RULE-SUBSCRIBE"]["expect"]["subscribeError"], "INVALID_SUBSCRIPTION")
        stale = self.cases["RC-RULE-002-STALE"]
        self.assertEqual(stale["expect"]["details"], {"currentRevision": stale["given"]["currentRevision"]})
        self.assertEqual(self.cases["023-AUDIT-ROLLBACK"]["expect"]["restCode"], "AUDIT_UNAVAILABLE")
        binding = self.cases["RC-RULE-008-BINDING-REVOKED-BEFORE-SAVE"]["expect"]
        self.assertEqual((binding["restStatus"], binding["restCode"], binding["reason"]),
                         (422, "RULE_BINDING_INVALID", "BINDING_UNAVAILABLE"))
        for case_id in (
            "023-REVOKE-BEFORE-SAVE", "RC-RULE-002-STALE", "023-AUDIT-ROLLBACK", "023-OUTBOX-ROLLBACK",
            "RC-RULE-008-BINDING-REVOKED-BEFORE-SAVE",
        ):
            expect = self.cases[case_id]["expect"]
            self.assertEqual((expect["successAuditRows"], expect["outboxRows"], expect["runtimeEffects"]), (0, 0, 0))
