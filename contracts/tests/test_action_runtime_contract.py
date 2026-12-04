"""Kiểm hợp đồng G1 của 028-A, 031-A và 034-A bằng schema và vector chính thức."""

from datetime import datetime, timedelta
import hashlib
import json
from pathlib import Path
import unittest
from uuid import UUID

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = CONTRACTS_ROOT / "schemas/rule/action-runtime.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures/rule/action-runtime.v1.json"


class ActionRuntimeContractTests(unittest.TestCase):
    """Đối chiếu wire nội bộ, phân loại nghiệp vụ và thời điểm trong fixture."""

    @classmethod
    def setUpClass(cls):
        """Nạp schema và fixture một lần cho toàn bộ suite."""
        cls.schema = load_json(SCHEMA_PATH)
        cls.defs = cls.schema["$defs"]
        cls.fixture = load_json(FIXTURE_PATH)

    def test_action_identity_and_wait_survive_retry_and_restart(self):
        """Tính lại khóa từ definition bất biến và xác nhận WAIT vẫn dùng mốc gốc."""
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        execution = self.fixture["execution"]
        actions = execution["actions"]
        self.assertEqual(execution["admissionStatuses"], ["READY", "BLOCKED", "BLOCKED"])
        self.assertEqual([action["index"] for action in actions], [0, 1, 2])
        self.assertEqual(len({action["actionId"] for action in actions}), len(actions))
        for action in actions:
            self.assertTrue(matches_schema(action, self.schema, SCHEMA_PATH))
            # Các definition mẫu chỉ có primitive trong miền biểu diễn giống nhau của Python và JCS.
            definition_bytes = json.dumps(
                action["definition"], ensure_ascii=False, sort_keys=True, separators=(",", ":")
            ).encode("utf-8")
            binding = UUID(action["ruleVersionId"]).bytes + UUID(action["executionId"]).bytes
            preimage = b"aims/action/v1\x00" + binding + bytes([action["index"]])
            expected_key = hashlib.sha256(preimage + hashlib.sha256(definition_bytes).digest()).hexdigest()
            self.assertEqual(action["stableActionId"], expected_key)
        self.assertEqual(len({action["stableActionId"] for action in actions}), len(actions))
        job = execution["waitJob"]
        wait = execution["waitCase"]
        self.assertTrue(matches_schema(job, self.schema, SCHEMA_PATH))
        self.assertEqual(job["actionId"], actions[1]["actionId"])
        self.assertEqual(job["stableActionId"], actions[1]["stableActionId"])
        due = datetime.fromisoformat(job["dueAt"])
        entered = datetime.fromisoformat(wait["given"]["enteredAt"])
        self.assertEqual(due - entered, timedelta(seconds=actions[1]["definition"]["seconds"]))
        self.assertLess(datetime.fromisoformat(wait["given"]["restartAt"]), due)
        self.assertEqual(job["dueAt"], wait["expect"]["dueAt"])
        self.assertEqual(job["dueAt"], wait["expect"]["terminal"]["recordedAt"])
        deadline = datetime.fromisoformat(execution["deadline"])
        self.assertEqual(deadline - datetime.fromisoformat(execution["startAt"]), timedelta(seconds=900))
        self.assertEqual(actions[2]["target"]["expectedManualEpoch"], actions[0]["target"]["expectedManualEpoch"])

    def test_terminal_state_and_classification_cannot_be_substituted(self):
        """Từ chối nhầm enum Command, group, phase hoặc scope ở wire action."""
        completed, waiting, blocked = self.fixture["execution"]["actions"]
        cases = (
            dict(completed, status="UNKNOWN"),
            dict(completed, result=None),
            dict(waiting, result=completed["result"]),
            dict(blocked, status="FAILED_GUARD"),
            dict(blocked, stableActionId=blocked["stableActionId"] + "\n"),
        )
        for action in cases:
            with self.subTest(status=action["status"], result=action["result"]):
                self.assertFalse(matches_schema(action, self.schema, SCHEMA_PATH))
        raw_policy = self.fixture["invalidPolicy"][0]
        self.assertEqual(raw_policy["id"], "RC-FAIL-005")
        for field, definition in (("onFailure", "OnFailure"), ("priority", "Priority")):
            self.assertIn(field, raw_policy["expect"]["invalidFields"])
            self.assertFalse(matches_schema(raw_policy["given"][field], self.defs[definition], SCHEMA_PATH))
        roles = self.fixture["guard"][3]["expect"]
        known, cancelled = (roles[name]["result"] for name in ("newOfflineAttempt", "pendingInvalidated"))
        self.assertFalse(matches_schema(dict(known, phase=cancelled["phase"]), self.defs["ActionResult"], SCHEMA_PATH))
        self.assertFalse(matches_schema(dict(cancelled, scope="EXECUTION"), self.defs["ActionResult"], SCHEMA_PATH))

    def test_final_gate_guards_and_notify_are_independent_of_delivery(self):
        """Giữ đủ bốn vector AUTHRUN cho revoke, uncertainty, inbox và kiểm lại quyền."""
        cases = self.fixture["guard"]
        self.assertEqual([case["id"] for case in cases], [f"RC-AUTHRUN-{number:03d}" for number in range(1, 5)])
        prior, after, notify, changed = (case["expect"] for case in cases)
        valid_guards = [prior["guard"], notify["guard"], *changed.values()]
        for guard in valid_guards:
            self.assertTrue(matches_schema(guard, self.defs["GuardDecision"], SCHEMA_PATH))
        for gate in (prior["gate"], after["gate"]):
            self.assertTrue(matches_schema(gate, self.schema, SCHEMA_PATH))
            self.assertEqual(gate["commandId"], after["commandId"])
            self.assertEqual(gate["stableActionId"], self.fixture["execution"]["actions"][2]["stableActionId"])
        self.assertEqual(prior["gate"]["decision"], "DENIED")
        self.assertEqual(prior["gate"]["result"], prior["guard"]["result"])
        self.assertEqual(after["gate"]["decision"], "CLAIMED")
        self.assertFalse(matches_schema(dict(after["gate"], leaseEpoch=0), self.schema, SCHEMA_PATH))
        self.assertEqual(prior["mqttPublishes"], 0)
        self.assertEqual(prior["guard"]["result"]["scope"], "EXECUTION")
        self.assertEqual(after["commandId"], cases[1]["given"]["commandId"])
        self.assertFalse(after["newCommand"])
        self.assertFalse(after["physicalCancellation"])
        self.assertEqual(after["resultAtExpiry"]["group"], "UNKNOWN")
        self.assertTrue(notify["inboxCommitted"] and notify["pushSuppressed"])
        self.assertEqual(notify["result"]["phase"], "INBOX_COMMIT")
        self.assertEqual(changed["stillAuthorized"]["authzVersion"], cases[3]["given"]["currentAuthzVersion"])
        self.assertEqual(changed["targetScopeLost"]["result"]["scope"], "EXECUTION")
        self.assertEqual(changed["newOfflineAttempt"]["result"]["group"], "FAILED_KNOWN")
        self.assertEqual(changed["pendingInvalidated"]["result"]["group"], "CANCELLED_GUARD")

    def test_policy_precedence_and_late_result_vectors(self):
        """Đối chiếu action causal, status cuối và thời điểm late với ma trận STOP/CONTINUE."""
        expected_statuses = {
            "RC-FAIL-001": "PARTIAL",
            "RC-FAIL-002": "CANCELLED",
            "RC-FAIL-003": "CANCELLED",
            "RC-FAIL-004": "NEEDS_ATTENTION",
            "RC-FAIL-006": "CANCELLED",
            "KNOWN-STOP": "FAILED",
            "KNOWN-CONTINUE-NO-SUCCESS": "FAILED",
            "KNOWN-CONTINUE-PARTIAL": "PARTIAL",
            "EXECUTION-DEADLINE": "CANCELLED",
            "ALL-SUCCEEDED": "SUCCEEDED",
        }
        cases = {item["id"]: item for item in self.fixture["failure"]}
        self.assertEqual(set(cases), set(expected_statuses))
        for case_id, status in expected_statuses.items():
            case = cases[case_id]
            with self.subTest(case=case_id):
                summary = case["expect"]
                self.assertTrue(matches_schema(summary, self.schema, SCHEMA_PATH))
                self.assertEqual((summary["policy"], summary["status"]), (case["given"]["onFailure"], status))
                for result in case["given"]["results"]:
                    self.assertTrue(matches_schema(result, self.defs["ActionResult"], SCHEMA_PATH))
                index = summary["terminalActionIndex"]
                if index is not None:
                    self.assertEqual(summary["terminalReason"], case["given"]["results"][index]["reason"])
                else:
                    self.assertIsNone(summary["terminalReason"])
        self.assertEqual(cases["RC-FAIL-001"]["given"]["independentActionGuard"], "ALLOW")
        self.assertEqual(cases["RC-FAIL-002"]["given"]["results"][1]["reason"], "CANCELLED_POLICY_STOP")
        self.assertIn("NOTIFY", cases["RC-FAIL-003"]["given"]["remainingKinds"])
        self.assertEqual(cases["RC-FAIL-006"]["given"]["quotaReleases"], 1)
        late = cases["RC-FAIL-004"]["given"]["command"]
        expires = datetime.fromisoformat(late["expiresAt"])
        self.assertTrue(all(datetime.fromisoformat(value) >= expires for value in late["receivedAt"]))
        self.assertEqual((late["expectedState"], late["expectedOutcome"]), ("TIMED_OUT", "UNKNOWN"))
        self.assertEqual((late["lateResolution"], late["successorsReady"]), ("DEVICE_CONFIRMED_LATE", 0))

    def test_priority_handoff_keeps_target_and_dispatched_intent_boundaries(self):
        """Kiểm epoch cũ, manual gặp DISPATCHING và hai actuator sau WAIT."""
        cases = {case["id"]: case for case in self.fixture["priorityHandoff"]}
        pending = cases["RC-PRIO-002"]
        self.assertLess(pending["given"]["expectedManualEpoch"], pending["given"]["currentManualEpoch"])
        self.assertFalse(pending["expect"]["automaticFinalClaim"])
        waiting = cases["RC-PRIO-003"]["expect"]
        self.assertEqual((waiting["actionStatus"], waiting["result"]["group"]), ("NEEDS_ATTENTION", "UNKNOWN"))
        race = cases["033-MANUAL-VS-DISPATCHING"]
        self.assertEqual(race["expect"], {"httpStatus": 409, "reason": "DEVICE_BUSY", "manualEpoch": 6})
        self.assertEqual(race["expect"]["manualEpoch"], race["given"]["currentManualEpoch"])
        target = cases["RC-PRIO-005"]
        self.assertNotEqual(target["given"]["affected"]["stream"], target["given"]["independent"]["stream"])
        self.assertEqual(target["expect"]["affectedResult"]["scope"], "TARGET")
        self.assertTrue(target["expect"]["independentRequiresFreshGuard"])
