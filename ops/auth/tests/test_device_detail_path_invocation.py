"""Selection guard for the opt-in device-detail path integration target."""

import json
import sys
import unittest
from pathlib import Path


AUTH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_DIR))

from run_integrated_lab import (
    _device_detail_path_smoke_selected,
    _device_detail_path_smoke_succeeded,
    _device_detail_path_test_payload,
)


class DeviceDetailPathInvocationTests(unittest.TestCase):
    def test_smoke_accepts_normal_and_interleaved_libtest_output(self):
        """Chấp nhận marker cuối dù libtest chèn output giữa tên test và kết quả ok."""
        stages = (
            b"DEVICE_DETAIL_PATH_STAGE_TEST_STARTED\n"
            b"DEVICE_DETAIL_PATH_STAGE_INPUT_READY\n"
            b"DEVICE_DETAIL_PATH_STAGE_DB_CONNECTING\n"
            b"DEVICE_DETAIL_PATH_STAGE_POOL_CONNECTED\n"
            b"DEVICE_DETAIL_PATH_STAGE_DATABASE_READY\n"
            b"DEVICE_DETAIL_PATH_STAGE_SESSION_READY\n"
            b"DEVICE_DETAIL_PATH_STAGE_AUTH_PRECEDENCE\n"
            b"DEVICE_DETAIL_PATH_STAGE_SCOPE_PRECEDENCE\n"
            b"DEVICE_DETAIL_PATH_STAGE_MALFORMED_PATH\n"
            b"DEVICE_DETAIL_PATH_STAGE_VALID_PINNED_READ\n"
        )
        normal = (
            b"test device_detail_path ...\n"
            + stages
            + b"test device_detail_path ... ok\n"
        )
        interleaved = (
            b"test device_detail_path ... DEVICE_DETAIL_PATH_STAGE_TEST_STARTED\n"
            b"DEVICE_DETAIL_PATH_STAGE_INPUT_READY\n"
            b"libtest progress output\n"
            + stages[len(b"DEVICE_DETAIL_PATH_STAGE_TEST_STARTED\n"):]
            + b"test device_detail_path ... ok\n"
        )

        self.assertTrue(_device_detail_path_smoke_succeeded(0, normal))
        self.assertTrue(_device_detail_path_smoke_succeeded(0, interleaved))

    def test_smoke_rejects_missing_wrong_final_stage_and_nonzero_exit(self):
        """Từ chối thiếu stage cuối, stage sai sau stage hợp lệ và tiến trình lỗi."""
        missing = b"DEVICE_DETAIL_PATH_STAGE_MALFORMED_PATH\n"
        wrong_final = (
            b"DEVICE_DETAIL_PATH_STAGE_VALID_PINNED_READ\n"
            b"DEVICE_DETAIL_PATH_STAGE_MALFORMED_PATH\n"
        )
        failed_after_final = b"DEVICE_DETAIL_PATH_STAGE_VALID_PINNED_READ\n"

        self.assertFalse(_device_detail_path_smoke_succeeded(0, missing))
        self.assertFalse(_device_detail_path_smoke_succeeded(0, wrong_final))
        self.assertFalse(_device_detail_path_smoke_succeeded(1, failed_after_final))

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
