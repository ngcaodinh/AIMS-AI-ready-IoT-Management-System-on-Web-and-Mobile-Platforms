"""Kiểm tra hợp đồng nội bộ FEAT033-A và vector hủy automation theo epoch."""

from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = CONTRACTS_ROOT / "schemas/rule/manual-override-outbox.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures/rule/manual-override-outbox.v1.json"
ACTION_SCHEMA_PATH = CONTRACTS_ROOT / "schemas/rule/action-runtime.v1.json"


class ManualOverrideOutboxContractTests(unittest.TestCase):
    """Khóa shape và ngữ nghĩa kỳ vọng của outbox; các race DB thuộc test tích hợp."""

    @classmethod
    def setUpClass(cls):
        """Nạp schema outbox, schema action dùng chung và các vector độc lập."""
        cls.schema = load_json(SCHEMA_PATH)
        cls.fixture = load_json(FIXTURE_PATH)
        cls.event = cls.fixture["event"]
        cls.cases = {case["id"]: case for case in cls.fixture["cases"]}
        cls.action_result = load_json(ACTION_SCHEMA_PATH)["$defs"]["ActionResult"]

    def test_envelope_and_key_bind_to_winning_command(self):
        """Đối chiếu discriminator, consumer, workspace và khóa chống trùng."""
        event = self.event
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        self.assertEqual(self.fixture["fixtureKind"], "synthetic-contract-example")
        self.assertTrue(matches_schema(event, self.schema, SCHEMA_PATH))
        self.assertEqual(event["eventType"], "ACTUATOR_MANUAL_EPOCH_ADVANCED")
        self.assertEqual(event["consumerCode"], "AUTOMATION_MANUAL_OVERRIDE")
        self.assertEqual(event["eventKey"], f"{event['eventType']}:{event['payload']['commandId']}")
        self.assertEqual(event["payload"]["actuatorKey"], "fan")

    def test_invalid_envelopes_fail_schema_validation(self):
        """Từ chối phiên bản, consumer, định danh và giá trị epoch không chuẩn."""
        event = self.event
        payload = event["payload"]
        candidates = (
            dict(event, workspaceId=None),
            dict(event, eventType="command.updated"),
            dict(event, eventKey=event["eventKey"] + "\n"),
            dict(event, payloadSchemaVersion=2),
            dict(event, consumerCode="REALTIME_WORKSPACE_CLOSE"),
            dict(event, payload=dict(payload, workspaceId=event["workspaceId"])),
            dict(event, payload=dict(payload, actuatorKey="")),
            dict(event, payload=dict(payload, manualEpoch="07")),
            dict(event, payload=dict(payload, manualEpoch=7)),
            dict(event, payload=dict(payload, manualEpoch="0")),
            dict(event, payload=dict(payload, manualEpoch="9223372036854775808")),
        )
        for candidate in candidates:
            with self.subTest(candidate=candidate):
                self.assertFalse(matches_schema(candidate, self.schema, SCHEMA_PATH))
        self.assertTrue(matches_schema(
            dict(event, payload=dict(payload, manualEpoch="9223372036854775807")), self.schema, SCHEMA_PATH
        ))

    def test_admission_winner_preserves_state_revision_and_http_precedence(self):
        """Đối chiếu slot automation trước/sau final claim và replay được phép."""
        pending = self.cases["RC-PRIO-001-MANUAL-WINS"]
        self.assertEqual(pending["given"]["oldCommandState"], "ADMITTED")
        self.assertFalse(pending["given"]["finalClaimWon"])
        self.assertEqual(pending["expect"]["oldCommand"], {
            "state": "CANCELLED", "outcome": "FAILED", "revisionIncrement": 1,
        })
        self.assertFalse(pending["expect"]["oldAutomationCanDispatch"])
        integration = self.cases["033-INTEGRATION-WINS"]
        for case in (pending, integration):
            expected = case["expect"]
            self.assertEqual(expected["httpStatus"], 202)
            self.assertEqual(expected["epoch"], self.event["payload"]["manualEpoch"])
            self.assertEqual(int(expected["epoch"]), int(case["given"]["initialEpoch"]) + 1)
            self.assertEqual((expected["epochIncrement"], expected["outboxInserts"]), (1, 1))
        expected_errors = {
            "033-MANUAL-VS-DISPATCHING": "DEVICE_BUSY",
            "033-UNSYNCED-NO-NEW-INTENT": "CLOCK_UNSYNCED",
            "RC-PRIO-004-OFFLINE-BEFORE-BUSY": "DEVICE_OFFLINE",
        }
        for case_id, error in expected_errors.items():
            case = self.cases[case_id]
            self.assertEqual((case["expect"]["httpStatus"], case["expect"]["error"]), (409, error))
        replay = self.cases["RC-PRIO-004-REPLAY-WHEN-BUSY"]
        self.assertTrue(replay["given"]["authorized"] and replay["given"]["actuatorBusy"])
        self.assertEqual(replay["expect"]["httpStatus"], 202)
        self.assertEqual(replay["expect"]["commandId"], self.event["payload"]["commandId"])
        for case_id in (*expected_errors, replay["id"]):
            case = self.cases[case_id]
            expected = case["expect"]
            self.assertEqual(expected["epoch"], case["given"]["initialEpoch"])
            self.assertEqual((expected["epochIncrement"], expected["outboxInserts"]), (0, 0))

    def test_consumer_vectors_require_exact_scope_and_monotonic_cutoff(self):
        """Kiểm ranh giới epoch khi crash, ghi lịch sử, replay và giao đảo thứ tự."""
        applied = self.cases["RC-PRIO-002-CRASH-THEN-CONSUME"]
        cutoff = int(self.event["payload"]["manualEpoch"])
        self.assertLess(int(applied["given"]["action"]["expectedEpoch"]), cutoff)
        self.assertLessEqual(cutoff, int(applied["given"]["currentEpoch"]))
        self.assertFalse(applied["given"]["action"]["hasJob"])
        self.assertEqual((applied["expect"]["jobsCreated"], applied["expect"]["historyWrites"]), (0, 1))
        self.assertEqual(applied["expect"]["actionState"], "CANCELLED")
        self.assertTrue(matches_schema(applied["expect"]["result"], self.action_result, ACTION_SCHEMA_PATH))
        self.assertEqual(applied["expect"]["result"]["reason"], applied["expect"]["reason"])
        for case_id, key in (("RC-PRIO-005-OTHER-TARGET", "actuatorKey"), ("033-OTHER-WORKSPACE", "workspaceId")):
            other = self.cases[case_id]
            self.assertNotEqual(other["given"]["target"][key], applied["given"]["target"][key])
            self.assertFalse(other["expect"]["cancelledByEvent"])
            self.assertEqual(other["expect"]["historyWrites"], 0)
        unordered = self.cases["033-OUT-OF-ORDER-CUTOFF"]
        self.assertEqual(unordered["given"]["action"]["expectedEpoch"], unordered["given"]["deliveryEpoch"])
        self.assertFalse(unordered["expect"]["cancelledByEvent"])
        self.assertFalse(self.cases["033-EVENT-AHEAD-OF-AUTHORITY"]["expect"]["completeReceipt"])
        self.assertFalse(self.cases["033-STALE-LEASE"]["expect"]["completeReceipt"])
        repeated = self.cases["033-OUTBOX-REDELIVERY"]["expect"]
        self.assertEqual(repeated, {"sameEventKey": True, "historyWrites": 0, "policyTransitions": 0})
