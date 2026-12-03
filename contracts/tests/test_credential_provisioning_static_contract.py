"""Kiểm tra fixture wire USB FEAT-TN-008 bằng OpenAPI và schema dùng chung."""

from datetime import datetime, timedelta
import re
import unittest
from uuid import UUID

try:
    from test_templates_devices_contract import (
        FIXTURE_PATH as LEGACY_FIXTURE_PATH, OPENAPI_PATH, SCHEMA_PATH,
        load_json, matches_schema, resolve_reference,
    )
except ModuleNotFoundError:
    from contracts.tests.test_templates_devices_contract import (
        FIXTURE_PATH as LEGACY_FIXTURE_PATH, OPENAPI_PATH, SCHEMA_PATH,
        load_json, matches_schema, resolve_reference,
    )


FIXTURE_PATH = LEGACY_FIXTURE_PATH.with_name("credential-provisioning.v1.json")


class CredentialProvisioningStaticContractTests(unittest.TestCase):
    """Đối chiếu ví dụ USB với wire hiện hành và quy tắc dự thảo đã review."""

    @classmethod
    def setUpClass(cls):
        """Nạp fixture tổng hợp và contract đang dùng để khóa phần wire dùng lại."""
        cls.fixture = load_json(FIXTURE_PATH)
        cls.openapi = load_json(OPENAPI_PATH)
        cls.defs = load_json(SCHEMA_PATH)["$defs"]
        cls.operations = {
            operation["operationId"]: operation
            for methods in cls.openapi["paths"].values()
            for operation in methods.values()
        }
        cls.legacy_fixture = load_json(LEGACY_FIXTURE_PATH)

    def assert_wire_response(self, operation_id, status, body):
        """
        Đối chiếu status, schema JSON, cache policy và mã lỗi với OpenAPI hiện hành.

        Input
        Param: operation_id — tên operation chứa contract cho response.
        Param: status — mã HTTP kỳ vọng của ví dụ tổng hợp.
        Param: body — payload JSON tổng hợp cần kiểm boundary.
        """
        operation = self.operations[operation_id]
        declared = operation["responses"][str(status)]
        self.assertEqual(declared["headers"]["Cache-Control"]["schema"]["const"], "no-store")
        schema = declared["content"]["application/json"]["schema"]
        self.assertTrue(matches_schema(body, schema, OPENAPI_PATH))
        if status >= 400:
            self.assertIn(body["error"]["code"], operation["x-error-codes"][str(status)])

    def test_confirmed_claim_and_same_key_replay_use_distinct_wire_shapes(self):
        """Khóa ví dụ claim đã consume, phản hồi replay chỉ metadata và deadline cố định."""
        self.assertEqual(self.fixture["contractVersion"], self.openapi["info"]["version"])
        self.assertEqual(self.fixture["contractStatus"], "DRAFT_G1")
        self.assertEqual(self.fixture["fixtureKind"], "synthetic-contract-example")
        claim = self.fixture["claim"]
        response = claim["response"]
        delivery = response["body"]
        self.assertEqual(response["status"], 200)
        self.assertEqual(response["headers"]["Cache-Control"], "no-store")
        self.assert_wire_response("claimDeviceCredential", response["status"], delivery)
        self.assertTrue(matches_schema(delivery, self.defs["CredentialDelivery"], SCHEMA_PATH))
        operation = delivery["operation"]
        credential = delivery["credential"]
        self.assertEqual(operation["deliveryMode"], "USB_ONE_TIME")
        self.assertEqual((operation["status"], operation["deliveryStatus"]), ("READY", "CLAIMED"))
        self.assertIs(operation["secretAvailable"], False)
        self.assertEqual(operation["operationId"], claim["operationId"])
        self.assertEqual(credential["deviceId"], operation["deviceId"])
        self.assertEqual(credential["expiresAt"], operation["escrowExpiresAt"])
        intent_at = datetime.fromisoformat(claim["intentAt"])
        claimed_at = datetime.fromisoformat(operation["claimedAt"])
        expires_at = datetime.fromisoformat(operation["escrowExpiresAt"])
        self.assertEqual(expires_at - intent_at, timedelta(minutes=10))
        self.assertLessEqual(intent_at, claimed_at)
        self.assertLess(claimed_at, expires_at)

        replay_response = claim["sameKeyReplay"]
        replay = replay_response["body"]
        self.assertEqual(replay_response["status"], 200)
        self.assertEqual(replay_response["headers"]["Cache-Control"], "no-store")
        self.assertEqual(replay["operation"], operation)
        # Poll và replay giữ bản ghi CLAIMED nhưng bỏ toàn bộ bundle khỏi projection.
        for operation_id in ("claimDeviceCredential", "createDeviceCredential", "getProvisioningOperation"):
            with self.subTest(operation=operation_id):
                self.assert_wire_response(operation_id, replay_response["status"], replay)
        metadata_schema = self.defs["ProvisioningStatus"]
        self.assertTrue(matches_schema(replay, metadata_schema, SCHEMA_PATH))
        self.assertFalse(matches_schema(dict(replay, credential=credential), metadata_schema, SCHEMA_PATH))
        for field in ("password", "secretCiphertext", "encryptionKeyReference", "verifierDigest"):
            with self.subTest(disallowed_metadata=field):
                leaked = dict(replay, operation=dict(operation, **{field: "invalid-fixture-field"}))
                self.assertFalse(matches_schema(leaked, metadata_schema, SCHEMA_PATH))

    def test_uncertain_create_or_claim_commit_returns_only_error(self):
        """Kh?a wire IT-CRED-010: create/claim ch?a r? commit th? kh?ng tr? bundle hay operation suy ?o?n."""
        uncertain = self.fixture["credentialCommitUncertain"]
        response = uncertain["response"]
        body = response["body"]
        self.assertEqual(response["status"], 503)
        self.assertEqual(response["headers"]["Cache-Control"], "no-store")
        self.assertEqual(uncertain["operations"], ["createDeviceCredential", "claimDeviceCredential"])
        for operation_id in uncertain["operations"]:
            with self.subTest(operation=operation_id):
                self.assert_wire_response(operation_id, response["status"], body)
        self.assertEqual(set(body), {"error"})
        self.assertEqual(body["error"]["code"], "SERVICE_UNAVAILABLE")
        self.assertEqual(body["error"]["details"], {})

    def test_known_claim_operation_reconciles_to_metadata_after_confirmed_commit(self):
        """Ch? d?ng GET theo operation ID ?? bi?t; n?u ?? CLAIMED th? kh?ng ph?t l?i secret."""
        uncertain = self.fixture["credentialCommitUncertain"]
        claim = self.fixture["claim"]
        receipt = claim["sameKeyReplay"]
        metadata = receipt["body"]
        self.assert_wire_response("getProvisioningOperation", receipt["status"], metadata)
        self.assertEqual(uncertain["knownClaimOperationId"], metadata["operation"]["operationId"])
        self.assertEqual(set(metadata), {"kind", "operation"})
        self.assertEqual(metadata["kind"], "STATUS")
        # Nh?nh GET ?? x?c nh?n CLAIMED ch? ph?c h?i metadata, kh?ng ph?t l?i secret.
        self.assertEqual(metadata["operation"]["deliveryStatus"], "CLAIMED")
        self.assertIs(metadata["operation"]["secretAvailable"], False)

    def test_generation_bindings_and_legacy_wire_compatibility(self):
        """Kiểm alias theo generation, reconnect cùng boot và wire legacy có mapping hợp lệ."""
        identity = self.fixture["identity"]
        bundle = self.fixture["claim"]["response"]["body"]["credential"]
        old_binding, new_binding = identity["generations"]
        self.assertEqual(identity["deviceId"], bundle["deviceId"])
        self.assertEqual(new_binding["generation"], old_binding["generation"] + 1)
        for key in ("credentialId", "username", "clientId"):
            self.assertEqual(bundle[key], new_binding[key])
            self.assertNotEqual(old_binding[key], new_binding[key])
        for binding in identity["generations"]:
            self.assertEqual(str(UUID(binding["credentialId"])), binding["credentialId"])
            self.assertEqual(binding["username"], binding["credentialId"])
            self.assertIsNotNone(re.fullmatch("[A-Za-z0-9]{22}", binding["clientId"]))
            self.assertNotIn(binding["clientId"], (identity["deviceId"], binding["credentialId"]))
        previous, next_session = identity["sameBootReconnect"]
        for key in ("bootId", "generation", "clientId"):
            self.assertEqual(previous[key], next_session[key])
        self.assertEqual(next_session["generation"], new_binding["generation"])
        self.assertEqual(next_session["clientId"], new_binding["clientId"])
        self.assertNotEqual(previous["connectionId"], next_session["connectionId"])

        legacy_profile = self.legacy_fixture["mqttAclProfile"]
        self.assertEqual(legacy_profile["clientId"], identity["deviceId"])
        legacy_bundle = dict(bundle, clientId=legacy_profile["clientId"])
        self.assertTrue(matches_schema(legacy_bundle, self.defs["CredentialBundle"], SCHEMA_PATH))
        with self.assertRaises(ValueError):
            UUID(identity["unresolvedLegacyIdentifier"])
        # Alias lịch sử chưa resolve không thể đi vào trường UUID của bundle.
        self.assertFalse(matches_schema(
            dict(bundle, credentialId=identity["unresolvedLegacyIdentifier"]),
            self.defs["CredentialBundle"],
            SCHEMA_PATH,
        ))

    def test_empty_mutation_body_and_denial_examples_match_openapi(self):
        """Kiểm ví dụ body bị từ chối, ưu tiên lỗi scope và ranh giới hết hạn."""
        for operation_id in ("createDeviceCredential", "claimDeviceCredential"):
            with self.subTest(operation=operation_id):
                operation = self.operations[operation_id]
                self.assertNotIn("requestBody", operation)
                self.assertIn({"$ref": "#/components/parameters/IdempotencyKey"}, operation["parameters"])
        key_path, key_parameter = resolve_reference(
            OPENAPI_PATH, "#/components/parameters/IdempotencyKey"
        )
        self.assertIs(key_parameter["required"], True)
        for length, valid in ((15, False), (16, True), (128, True), (129, False)):
            with self.subTest(key_length=length):
                self.assertEqual(matches_schema("x" * length, key_parameter["schema"], key_path), valid)

        # Hai lỗi trong mỗi ví dụ đều phải thuộc wire, nhưng lựa chọn ưu tiên chỉ là dữ liệu đặc tả.
        for case in self.fixture["denials"]:
            with self.subTest(case=case["id"]):
                self.assert_wire_response(case["operationId"], case["status"], case["body"])
                self.assertEqual(case["body"]["error"]["details"], {})
                if "precedenceOver" in case:
                    deferred = case["precedenceOver"]
                    declared = self.operations[case["operationId"]]["x-error-codes"]
                    self.assertIn(deferred["code"], declared[str(deferred["status"])])
                    self.assertNotEqual(case["status"], deferred["status"])
                if "requestBody" in case:
                    self.assertEqual(case["requestBody"], {})
                    self.assertEqual(case["status"], 422)

        expiry = self.fixture["expiry"]
        self.assertIsNone(expiry["claimedAt"])
        self.assertEqual(datetime.fromisoformat(expiry["observedAt"]), datetime.fromisoformat(expiry["expiresAt"]))
        self.assertEqual((expiry["status"], expiry["body"]["error"]["code"]), (410, "CREDENTIAL_ESCROW_EXPIRED"))
        self.assert_wire_response("claimDeviceCredential", expiry["status"], expiry["body"])
