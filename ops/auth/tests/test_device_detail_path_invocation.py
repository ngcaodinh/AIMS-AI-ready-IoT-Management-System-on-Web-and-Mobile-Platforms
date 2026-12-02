"""Selection guard for the opt-in device-detail path integration target."""

import json
import sys
import unittest
from pathlib import Path


AUTH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_DIR))

from run_integrated_lab import (
    _device_detail_path_smoke_selected,
    _device_detail_path_test_payload,
)


class DeviceDetailPathInvocationTests(unittest.TestCase):
    def test_target_runs_only_for_explicit_device_acceptance(self):
        self.assertFalse(_device_detail_path_smoke_selected(None))
        self.assertFalse(_device_detail_path_smoke_selected("template"))
        self.assertTrue(_device_detail_path_smoke_selected("device"))

    def test_run_owned_database_password_is_in_stdin_payload(self):
        database_password = "a" * 64
        config = {
            "databasePort": 55432,
            "databasePassword": database_password,
            "signingKey": list(range(32)),
            "runId": "00000000-0000-4000-8000-000000000001",
            "fixturePassword": "Aa1" + "0" * 32,
        }
        fixture = {
            "adminEmail": "fixture@example.invalid",
            "workspaceId": "00000000-0000-4000-8000-000000000002",
            "pollDeviceId": "00000000-0000-4000-8000-000000000003",
            "templateVersionId": "00000000-0000-4000-8000-000000000004",
        }

        payload = json.loads(_device_detail_path_test_payload(config, fixture))

        self.assertEqual(payload["databasePassword"], database_password)
        self.assertEqual(payload["deviceId"], fixture["pollDeviceId"])
        self.assertEqual(payload["templateVersionId"], fixture["templateVersionId"])
        self.assertEqual(set(payload), {
            "databasePort", "databasePassword", "signingKey", "runId", "adminEmail",
            "fixturePassword", "workspaceId", "deviceId", "templateVersionId",
        })


if __name__ == "__main__":
    unittest.main()
