"""Kiểm tra giao thức riêng và cleanup browser bằng process giả lập."""

import contextlib
import errno
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import run_integrated_lab as integrated
import run_local as launcher


BROWSER_EVENT = b'{"event":"BROWSER_STARTED","browserPid":43211}\n'
PICKER_RESULT = (
    b'{"event":"RESULT","outcome":"PICKER_READY","loginStatus":200,"meStatus":200,'
    b'"workspacesStatus":200,"pickerMs":125,"browserPid":43211,"cleanup":"VERIFIED"}\n'
)
CLEANUP_UNCERTAIN_RESULT = (
    b'{"event":"RESULT","outcome":"PICKER_CLEANUP_UNVERIFIED","loginStatus":200,'
    b'"meStatus":200,"workspacesStatus":200,"pickerMs":125,"browserPid":43211,'
    b'"cleanup":"UNCERTAIN"}\n'
)


class PickerProcessStub:
    """Process giả lập giữ frame trong RAM và mô phỏng child thoát hoặc timeout."""

    def __init__(self, output, timeout=False):
        """Khởi tạo output của helper giả lập.

        Input
        Param: output — stdout giao thức tổng hợp.
        Param: timeout — mô phỏng child chưa thoát để kiểm tra dừng có deadline.
        """
        self.pid = 43210
        self.returncode = None if timeout else 0
        self.output = output
        self.timeout = timeout
        self.frame = None
        self.waited = False

    def communicate(self, input=None, timeout=None):
        """Ghi nhận stdin và trả output giả lập mà không mở child thật.

        Input
        Param: input — bytes launcher gửi qua stdin riêng.
        Param: timeout — deadline do runner đặt.
        Output: stdout giao thức giả lập và stderr rỗng.
        Errors: TimeoutExpired nếu child giả lập được cấu hình timeout.
        """
        if input is not None:
            self.frame = input
            self.deadline = timeout
        if self.timeout and self.returncode is None:
            raise subprocess.TimeoutExpired('node', timeout)
        return self.output, b''

    def poll(self):
        """Trả exit code giả lập cho child do runner sở hữu."""
        return self.returncode

    def wait(self, timeout=None):
        """Xác nhận bước dừng dự phòng đã chờ child kết thúc.

        Input
        Param: timeout — thời hạn chờ do caller đặt.
        Output: exit code giả lập của child.
        """
        self.waited = True
        if self.returncode is None:
            self.returncode = 1
        return self.returncode


class SocketProbeStub:
    """Mô phỏng bind loopback và cleanup mà không mở socket thật."""

    def __init__(self, bind_error=None, close_error=None, option_error=None):
        """Lưu lỗi giả lập cho setsockopt, bind và close.

        Input
        Param: bind_error — OSError tùy chọn khi port đã bound hoặc không khả dụng.
        Param: close_error — OSError tùy chọn khi đóng socket giả lập.
        Param: option_error — OSError tùy chọn khi đặt SO_EXCLUSIVEADDRUSE.
        """
        self.bind_error = bind_error
        self.close_error = close_error
        self.option_error = option_error
        self.address = None
        self.options = []

    def setsockopt(self, level, option, value):
        """Ghi nhận tùy chọn độc quyền trước bind hoặc ném lỗi giả lập.

        Input
        Param: level, option, value — bộ ba được runner đặt trên socket.
        Errors: OSError tổng hợp nếu ca kiểm thử đặt option thất bại.
        """
        self.options.append((level, option, value))
        if self.option_error is not None:
            raise self.option_error

    def bind(self, address):
        """Ghi nhận địa chỉ bind hoặc ném lỗi giả lập.

        Input
        Param: address — địa chỉ loopback và port do runner yêu cầu.
        Errors: OSError tổng hợp nếu ca kiểm thử giữ port hoặc bind không khả dụng.
        """
        self.address = address
        if self.bind_error is not None:
            raise self.bind_error

    def close(self):
        """Kết thúc socket giả lập và giữ lỗi cleanup fail-closed nếu có."""
        if self.close_error is not None:
            raise self.close_error


class PickerPortSocketTests(unittest.TestCase):
    """Xác minh bind độc quyền loopback trên port Windows tự cấp phát."""

    def _bind_owned_endpoint(self, port, error_stage):
        """Thử bind port test và chỉ chấp nhận lỗi có marker an toàn.

        Param: port — port ephemeral thuộc socket test hiện tại.
        Param: error_stage — marker cố định nếu exclusive rebind không thành công.
        Output: None nếu bind độc quyền thành công.
        Errors: RuntimeError có family, port và errno nếu bind không thành công.
        """
        integrated._bind_picker_port(
            port, socket.AF_INET, '127.0.0.1', error_stage, error_stage,
        )

    @unittest.skipUnless(os.name == 'nt', 'Kiểm tra socket thật chỉ dành cho Windows QA.')
    def test_ephemeral_listener_is_reported_occupied(self):
        """Listener tự sở hữu trên port ephemeral được nhận diện là đang mở."""
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            listener.setsockopt(
                socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1
            )
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            port = listener.getsockname()[1]
            with self.assertRaisesRegex(
                    RuntimeError,
                    rf'^INTEGRATED_LAB_PICKER_PORT_OCCUPIED:family=AF_INET,port={port},errno=10048$'):
                integrated._bind_picker_port(
                    port, socket.AF_INET, '127.0.0.1',
                    'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
                    'INTEGRATED_LAB_PICKER_PORT_UNKNOWN',
                )
        finally:
            listener.close()

    @unittest.skipUnless(os.name == 'nt', 'Kiểm tra socket thật chỉ dành cho Windows QA.')
    def test_exclusive_nonlistener_and_free_ephemeral_endpoint(self):
        """Exclusive bind phát hiện reservation và chấp nhận port free ephemeral."""
        reservation = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            reservation.setsockopt(
                socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1
            )
            reservation.bind(('127.0.0.1', 0))
            reserved_port = reservation.getsockname()[1]
            with self.assertRaisesRegex(
                    RuntimeError,
                    rf'^INTEGRATED_LAB_PICKER_PORT_OCCUPIED:family=AF_INET,port={reserved_port},errno=10048$'):
                self._bind_owned_endpoint(
                    reserved_port, 'INTEGRATED_LAB_PICKER_PORT_OCCUPIED'
                )
            cleanup_marker = 'INTEGRATED_LAB_PICKER_API_PORT_CLEANUP_UNVERIFIED'
            with self.assertRaisesRegex(
                    RuntimeError,
                    rf'^{cleanup_marker}:family=AF_INET,port={reserved_port},errno=10048$'):
                self._bind_owned_endpoint(reserved_port, cleanup_marker)
        finally:
            reservation.close()

        self.assertIsNone(self._bind_owned_endpoint(
            reserved_port, 'INTEGRATED_LAB_RELEASED_PORT'
        ))

        free = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            free.bind(('127.0.0.1', 0))
            free_port = free.getsockname()[1]
        finally:
            free.close()
        self.assertIsNone(self._bind_owned_endpoint(free_port, 'INTEGRATED_LAB_FREE_PORT'))

    @unittest.skipUnless(
        os.name == 'nt' and socket.has_ipv6,
        'Kiểm tra IPv6 loopback chỉ chạy trên Windows có IPv6.',
    )
    def test_ipv6_ephemeral_listener_and_free_endpoint(self):
        """Vite IPv6 loopback dùng cùng exclusive bind trên port tự cấp phát."""
        listener = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        try:
            listener.setsockopt(
                socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1
            )
            listener.bind(('::1', 0))
            listener.listen(1)
            port = listener.getsockname()[1]
            with self.assertRaisesRegex(
                    RuntimeError,
                    rf'^INTEGRATED_LAB_PICKER_PORT_OCCUPIED:family=AF_INET6,port={port},errno=10048$'):
                integrated._bind_picker_port(
                    port, socket.AF_INET6, '::1',
                    'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
                    'INTEGRATED_LAB_PICKER_PORT_PREFLIGHT',
                )
        finally:
            listener.close()

        free = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        try:
            free.bind(('::1', 0))
            free_port = free.getsockname()[1]
        finally:
            free.close()
        self.assertIsNone(integrated._bind_picker_port(
            free_port, socket.AF_INET6, '::1',
            'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
            'INTEGRATED_LAB_PICKER_PORT_PREFLIGHT',
        ))

    @unittest.skipUnless(os.name == 'nt', 'Kiểm tra socket thật chỉ dành cho Windows QA.')
    def test_immediate_post_traffic_active_close_is_rebound_or_fails_closed(self):
        """Đóng active side sau payload rồi rebind hoặc giữ cleanup fail-closed."""
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        client = None
        accepted = None
        try:
            listener.setsockopt(
                socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1
            )
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            port = listener.getsockname()[1]
            client = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            client.settimeout(1)
            client.connect(('127.0.0.1', port))
            accepted, _ = listener.accept()
            payload = b'int0508-loopback'
            accepted.sendall(payload)
            accepted.close()
            accepted = None
            received = bytearray()
            while len(received) < len(payload):
                chunk = client.recv(len(payload) - len(received))
                if not chunk:
                    break
                received.extend(chunk)
            self.assertEqual(bytes(received), payload)
            self.assertEqual(client.recv(1), b'')
        finally:
            if accepted is not None:
                accepted.close()
            if client is not None:
                client.close()
            listener.close()

        cleanup_marker = 'INTEGRATED_LAB_PICKER_TEST_CLEANUP_UNVERIFIED'
        try:
            self._bind_owned_endpoint(port, cleanup_marker)
            result = 'REBOUND'
        except RuntimeError as error:
            self.assertRegex(
                str(error),
                rf'^{cleanup_marker}:family=AF_INET,port={port},errno=-?\d+$',
            )
            result = 'FAIL_CLOSED'
        self.assertIn(result, ('REBOUND', 'FAIL_CLOSED'))


class PickerSmokeProtocolTests(unittest.TestCase):
    """Giao thức chỉ nhận PID event và kết quả allowlist có cleanup xác minh."""

    def _workbench_output(self, outcome='WORKBENCH_READY', cleanup='VERIFIED', **overrides):
        """Tạo JSON kết quả Workbench tổng hợp cho parser test, không mở child thật."""
        stages = {
            'templateProbeStatus': 200,
            'deviceProbeStatus': 200,
            'templatesTabVisible': True,
            'devicesTabVisible': True,
            'draftPostStatus': 201,
            'draftReadbackStatus': 200,
            'typedDefaultMatch': True,
            'versionHistoryStatus': 200,
            'versionDetailStatus': 200,
            'snapshotIntegrityVerified': True,
            'publishedPinVisible': True,
            'activeOwnerLoaded': True,
            'pinnedVersionLoaded': True,
            'registrationStatus': 201,
            'registrationPinMatches': True,
            'registrationOwnerMatches': True,
            'registrationStatesMatch': True,
            'pollStatus': 200,
            'pollPending': True,
            'pollSecretFieldsAbsent': True,
            'issueDisabled': True,
            'claimUnavailable': True,
            'issueCallCount': 0,
            'claimCallCount': 0,
            'nextSetupControlsVisible': True,
            'switchedToUser': True,
            'userTabsAbsent': True,
            'workspaceDataAbsent': True,
        }
        result = {
            'event': 'RESULT',
            'outcome': outcome,
            'loginStatus': 200,
            'meStatus': 200,
            'workspacesStatus': 200,
            'pickerMs': 2727,
            'browserPid': 43211,
            'cleanup': cleanup,
            'mode': 'workbench',
            'workbenchMs': 12000,
            'stages': stages,
            'failedStage': None if outcome == 'WORKBENCH_READY' else 'DRAFT_CREATE',
        }
        result.update(overrides)
        return BROWSER_EVENT + json.dumps(result, separators=(',', ':')).encode('utf-8') + b'\n'

    def _windows_socket_namespace(self, factory, has_ipv6=True):
        """Tạo namespace WinSock giả lập không cung cấp errno trong socket module.

        Param: factory — factory giả lập cho socket do runner tạo.
        Param: has_ipv6 — cờ hỗ trợ IPv6 được dùng để kiểm tra family Vite.
        Output: namespace có API bind tối thiểu và SO_EXCLUSIVEADDRUSE.
        """
        return SimpleNamespace(
            AF_INET=socket.AF_INET,
            AF_INET6=socket.AF_INET6,
            SOCK_STREAM=socket.SOCK_STREAM,
            SOL_SOCKET=socket.SOL_SOCKET,
            SO_EXCLUSIVEADDRUSE=getattr(socket, 'SO_EXCLUSIVEADDRUSE', 0x4),
            has_ipv6=has_ipv6,
            socket=factory,
        )

    def test_picker_parser_requires_valid_event_and_bounded_result(self):
        """Parser chỉ nhận status và PID từ event đúng schema."""
        parsed = integrated._parse_picker_output(BROWSER_EVENT + PICKER_RESULT)
        self.assertEqual(parsed['browserPid'], 43211)
        self.assertTrue(parsed['cleanupVerified'])
        self.assertEqual(parsed['result']['outcome'], 'PICKER_READY')
        self.assertEqual(parsed['result']['pickerMs'], 125)
        invalid = (
            b'{"event":"BROWSER_STARTED","browserPid":43211}\n',
            BROWSER_EVENT + PICKER_RESULT.replace(b'"cleanup":"VERIFIED"', b'"cleanup":"UNCERTAIN"'),
            BROWSER_EVENT + PICKER_RESULT.replace(b'"browserPid":43211', b'"browserPid":43212'),
            BROWSER_EVENT + PICKER_RESULT[:-1] + b',"password":"redacted"}\n',
            BROWSER_EVENT + b'x' * integrated.PICKER_MAX_OUTPUT_BYTES,
        )
        for output in invalid:
            with self.subTest(output='invalid-picker-protocol'):
                parsed = integrated._parse_picker_output(output)
                self.assertFalse(parsed['cleanupVerified'])
                self.assertIsNone(parsed['result'])
        self.assertEqual(integrated._parse_picker_output(BROWSER_EVENT)['browserPid'], 43211)

    def test_workbench_parser_requires_all_positive_stages_and_fixed_output_fields(self):
        """Parser chấp nhận matrix đầy đủ, nhưng từ chối identity hoặc stage bị sửa."""
        output = self._workbench_output()
        parsed = integrated._parse_picker_output(output, 'workbench')
        self.assertTrue(parsed['cleanupVerified'])
        self.assertEqual(parsed['result']['stages']['draftPostStatus'], 201)
        self.assertTrue(parsed['result']['stages']['snapshotIntegrityVerified'])
        self.assertEqual(parsed['result']['loginStatus'], 200)
        self.assertEqual(parsed['result']['meStatus'], 200)
        self.assertEqual(parsed['result']['workspacesStatus'], 200)
        self.assertLessEqual(len(output), integrated.PICKER_MAX_OUTPUT_BYTES)

        invalid = []
        with_identity = json.loads(output.splitlines()[1])
        with_identity['email'] = 'synthetic@example.invalid'
        invalid.append(BROWSER_EVENT + json.dumps(with_identity).encode('utf-8') + b'\n')
        missing_stage = json.loads(output.splitlines()[1])
        del missing_stage['stages']['pollSecretFieldsAbsent']
        invalid.append(BROWSER_EVENT + json.dumps(missing_stage).encode('utf-8') + b'\n')
        failed_pass = json.loads(output.splitlines()[1])
        failed_pass['stages']['pollPending'] = False
        invalid.append(BROWSER_EVENT + json.dumps(failed_pass).encode('utf-8') + b'\n')
        missing_claim = json.loads(output.splitlines()[1])
        del missing_claim['stages']['claimUnavailable']
        invalid.append(BROWSER_EVENT + json.dumps(missing_claim).encode('utf-8') + b'\n')
        claim_available = json.loads(output.splitlines()[1])
        claim_available['stages']['claimUnavailable'] = False
        invalid.append(BROWSER_EVENT + json.dumps(claim_available).encode('utf-8') + b'\n')
        issue_attempt = json.loads(output.splitlines()[1])
        issue_attempt['stages']['issueCallCount'] = 1
        invalid.append(BROWSER_EVENT + json.dumps(issue_attempt).encode('utf-8') + b'\n')
        claim_attempt = json.loads(output.splitlines()[1])
        claim_attempt['stages']['claimCallCount'] = 1
        invalid.append(BROWSER_EVENT + json.dumps(claim_attempt).encode('utf-8') + b'\n')
        for candidate in invalid:
            with self.subTest(output='invalid-workbench-protocol'):
                rejected = integrated._parse_picker_output(candidate, 'workbench')
                self.assertFalse(rejected['cleanupVerified'])
                self.assertIsNone(rejected['result'])

    def test_credentials_stay_in_stdin_and_owned_temp_is_removed_after_verified_exit(self):
        """Launcher giữ password trong stdin và xóa temp sau khi cleanup được xác minh."""
        run_id = uuid4()
        email = f'integrated-{run_id}-0@example.invalid'
        password = 'Aa1' + 'b' * 32
        process = PickerProcessStub(BROWSER_EVENT + PICKER_RESULT)
        custody = {'pickerCleanupSafe': True}
        with tempfile.TemporaryDirectory() as temp_root, \
                patch.object(integrated.tempfile, 'gettempdir', return_value=temp_root), \
                patch.object(integrated.subprocess, 'Popen', return_value=process) as popen, \
                patch.object(integrated, 'ensure_picker_web_port_closed'), \
                contextlib.redirect_stdout(io.StringIO()):
            result = integrated.run_picker_smoke(
                run_id, email, password, custody, str(Path('node.exe').resolve())
            )

        arguments = popen.call_args.args[0]
        environment = popen.call_args.kwargs['env']
        self.assertTrue(Path(arguments[0]).is_absolute())
        self.assertEqual(
            set(environment), {'SystemRoot', 'TEMP', 'TMP', 'NODE_ENV', 'HOMEDRIVE'}
        )
        self.assertEqual(environment['SystemRoot'], r'C:\Windows')
        self.assertEqual(environment['HOMEDRIVE'], 'C:')
        self.assertEqual(environment['TEMP'], environment['TMP'])
        if password in repr(arguments) or password in repr(environment):
            self.fail('fixture password reached process arguments or environment')
        frame = json.loads(process.frame.decode('utf-8'))
        self.assertEqual(environment['TEMP'], frame['runDirectory'])
        if frame.get('password') != password or frame.get('email') != email:
            self.fail('private stdin frame did not bind the synthetic account')
        self.assertIn('runDirectory', frame)
        self.assertNotIn('profileDirectory', frame)
        self.assertEqual(process.deadline, integrated.PICKER_CHILD_TIMEOUT_SECONDS)
        self.assertEqual(result['workspacesStatus'], 200)
        self.assertEqual(custody['pickerBrowserPid'], 43211)
        self.assertTrue(custody['pickerCleanupSafe'])
        self.assertIsNone(custody['pickerRunDirectory'])
        self.assertFalse((Path(temp_root) / f'aims-auth-picker-{run_id}').exists())

    def test_workbench_frame_is_private_and_reports_only_sanitized_stages(self):
        """WorkBench dùng fixture run-bound trong stdin và chỉ công bố stage đã lọc."""
        run_id = uuid4()
        password = 'Aa1' + 'e' * 32
        workspace_a, workspace_b = uuid4(), uuid4()
        template_id, version_id, poll_device_id, operation_id, owner_id = (
            uuid4() for _ in range(5)
        )
        refs = {
            'workspaceAId': str(workspace_a),
            'workspaceBId': str(workspace_b),
            'templateId': str(template_id),
            'templateVersionId': str(version_id),
            'pollDeviceId': str(poll_device_id),
            'pollDeviceSerial': 'INT0508-POLL-' + run_id.hex[:16],
            'pollOperationId': str(operation_id),
            'ownerUserId': str(owner_id),
            'registrationSerial': 'INT0508-WB-' + run_id.hex[:16],
        }
        process = PickerProcessStub(self._workbench_output())
        custody = {'pickerCleanupSafe': True}
        captured = io.StringIO()
        with tempfile.TemporaryDirectory() as temp_root, \
                patch.object(integrated.tempfile, 'gettempdir', return_value=temp_root), \
                patch.object(integrated.subprocess, 'Popen', return_value=process) as popen, \
                patch.object(integrated, 'ensure_picker_web_port_closed'), \
                contextlib.redirect_stdout(captured):
            result = integrated.run_workbench_smoke(
                run_id, f'integrated-{run_id}-0@example.invalid', password, custody,
                str(Path('node.exe').resolve()), refs,
            )

        frame = json.loads(process.frame.decode('utf-8'))
        self.assertEqual(frame['mode'], 'workbench')
        self.assertEqual({key: frame[key] for key in refs}, refs)
        self.assertEqual(process.deadline, integrated.PICKER_CHILD_TIMEOUT_SECONDS)
        self.assertEqual(set(popen.call_args.kwargs['env']), {
            'SystemRoot', 'TEMP', 'TMP', 'NODE_ENV', 'HOMEDRIVE',
        })
        self.assertNotIn(password, repr(popen.call_args.args[0]))
        self.assertNotIn(password, repr(popen.call_args.kwargs['env']))
        self.assertTrue(custody['pickerCleanupSafe'])
        self.assertIsNone(custody['pickerRunDirectory'])
        self.assertEqual(result['outcome'], 'WORKBENCH_READY')
        self.assertEqual(result['loginStatus'], 200)
        self.assertEqual(result['meStatus'], 200)
        self.assertEqual(result['workspacesStatus'], 200)
        stdout = captured.getvalue()
        self.assertIn('"draftPostStatus":201', stdout)
        self.assertNotIn(str(template_id), stdout)
        self.assertNotIn(str(owner_id), stdout)
        self.assertNotIn(password, stdout)

    def test_timeout_without_final_browser_proof_retains_run_temp_and_pid_event(self):
        """Timeout dừng child nhưng giữ temp nếu thiếu xác nhận cleanup cuối."""
        run_id = uuid4()
        process = PickerProcessStub(BROWSER_EVENT, timeout=True)
        custody = {'pickerCleanupSafe': True}
        with tempfile.TemporaryDirectory() as temp_root, \
                patch.object(integrated.tempfile, 'gettempdir', return_value=temp_root), \
                patch.object(integrated.subprocess, 'Popen', return_value=process), \
                patch.object(integrated.os, 'name', 'nt'), \
                patch.object(integrated.subprocess, 'run', return_value=MagicMock(returncode=0)) as taskkill, \
                patch.object(integrated, 'ensure_picker_web_port_closed'), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(
                    RuntimeError, '^INTEGRATED_LAB_PICKER_CLEANUP_UNVERIFIED$'):
                integrated.run_picker_smoke(
                    run_id, f'integrated-{run_id}-0@example.invalid', 'Aa1' + 'c' * 32,
                    custody, str(Path('node.exe').resolve())
                )
                self.assertTrue((Path(temp_root) / f'aims-auth-picker-{run_id}').exists())

        self.assertEqual(taskkill.call_args.args[0], [
            'taskkill.exe', '/PID', str(process.pid), '/T', '/F',
        ])
        self.assertTrue(process.waited)
        self.assertFalse(custody['pickerCleanupSafe'])
        self.assertEqual(custody['pickerBrowserPid'], 43211)
        self.assertEqual(custody['pickerChildPid'], process.pid)

    def test_reported_browser_cleanup_failure_is_preserved_for_recovery(self):
        """Cleanup UNCERTAIN giữ temp và browser PID để khôi phục thủ công."""
        run_id = uuid4()
        process = PickerProcessStub(BROWSER_EVENT + CLEANUP_UNCERTAIN_RESULT)
        custody = {'pickerCleanupSafe': True}
        with tempfile.TemporaryDirectory() as temp_root, \
                patch.object(integrated.tempfile, 'gettempdir', return_value=temp_root), \
                patch.object(integrated.subprocess, 'Popen', return_value=process), \
                patch.object(integrated, 'ensure_picker_web_port_closed'), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(
                    RuntimeError, '^INTEGRATED_LAB_PICKER_CLEANUP_UNVERIFIED$'):
                integrated.run_picker_smoke(
                    run_id, f'integrated-{run_id}-0@example.invalid', 'Aa1' + 'd' * 32,
                    custody, str(Path('node.exe').resolve())
                )
            self.assertTrue((Path(temp_root) / f'aims-auth-picker-{run_id}').exists())
        self.assertFalse(custody['pickerCleanupSafe'])
        self.assertEqual(custody['pickerBrowserPid'], 43211)

    def test_open_vite_port_preserves_cleanup_uncertainty_and_run_temp(self):
        """Listener Vite còn mở khiến helper không được xóa temp."""
        run_id = uuid4()
        process = PickerProcessStub(BROWSER_EVENT + PICKER_RESULT)
        custody = {'pickerCleanupSafe': True}
        with tempfile.TemporaryDirectory() as temp_root, \
                patch.object(integrated.tempfile, 'gettempdir', return_value=temp_root), \
                patch.object(integrated.subprocess, 'Popen', return_value=process), \
                patch.object(integrated, 'ensure_picker_web_port_closed',
                             side_effect=RuntimeError('INTEGRATED_LAB_PICKER_WEB_PORT_CLEANUP_UNVERIFIED')), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(
                    RuntimeError, '^INTEGRATED_LAB_PICKER_CLEANUP_UNVERIFIED$'):
                integrated.run_picker_smoke(
                    run_id, f'integrated-{run_id}-0@example.invalid', 'Aa1' + 'e' * 32,
                    custody, str(Path('node.exe').resolve())
                )
                self.assertTrue((Path(temp_root) / f'aims-auth-picker-{run_id}').exists())
        self.assertFalse(custody['pickerCleanupSafe'])

    def test_windows_exclusive_bind_checks_exact_api_and_vite_families(self):
        """Preflight và teardown bind đúng family với exclusive option trên Windows."""
        probes = []

        def create_probe(_family, _kind):
            """Tạo socket bind giả lập và ghi family theo thứ tự gọi.

            Input
            Param: _family — address family do runner yêu cầu.
            Param: _kind — loại socket do runner yêu cầu.
            Output: socket stub mới cho một endpoint loopback.
            """
            probe = SocketProbeStub()
            probes.append((_family, probe))
            return probe

        socket_namespace = self._windows_socket_namespace(MagicMock(side_effect=create_probe))
        self.assertFalse(hasattr(socket_namespace, 'ECONNREFUSED'))
        with patch.object(integrated, 'socket', socket_namespace), \
                patch.object(integrated.os, 'name', 'nt'):
            integrated.ensure_picker_ports_available(3000)
            integrated.ensure_picker_api_port_closed(3000)
            integrated.ensure_picker_web_port_closed()

        expected = [
            (socket.AF_INET, ('127.0.0.1', 3000)),
            (socket.AF_INET, ('127.0.0.1', 5173)),
            (socket.AF_INET6, ('::1', 5173)),
            (socket.AF_INET, ('127.0.0.1', 3000)),
            (socket.AF_INET, ('127.0.0.1', 5173)),
            (socket.AF_INET6, ('::1', 5173)),
        ]
        self.assertEqual(
            [(family, probe.address) for family, probe in probes], expected
        )
        self.assertTrue(all(
            probe.options == [(socket.SOL_SOCKET, socket_namespace.SO_EXCLUSIVEADDRUSE, 1)]
            for _, probe in probes
        ))

    def test_bind_address_in_use_fails_preflight_and_cleanup_closed_check(self):
        """Bind 10048 ferme preflight et cleanup sans message système brut."""
        socket_namespace = self._windows_socket_namespace(
            MagicMock(return_value=SocketProbeStub(OSError(10048, 'private bound detail'))),
            has_ipv6=False,
        )
        with patch.object(integrated, 'socket', socket_namespace), \
                patch.object(integrated.os, 'name', 'nt'):
            with self.assertRaisesRegex(
                    RuntimeError,
                    r'^INTEGRATED_LAB_PICKER_PORT_OCCUPIED:family=AF_INET,port=3000,errno=10048$') as preflight:
                integrated.ensure_picker_ports_available(3000)
            with self.assertRaisesRegex(
                    RuntimeError,
                    r'^INTEGRATED_LAB_PICKER_API_PORT_CLEANUP_UNVERIFIED:family=AF_INET,port=3000,errno=10048$') as cleanup:
                integrated.ensure_picker_api_port_closed(3000)
        self.assertNotIn('private', str(preflight.exception))
        self.assertNotIn('private', str(cleanup.exception))

    def test_unavailable_bind_reports_only_family_port_and_numeric_errno(self):
        """Sanitize lỗi bind IPv6 Vite và không lộ thông điệp hệ điều hành."""
        for unavailable_error, numeric_errno in (
                (OSError(10051, 'synthetic private error'), 10051),
                (OSError(10049, 'synthetic private error'), 10049),
                (OSError('synthetic private error without errno'), -1)):
            with self.subTest(numeric_errno=numeric_errno):
                probes = [
                    SocketProbeStub(),
                    SocketProbeStub(),
                    SocketProbeStub(OSError(unavailable_error.errno, str(unavailable_error)))
                    if unavailable_error.errno is not None else SocketProbeStub(unavailable_error),
                ]
                socket_namespace = self._windows_socket_namespace(
                    MagicMock(side_effect=probes),
                )
                with patch.object(integrated, 'socket', socket_namespace), \
                        patch.object(integrated.os, 'name', 'nt'):
                    with self.assertRaisesRegex(
                            RuntimeError,
                            rf'^INTEGRATED_LAB_PICKER_PORT_PREFLIGHT:family=AF_INET6,port=5173,errno={numeric_errno}$') as caught:
                        integrated.ensure_picker_ports_available(3000)
                self.assertNotIn('synthetic private error', str(caught.exception))

    def test_socket_creation_exclusive_option_bind_and_close_errors_fail_closed(self):
        """Lỗi tạo, option, bind hoặc close đều trả marker errno dạng số."""
        cases = (
            ('creation', OSError(10051, 'private creation detail'), 10051),
            ('exclusive', OSError(10022, 'private option detail'), 10022),
            ('bind', OSError(10049, 'private bind detail'), 10049),
            ('close', OSError(10054, 'private close detail'), 10054),
        )
        for operation, error, numeric_errno in cases:
            with self.subTest(operation=operation):
                probe = SocketProbeStub(
                    bind_error=error if operation == 'bind' else None,
                    close_error=error if operation == 'close' else None,
                    option_error=error if operation == 'exclusive' else None,
                )
                factory = (
                    MagicMock(side_effect=error)
                    if operation == 'creation'
                    else MagicMock(return_value=probe)
                )
                socket_namespace = self._windows_socket_namespace(factory)
                with patch.object(integrated, 'socket', socket_namespace), \
                        patch.object(integrated.os, 'name', 'nt'):
                    with self.assertRaisesRegex(
                            RuntimeError,
                            rf'^INTEGRATED_LAB_PICKER_PORT_PREFLIGHT:family=AF_INET,port=32105,errno={numeric_errno}$') as caught:
                        integrated._bind_picker_port(
                            32105, socket.AF_INET, '127.0.0.1',
                            'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
                            'INTEGRATED_LAB_PICKER_PORT_PREFLIGHT',
                        )
                self.assertNotIn('private', str(caught.exception))

    def test_missing_windows_exclusive_option_fails_closed(self):
        """Không chạy preflight kiểu thường nếu Windows thiếu option độc quyền."""
        probe = SocketProbeStub()
        namespace = SimpleNamespace(
            AF_INET=socket.AF_INET,
            AF_INET6=socket.AF_INET6,
            SOCK_STREAM=socket.SOCK_STREAM,
            SOL_SOCKET=socket.SOL_SOCKET,
            has_ipv6=True,
            socket=MagicMock(return_value=probe),
        )
        with patch.object(integrated, 'socket', namespace), \
                patch.object(integrated.os, 'name', 'nt'):
            with self.assertRaisesRegex(
                    RuntimeError,
                    r'^INTEGRATED_LAB_PICKER_PORT_PREFLIGHT:family=AF_INET,port=32106,errno=-1$'):
                integrated._bind_picker_port(
                    32106, socket.AF_INET, '127.0.0.1',
                    'INTEGRATED_LAB_PICKER_PORT_OCCUPIED',
                    'INTEGRATED_LAB_PICKER_PORT_PREFLIGHT',
                )

    def test_teardown_fails_closed_when_exclusive_rebind_is_unavailable(self):
        """Address exclusion không được xem là cleanup PASS khi không rebind."""
        probe = SocketProbeStub(OSError(10013, 'private exclusive denial'))
        namespace = self._windows_socket_namespace(
            MagicMock(return_value=probe), has_ipv6=False,
        )
        with patch.object(integrated, 'socket', namespace), \
                patch.object(integrated.os, 'name', 'nt'):
            with self.assertRaisesRegex(
                    RuntimeError,
                    r'^INTEGRATED_LAB_PICKER_API_PORT_CLEANUP_UNVERIFIED:family=AF_INET,port=3000,errno=10013$') as caught:
                integrated.ensure_picker_api_port_closed(3000)
        self.assertNotIn('private', str(caught.exception))

    def test_api_port_must_be_closed_for_cleanup_pass(self):
        """Không báo cleanup PASS nếu exclusive rebind vẫn bị listener giữ."""
        probe = SocketProbeStub(OSError(10048, 'private listener detail'))
        namespace = self._windows_socket_namespace(
            MagicMock(return_value=probe), has_ipv6=False,
        )
        with patch.object(integrated, 'socket', namespace), \
                patch.object(integrated.os, 'name', 'nt'):
            with self.assertRaisesRegex(
                    RuntimeError,
                    r'^INTEGRATED_LAB_PICKER_API_PORT_CLEANUP_UNVERIFIED:family=AF_INET,port=3000,errno=10048$',
            ):
                integrated.ensure_picker_api_port_closed(3000)

    def test_cleanup_journal_records_owned_process_and_temp_ids(self):
        """Journal lưu PID và temp run khi browser cleanup chưa được xác minh."""
        with tempfile.TemporaryDirectory() as temp_root:
            journal = Path(temp_root) / 'ownership.json'
            custody = {
                'containerId': 'a' * 64,
                'backendPid': 12,
                'pickerChildPid': 34,
                'pickerBrowserPid': 56,
                'pickerRunDirectory': str(Path(temp_root) / 'aims-auth-picker-run'),
                'pickerApiPort': 3000,
            }
            with patch.object(integrated, '_ownership_journal_path', return_value=journal):
                integrated._retain_ownership_journal(uuid4(), custody)
            record = json.loads(journal.read_text(encoding='utf-8'))
            self.assertEqual(record['backendPid'], 12)
            self.assertEqual(record['pickerChildPid'], 34)
            self.assertEqual(record['pickerBrowserPid'], 56)
            self.assertEqual(record['pickerRunDirectory'], custody['pickerRunDirectory'])


class PickerEntrypointTests(unittest.TestCase):
    """Smoke mode chỉ chạy qua integrated runner và giữ nguyên dispatch mặc định."""

    def test_picker_smoke_requires_integrated_and_verify_flags(self):
        """Từ chối smoke thiếu cờ integrated lab hoặc verify trước khi dispatch."""
        for arguments in (
                ['--picker-smoke'],
                ['--integrated-lab', '--picker-smoke'],
        ):
            with self.subTest(arguments=arguments), self.assertRaises(SystemExit) as caught:
                launcher.main(arguments)
            self.assertEqual(caught.exception.code, 2)

    def test_node_resolution_returns_an_absolute_executable(self):
        """Resolve Node trước khi tạo resource tạm và không truyền PATH cho child."""
        with patch.object(integrated.shutil, 'which', return_value='node.exe'):
            self.assertEqual(
                integrated.resolve_picker_node(), str(Path('node.exe').resolve())
            )

    def test_picker_smoke_requires_default_vite_proxy_port(self):
        """Picker chỉ chấp nhận cổng API 3000 của web/vite.config.ts."""
        with self.assertRaisesRegex(
            ValueError,
            '^Integrated browser smoke requires verified mode on the Vite proxy port$',
        ):
            integrated.run(True, 3001, True)


if __name__ == '__main__':
    unittest.main()
