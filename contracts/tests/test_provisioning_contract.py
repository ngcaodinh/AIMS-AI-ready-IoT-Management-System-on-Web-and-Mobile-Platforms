"""Kiểm tính nhất quán trạng thái cấp credential trong fixture G1 tổng hợp."""

import json
import unittest
from pathlib import Path


FIXTURE_PATH = (
    Path(__file__).resolve().parents[1]
    / "fixtures"
    / "api"
    / "templates-devices.v1.json"
)


class ProvisioningContractTests(unittest.TestCase):
    def test_secret_availability_matches_credential_delivery_state(self):
        """Giữ secretAvailable false nếu operation chưa READY, đã claim hoặc hết hạn."""
        fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        credential_operations = [
            case
            for case in fixture["scenarios"]
            if case.get("operationId")
            in {"createDeviceCredential", "getProvisioningOperation"}
            and case.get("response", {}).get("status") in {200, 201, 202}
            and case["response"].get("body", {}).get("operation", {}).get("kind")
            == "CREDENTIAL"
        ]

        self.assertTrue(credential_operations)
        observed_delivery_statuses = set()
        for case in credential_operations:
            operation = case["response"]["body"]["operation"]
            expected_available = (
                operation["status"] == "READY"
                and operation["deliveryStatus"] == "AVAILABLE"
                and operation["claimedAt"] is None
            )
            self.assertIs(operation["secretAvailable"], expected_available, case["id"])
            observed_delivery_statuses.add(operation["deliveryStatus"])

        self.assertTrue(
            {"PENDING", "AVAILABLE", "CLAIMED", "EXPIRED"}.issubset(
                observed_delivery_statuses
            )
        )


if __name__ == "__main__":
    unittest.main()
