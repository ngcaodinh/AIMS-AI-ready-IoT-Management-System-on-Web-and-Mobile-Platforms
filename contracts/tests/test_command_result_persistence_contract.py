"""Kiểm hợp đồng lưu receipt và chiếu bằng chứng Command FEAT017/019."""

from datetime import datetime
import hashlib
import json
from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = CONTRACTS_ROOT / "schemas/command/result-persistence.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures/command/result-persistence.v1.json"


class CommandResultPersistenceTests(unittest.TestCase):
    """Đối chiếu shape nội bộ, identity hash, winner và cơ chế tách bằng chứng."""

    @classmethod
    def setUpClass(cls):
        """Nạp fixture synthetic và schema version 1 để kiểm các vector."""
        cls.schema = load_json(SCHEMA_PATH)
        cls.fixture = load_json(FIXTURE_PATH)
        cls.storage = cls.fixture["storage"]
        cls.cases = {case["id"]: case for case in cls.fixture["cases"]}

    def test_storage_rejects_invalid_classification_and_raw_payload(self):
        """Chỉ nhận typed result tương ứng với classification, không chứa dữ liệu broker."""
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        for sample in self.storage.values():
            self.assertTrue(matches_schema(sample, self.schema, SCHEMA_PATH))
        accepted, success = (self.storage[name] for name in ("acceptance", "timelySuccess"))
        candidates = (
            dict(accepted, classification="LATE_TERMINAL"),
            dict(accepted, result=dict(accepted["result"], reported={"fan": True})),
            dict(success, result=dict(success["result"], appliedAt=None)),
            dict(success, result=dict(success["result"], resultCode="RAW_ERROR")),
            dict(success, result=dict(success["result"], reported={})),
            dict(success, rawPacket="canary"),
            dict(self.storage["conflict"], result=success["result"]),
            dict(self.storage["manualObservation"], source="DEVICE_RESULT"),
        )
        for candidate in candidates:
            with self.subTest(candidate=candidate):
                self.assertFalse(matches_schema(candidate, self.schema, SCHEMA_PATH))
        # Helper dùng chung không kiểm maxProperties hoặc schema động của từng key.
        reported_rule = self.schema["$defs"]["Reported"]
        readback = success["result"]["reported"]
        self.assertEqual(reported_rule["maxProperties"], 1)
        self.assertLessEqual(len(readback), reported_rule["maxProperties"])
        self.assertGreater(len(dict(readback, relay=False)), reported_rule["maxProperties"])
        self.assertTrue(matches_schema(readback["fan"], reported_rule["additionalProperties"], SCHEMA_PATH))
        self.assertFalse(matches_schema(None, reported_rule["additionalProperties"], SCHEMA_PATH))
        self.assertEqual(self.storage["lateReceipt"]["result"], self.storage["lateEvidence"]["result"])

    def test_body_hash_covers_only_canonical_wire(self):
        """Kiểm hash theo canonical wire và zero write khi replay cùng logical phase."""
        fixture = self.fixture["digest"]
        wire = fixture["wire"]
        # Vector chỉ có chuỗi ASCII và bool, nên serialized bytes của stdlib khớp JCS ở đây.
        for candidate in (wire, dict(reversed(list(wire.items())))):
            canonical = json.dumps(candidate, sort_keys=True, separators=(",", ":")).encode("utf-8")
            self.assertEqual(hashlib.sha256(canonical).hexdigest(), fixture["bodyHash"])
        different_timestamp = dict(wire, appliedAt="2026-09-22T03:00:01.001Z")
        changed = json.dumps(different_timestamp, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self.assertNotEqual(hashlib.sha256(changed).hexdigest(), fixture["bodyHash"])
        self.assertTrue(set(fixture["verifiedStorageFactsExcluded"]).isdisjoint(wire))
        duplicate = self.cases["017-DUPLICATE-TERMINAL"]["expect"]
        self.assertEqual(duplicate, {"revisionDelta": 0, "receiptInserts": 0, "refreshReceivedAt": False})
        conflict = self.cases["017-CONFLICT-TERMINAL-KEYS"]
        self.assertNotEqual(conflict["given"]["storedPhysicalPhase"], conflict["given"]["incomingPhase"])
        self.assertEqual(conflict["expect"]["diagnostic"], self.storage["conflict"]["reason"])
        self.assertEqual((conflict["expect"]["receiptInserts"], conflict["expect"]["qualifiedEvidenceInserts"]), (0, 0))

    def test_terminal_can_arrive_before_puback_but_requires_trusted_attempt(self):
        """Giữ accepted pending, read-back thất bại riêng, và fail closed khi thiếu binding."""
        accepted = self.cases["017-ACCEPTED-PENDING"]["expect"]
        self.assertEqual((accepted["state"], accepted["outcome"]), ("ACCEPTED", "PENDING"))
        self.assertEqual(accepted["resultReceivedAt"], accepted["acceptedAt"])
        self.assertIsNone(accepted["reported"])
        terminal = self.cases["017-TERMINAL-BEFORE-PUBACK"]
        self.assertFalse(terminal["given"]["brokerPubackSeen"])
        self.assertTrue(terminal["given"]["durableAttempt"] and terminal["given"]["authCurrent"])
        self.assertEqual(terminal["expect"]["state"], "SUCCEEDED")
        failed = self.cases["017-FAILED-READBACK"]["expect"]
        self.assertEqual((failed["outcome"], failed["provenance"]), ("FAILED", "DEVICE_RESULT"))
        self.assertIsNone(failed["observedAt"])
        for case_id in ("017-MISSING-ATTEMPT", "017-STALE-BOOT"):
            self.assertEqual(self.cases[case_id]["expect"], {"mutatesCommand": False, "promotesPresence": False})

    def test_late_and_manual_paths_preserve_unknown_and_previous_ack(self):
        """Kiểm đúng điểm expiry, CAS đã thắng, replay ACK và slot Command khác."""
        at_expiry = self.cases["019-AT-EXPIRY"]
        self.assertEqual(at_expiry["given"]["receivedAt"], at_expiry["given"]["expiresAt"])
        race = self.cases["019-TIMEOUT-CAS-WON"]
        self.assertLess(datetime.fromisoformat(race["given"]["receivedAt"]),
                        datetime.fromisoformat(race["given"]["expiresAt"]))
        self.assertTrue(race["given"]["timeoutAlreadyWon"])
        for expected in (at_expiry["expect"], race["expect"]):
            self.assertEqual((expected["state"], expected["outcome"]), ("TIMED_OUT", "UNKNOWN"))
            self.assertEqual(expected["resolutionStatus"], "DEVICE_CONFIRMED_LATE")
            self.assertEqual(expected["lateEvidenceCount"], 1)
            self.assertIsNone(expected["reported"])
            self.assertIsNone(expected["resultReceivedAt"])
        self.assertEqual((at_expiry["expect"]["revisionDelta"], at_expiry["expect"]["completionEvents"]), (1, 1))
        self.assertEqual(race["expect"]["completionEvents"], 0)
        projection = self.fixture["typedLateProjection"]
        self.assertEqual(set(projection), {"id", "source", "state", "resultCode", "reported",
                                           "appliedAt", "receivedAt", "bodyHash"})
        self.assertEqual(projection["bodyHash"], self.fixture["digest"]["bodyHash"])
        self.assertEqual(projection["receivedAt"], at_expiry["given"]["receivedAt"])
        actor = self.storage["manualObservation"]["actorId"]
        self.assertEqual(race["expect"]["resolvedBy"], actor)
        self.assertIsNone(at_expiry["expect"]["resolvedBy"])
        manual = self.cases["019-MANUAL-ACK-NO-VALUE"]
        self.assertEqual(manual["expect"]["resolutionReason"], manual["given"]["reason"])
        self.assertIsNone(manual["expect"]["manualObservation"])
        self.assertEqual(manual["expect"]["dispatches"], 0)
        replay = self.cases["019-ACK-REPLAY"]
        self.assertEqual(replay["expect"]["revision"], replay["given"]["storedRevision"])
        self.assertEqual((replay["expect"]["revisionDelta"], replay["expect"]["outboxInserts"]), (0, 0))
        expected = self.cases["019-LATE-A-AFTER-NEW-B"]["expect"]
        self.assertEqual(expected, {"projectActuatorReadback": False, "releaseSlot": False, "resumeRule": False})
