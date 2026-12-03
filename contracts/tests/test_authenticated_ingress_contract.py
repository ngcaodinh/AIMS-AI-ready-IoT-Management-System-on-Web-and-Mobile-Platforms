"""Kiểm tra schema ingress 008/009 và các vector synthetic được đóng băng."""

from pathlib import Path
import unittest

try:
    from test_templates_devices_contract import load_json, matches_schema
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import load_json, matches_schema


CONTRACTS_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = CONTRACTS_ROOT / "schemas/device/authenticated-ingress.v1.json"
FIXTURE_PATH = CONTRACTS_ROOT / "fixtures/messaging/authenticated-ingress.v1.json"


class AuthenticatedIngressContractTests(unittest.TestCase):
    """Khóa wire nội bộ, thứ tự commit/ACK và điều kiện cắt phiên ở cấp hợp đồng."""

    @classmethod
    def setUpClass(cls):
        """Nạp schema và fixture v1 để dùng chung cho các kiểm tra."""
        cls.schema = load_json(SCHEMA_PATH)
        cls.fixture = load_json(FIXTURE_PATH)

    def test_journal_shapes_and_current_authority_are_independent(self):
        """Kiểm tra OPEN/INGRESS/CLOSE và authority mới khi cursor vẫn ở OPEN cũ."""
        self.assertEqual(self.schema["x-contract-version"], self.fixture["contractVersion"])
        replay = self.fixture["replay"]
        opened, ingress, closed, replacement = replay["journal"]
        for message in (*replay["journal"], replay["currentAuthority"], replay["revokeReceipt"]):
            with self.subTest(kind=message["type"]):
                self.assertTrue(matches_schema(message, self.schema, SCHEMA_PATH))
        self.assertEqual([row["type"] for row in replay["journal"]], ["OPEN", "INGRESS", "CLOSE", "OPEN"])
        self.assertEqual(replay["consumedPrefix"], opened["recordKey"]["sequence"])
        self.assertEqual([int(row["recordKey"]["sequence"]) for row in replay["journal"]], [10, 11, 12, 13])
        self.assertEqual(opened["binding"], ingress["binding"])
        self.assertEqual(ingress["binding"], closed["binding"])
        self.assertEqual(replacement["binding"], replay["currentAuthority"]["binding"])
        self.assertNotEqual(ingress["binding"]["connectionId"], replacement["binding"]["connectionId"])
        self.assertEqual(ingress["binding"]["credentialGeneration"], replacement["binding"]["credentialGeneration"])
        self.assertEqual(replay["revokeReceipt"]["fenceRevision"], closed["fenceRevision"])
        self.assertEqual(ingress["topic"], f"iot/v1/devices/{ingress['binding']['deviceId']}/heartbeat")

    def test_malformed_ingress_cannot_be_a_v1_record(self):
        """Từ chối transport sai profile và trường binding thiếu hoặc do payload tự khai."""
        ingress = self.fixture["replay"]["journal"][1]
        invalid = (
            dict(ingress, schemaVersion=2),
            dict(ingress, qos=0),
            dict(ingress, retain=True),
            dict(ingress, payloadBase64="invalid?"),
            dict(ingress, receivedAt="2026-12-03T00:00:00+07:00"),
            dict(ingress, brokerUsername="injected"),
            dict(ingress, binding=dict(ingress["binding"], credentialGeneration=1)),
            dict(ingress, binding=dict(ingress["binding"], credentialId="legacy-unresolved")),
            dict(ingress, recordKey=dict(ingress["recordKey"], sequence="011")),
        )
        for candidate in invalid:
            with self.subTest(candidate=candidate):
                self.assertFalse(matches_schema(candidate, self.schema, SCHEMA_PATH))

    def test_replay_ack_distinguishes_rejection_uncertainty_and_duplicate(self):
        """Giữ decision theo record key và không ACK khi authority chưa xác minh được."""
        replay = self.fixture["replay"]
        record_key = replay["journal"][1]["recordKey"]
        admitted, stale, unavailable, duplicate = (case["expect"] for case in replay["cases"])
        for result in (admitted, stale, duplicate):
            ack = result["ack"]
            self.assertTrue(matches_schema(ack, self.schema, SCHEMA_PATH))
            self.assertEqual(ack["recordKey"], record_key)
            self.assertEqual(ack["cursor"], record_key["sequence"])
        self.assertEqual((admitted["ack"]["decision"], admitted["effects"]), ("ADMITTED", 1))
        self.assertEqual((stale["ack"]["decision"], stale["effects"]), ("REJECTED", 0))
        self.assertEqual(unavailable, {"ack": None, "effects": 0})
        self.assertEqual(duplicate, {"ack": admitted["ack"], "effects": 0})

    def test_transport_and_provisioning_vectors_keep_fail_closed_outcomes(self):
        """Khóa kết quả dự kiến cho lỗi append, claim và rotate trước khi chạy PoC thật."""
        append = {case["given"]: case["expect"] for case in self.fixture["append"]}
        self.assertEqual(append["COMMITTED"], {
            "callback": "SUCCESS", "puback": True, "mayAckConsumerBeforeEffects": False,
        })
        for state in ("FAILED", "UNKNOWN"):
            self.assertEqual(
                (append[state]["callback"], append[state]["puback"], append[state]["close"]),
                ("UNKNOWN", False, True),
            )
        self.assertTrue(append["UNKNOWN"]["reconcileAppendId"])
        one_time, ttl, role_loss, uncertain = (case["expect"] for case in self.fixture["custody"])
        self.assertEqual(one_time, {"disclosures": 1, "replay": "STATUS"})
        self.assertEqual((ttl["status"], ttl["disclosures"], role_loss["disclosures"]), (410, 0, 0))
        self.assertEqual(uncertain, {"disclosures": 0, "status": 503, "reconcile": "STATUS"})
        before, after = (case["expect"] for case in self.fixture["cutover"])
        self.assertFalse(before["replacementEnabled"])
        self.assertEqual(after, {"replacementEnabled": True, "admitBeforeFreshOpen": False})
        invalid, valid = (case["expect"] for case in self.fixture["presence"])
        self.assertEqual(invalid, {"lastSeenAdvanced": False, "transitions": 0})
        self.assertEqual(valid, {"lastSeenAdvanced": True, "transitions": 1})
