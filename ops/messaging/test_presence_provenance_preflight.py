"""Kiểm tra điều kiện image runtime của lab mà không cần Docker daemon."""

import json
import subprocess
import unittest
from unittest.mock import patch

import run_presence_provenance as runner


INSPECT = ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", runner.IMAGE]


class RuntimeImagePreflightTest(unittest.TestCase):
    # Image thiếu hoặc metadata sai phải dừng trước build, receipt và Docker create.
    def test_unverified_image_stops_before_acquiring_resources(self):
        cases = {
            "missing": subprocess.CalledProcessError(1, INSPECT, stderr=b"private docker diagnostic"),
            "mismatch": subprocess.CompletedProcess(INSPECT, 0, json.dumps([
                "eclipse-mosquitto@sha256:" + "0" * 64,
                runner.IMAGE.replace("eclipse-mosquitto", "different-repo"),
            ]).encode()),
            "malformed": subprocess.CompletedProcess(INSPECT, 0, b"private docker diagnostic"),
            "timeout": subprocess.TimeoutExpired(INSPECT, runner.TIMEOUT, stderr=b"private docker diagnostic"),
        }
        for name, result in cases.items():
            with (
                self.subTest(case=name),
                patch.object(runner.subprocess, "run") as docker,
                patch.object(runner.tempfile, "TemporaryDirectory",
                             side_effect=AssertionError("build directory acquired")) as directory,
                patch.object(runner.tempfile, "NamedTemporaryFile",
                             side_effect=AssertionError("ownership receipt acquired")) as receipt,
            ):
                if isinstance(result, Exception):
                    docker.side_effect = result
                else:
                    docker.return_value = result

                with self.assertRaises(SystemExit) as failure:
                    runner.run_provenance()

                self.assertEqual(str(failure.exception),
                                 "Pinned broker image unavailable or unverified in Docker runtime store.\n"
                                 f"Pre-pull it explicitly: docker pull {runner.IMAGE}")
                docker.assert_called_once_with(INSPECT, capture_output=True, check=True, timeout=runner.TIMEOUT)
                directory.assert_not_called()
                receipt.assert_not_called()

    # Chấp nhận cả hai cách Docker biểu diễn đúng repo và immutable digest của image pin.
    def test_verified_image_accepts_exact_repo_digest(self):
        for digest in (runner.IMAGE, f"docker.io/library/{runner.IMAGE}"):
            with self.subTest(digest=digest), patch.object(runner.subprocess, "run") as docker:
                docker.return_value = subprocess.CompletedProcess(INSPECT, 0, json.dumps([digest]).encode())
                runner.verify_runtime_image()
                docker.assert_called_once_with(INSPECT, capture_output=True, check=True, timeout=runner.TIMEOUT)
