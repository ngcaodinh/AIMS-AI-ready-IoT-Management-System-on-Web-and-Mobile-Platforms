"""Kiểm ledger canonical trước khi fixture Command cấp quyền và seed dữ liệu."""

import re
import sys
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "ops/database"))
import run_command_dispatch_fixture as fixture


class CommandDispatchFixtureTests(unittest.TestCase):
    """Chỉ chấp nhận đủ version và checksum từ bundle canonical đang bàn giao."""

    def setUp(self):
        """Lấy ledger thực tế mà bundle sẽ ghi, độc lập với cách runner tính kỳ vọng."""
        bundle = (ROOT / "backend/migrations/platform.sql").read_text(encoding="utf-8")
        self.rows = sorted(
            f"{version}|{checksum}"
            for version, checksum in re.findall(
                r"(?m)^\\set migration_version (\S+)\n\\set migration_checksum ([0-9a-f]{64})$",
                bundle,
            )
        )
        self.assertTrue(self.rows)

    def test_accepts_complete_canonical_ledger(self):
        """Xác nhận mọi migration và checksum của bundle hiện hành được chấp nhận."""
        with patch.object(fixture, "sql", return_value="\n".join(self.rows)):
            self.assertEqual(fixture.verify_canonical_migration_ledger(), len(self.rows))

    def test_rejects_ledger_drift_even_if_row_count_matches(self):
        """Từ chối version thiếu, thừa, bị thay thế hoặc giữ version nhưng sai checksum."""
        version, checksum = self.rows[0].split("|")
        altered_checksum = ("0" if checksum[0] != "0" else "1") + checksum[1:]
        cases = {
            "missing": self.rows[1:],
            "extra": self.rows + [f"platform-9999-fixture|{checksum}"],
            "wrong version": self.rows[1:] + [f"platform-9999-fixture|{checksum}"],
            "wrong checksum": [f"{version}|{altered_checksum}"] + self.rows[1:],
        }
        for name, rows in cases.items():
            with self.subTest(case=name), patch.object(fixture, "sql", return_value="\n".join(sorted(rows))):
                with self.assertRaisesRegex(RuntimeError, "Canonical migration ledger mismatch"):
                    fixture.verify_canonical_migration_ledger()
