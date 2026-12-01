"""Kiểm tra cleanup khi Docker trả kết quả launch trễ bằng mock không cần daemon."""

import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import run_presence_lifecycle as runner


CONTAINER_ID = "a" * 64


class LifecycleCleanupTest(unittest.TestCase):
    # Cô lập receipt và thay các tiến trình Docker bằng mock để kiểm đúng thứ tự cleanup.
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(tempfile, "tempdir", str(self.directory)))
        self.lab = runner.LifecycleLab()
        self.launch = Mock(stdin=io.BytesIO())
        self.popen = self.enterContext(patch.object(runner.subprocess, "Popen", return_value=self.launch))
        self.docker = self.enterContext(patch.object(runner.subprocess, "run"))
        self.enterContext(patch.object(runner, "Thread"))
        self.lab.expect_event = Mock(side_effect=KeyboardInterrupt)

    # Hủy trước broker ready. Chỉ xác minh vắng mặt sau khi attach đã kết thúc.
    def test_cancelled_attach_cannot_leave_a_late_container(self):
        events = []
        present = removed = False

        # Giả lập daemon chỉ nhận rm nếu container đã xuất hiện khi nhận lệnh.
        def command(args, **_options):
            nonlocal present, removed
            operation = args[1]
            events.append(operation)
            if operation == "create":
                present = True
                return subprocess.CompletedProcess(args, 0, CONTAINER_ID + "\n")
            if operation == "rm":
                if present:
                    self.assertEqual(args[-1], CONTAINER_ID)
                    present = False
                    removed = True
                return subprocess.CompletedProcess(args, int(not removed), "")
            self.assertEqual(operation, "ps")
            return subprocess.CompletedProcess(args, 0, CONTAINER_ID + "\n" if present else "")

        # Với docker run cũ, container có thể chỉ xuất hiện lúc đợi tiến trình kết thúc.
        def settle(timeout):
            nonlocal present
            events.append("settled")
            if not removed:
                present = True
            return 0

        self.docker.side_effect = command
        self.launch.wait.side_effect = settle

        with self.assertRaises(KeyboardInterrupt):
            self.lab.start()
        self.lab.close()

        self.assertFalse(present, "late container survived cleanup")
        self.assertEqual(events, ["create", "rm", "settled", "ps"])
        self.assertEqual(self.popen.call_args.args[0], ["docker", "start", "-ai", CONTAINER_ID])
        self.assertEqual(list(self.directory.iterdir()), [])

    # Create đã tạo container nhưng mất phản hồi. Tra ownership rồi xóa bằng ID đầy đủ.
    def test_interrupted_create_can_recover_owned_container(self):
        self.docker.side_effect = [
            KeyboardInterrupt(),
            subprocess.CompletedProcess([], 0, CONTAINER_ID + "\n"),
            subprocess.CompletedProcess([], 0, ""),
            subprocess.CompletedProcess([], 0, ""),
        ]
        with self.assertRaises(KeyboardInterrupt):
            self.lab.start()
        self.lab.close()

        calls = [call.args[0] for call in self.docker.call_args_list]
        self.assertEqual([args[1] for args in calls], ["create", "ps", "rm", "ps"])
        self.assertIn(f"name=^/{self.lab.name}$", calls[1])
        self.assertIn(f"label=aims.presence.run={self.lab.name}", calls[1])
        self.assertEqual(calls[2], ["docker", "rm", "-fv", CONTAINER_ID])
        self.assertIn(f"id={CONTAINER_ID}", calls[3])
        self.popen.assert_not_called()
        self.assertEqual(list(self.directory.iterdir()), [])

    # Timeout rồi query rỗng vẫn có thể còn create ở daemon. Giữ receipt và không xóa theo tên.
    def test_unacknowledged_create_retains_ownership_receipt(self):
        self.docker.side_effect = [
            subprocess.TimeoutExpired("docker create", runner.TIMEOUT),
            subprocess.CompletedProcess([], 0, ""),
        ]
        with self.assertRaises(subprocess.TimeoutExpired):
            self.lab.start()
        with self.assertRaisesRegex(RuntimeError, "cleanup unverified; receipt retained"):
            self.lab.close()

        calls = [call.args[0] for call in self.docker.call_args_list]
        self.assertEqual([args[1] for args in calls], ["create", "ps"])
        self.assertIn(f"label=aims.presence.run={self.lab.name}", calls[1])
        self.popen.assert_not_called()
        receipt, = self.directory.iterdir()
        metadata = json.loads(receipt.read_text(encoding="utf-8"))
        self.assertEqual(metadata["containerName"], self.lab.name)
        self.assertEqual(metadata["runLabel"], f"aims.presence.run={self.lab.name}")
        self.assertFalse(self.lab.admin_password in receipt.read_text(encoding="utf-8"))

    # Nếu daemon vẫn còn đúng ID sau rm và attach kết thúc, báo cleanup chưa xác minh.
    def test_owned_container_still_present_retains_receipt(self):
        self.docker.side_effect = [
            subprocess.CompletedProcess([], 0, CONTAINER_ID + "\n"),
            subprocess.CompletedProcess([], 1, ""),
            subprocess.CompletedProcess([], 0, CONTAINER_ID + "\n"),
        ]
        with self.assertRaises(KeyboardInterrupt):
            self.lab.start()
        with self.assertRaisesRegex(RuntimeError, "cleanup unverified; receipt retained"):
            self.lab.close()

        self.launch.wait.assert_called_once_with(timeout=runner.TIMEOUT)
        self.assertEqual(len(list(self.directory.iterdir())), 1)
