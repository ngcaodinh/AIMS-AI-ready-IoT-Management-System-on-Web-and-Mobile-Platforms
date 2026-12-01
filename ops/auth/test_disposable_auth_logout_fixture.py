"""Kiểm luồng logout disposable bằng ranh giới giả, không mở Docker hoặc PostgreSQL thật."""

import io
import json
import sys
import threading
import unittest
from contextlib import contextmanager
from pathlib import Path
from types import ModuleType, SimpleNamespace
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import native_lab_fixture as fixture


CLEANUP_KEYS = (
    'role', 'hba', 'users', 'sessions', 'workspaces', 'memberships', 'auditActor', 'limiterBuckets',
    'pushInstallations', 'websocketTickets', 'outboxEvents', 'outboxConsumptions', 'globalIdempotencyRecords',
)
OWNED_CONTAINER_ID = 'a' * 64


def cleanup_counts():
    """Tạo projection cleanup độc lập gồm đúng13 count nguyên0."""
    return {key: 0 for key in CLEANUP_KEYS}


def synthetic_config():
    """Tạo fixture config synthetic trong RAM cho backend giả."""
    run_id = 'aaaaaaaa-1111-4111-8111-111111111111'
    return {
        'runId': run_id,
        'userIds': [f'00000000-0000-4000-8000-{index:012d}' for index in range(1, 6)],
        'emails': [f'probe-{run_id}-{index}@example.invalid' for index in range(5)],
        'signingKey': list(range(32)),
    }


class FakeProcess:
    """Handle backend giả đã terminal để không spawn process hệ thống."""

    def poll(self):
        """Trả mã thoát terminal của child giả."""
        return 0


class ControlledInput:
    """Cung cấp packet synthetic rồi chờ lệnh STOP có đồng bộ trong test."""

    def __init__(self):
        """Khởi tạo packet test và event tách riêng cho STOP cùng trạng thái đọc."""
        self.packet = json.dumps({'version': 1, 'password': 'Aa1' + 'b' * 32}).encode() + b'\n'
        self.release_stop = threading.Event()
        self.command_done = threading.Event()
        self.packet_pending = True
        self.return_eof = False

    def readline(self, limit):
        """Trả packet đầu tiên, sau đó đợi STOP mà không đụng pipe của máy."""
        if self.packet_pending:
            self.packet_pending = False
            return self.packet[:limit]
        self.release_stop.wait(2)
        self.command_done.set()
        return (b'' if self.return_eof else b'STOP\n') if self.release_stop.is_set() else b''


class EventBuffer(io.StringIO):
    """Ghi nhận thời điểm phát STOPPED so với cleanup container giả."""

    def __init__(self, events):
        """Giữ danh sách sự kiện do test sở hữu."""
        super().__init__()
        self.events = events

    def write(self, value):
        """Ghi frame protocol và đánh dấu STOPPED mà không in nội dung ra ngoài."""
        if '"kind": "STOPPED"' in value:
            self.events.append('stopped')
        return super().write(value)


class DisposableAuthLogoutFixtureTests(unittest.TestCase):
    """Xác minh opt-in, custody, cleanup readback và terminal protocol của fixture."""

    def _run_main(self, disposable=False, fail_before_ready=False, cleanup_variant='valid',
                  cancel_during_setup=False, stop_before_ready=False, eof_during_setup=False):
        """Chạy main qua Docker/SQL/process giả và trả về evidence cục bộ đã capture."""
        events = []
        raw = ControlledInput()
        raw.return_eof = eof_during_setup
        output = EventBuffer(events)
        fake_process = FakeProcess()
        custody_records = []
        threads = []
        module = ModuleType('run_integrated_lab')
        stop_lab_mock = MagicMock()

        @contextmanager
        def fake_disposable_database(run_id, custody, cancel_requested=None):
            """Giả lập ownership context; success xóa, runtime chưa chứng minh thì giữ custody."""
            events.append('container-created')
            custody['containerId'] = OWNED_CONTAINER_ID
            custody_records.append(custody)
            fixture.launcher.lab.CONTAINER = OWNED_CONTAINER_ID
            try:
                if cancel_during_setup:
                    raw.release_stop.set()
                    if not raw.command_done.wait(2):
                        raise RuntimeError('synthetic startup cancellation barrier failed')
                    control = fixture.launcher.start_lab.__self__
                    if not control.stopping.wait(2):
                        raise RuntimeError('synthetic stop latch barrier failed')
                    events.append('startup-cancelled')
                    if cancel_requested is None or not cancel_requested():
                        raise RuntimeError('synthetic cancellation was not observable')
                yield fixture.launcher.lab
            finally:
                if custody.get('safeToRemove') or not custody.get('runtimeTouched'):
                    events.append('container-removed')
                else:
                    events.append('custody-preserved')

        module.disposable_database = fake_disposable_database

        def fake_start_backend(config, pool_budget=False):
            """Trả child giả terminal, không mở backend hoặc DB."""
            if stop_before_ready:
                raw.release_stop.set()
                if not raw.command_done.wait(2):
                    raise RuntimeError('synthetic pre-ready cancellation barrier failed')
                control = fixture.launcher.start_lab.__self__
                if not control.stopping.wait(2):
                    raise RuntimeError('synthetic pre-ready stop latch barrier failed')
            return fake_process

        def fake_run(verify, port, operation_holders=None):
            """Mô sim launcher: phát READY, nhận STOP và trả sau khi child terminal."""
            events.append('launcher-run')
            control = fixture.launcher.start_lab.__self__
            if fail_before_ready:
                raw.release_stop.set()
                raise RuntimeError('synthetic startup failure')
            fixture.launcher.start_lab(synthetic_config())
            if stop_before_ready:
                return
            raw.release_stop.set()
            if not control.stopping.wait(2):
                raise RuntimeError('synthetic stop timeout')

        def fake_sql(*args, **kwargs):
            """Trả readback test; disposable mode phải trỏ full ID sở hữu."""
            if disposable:
                self.assertEqual(fixture.launcher.lab.CONTAINER, OWNED_CONTAINER_ID)
            events.append('readback')
            counts = cleanup_counts()
            if cleanup_variant == 'missing':
                del counts['globalIdempotencyRecords']
            elif cleanup_variant == 'extra':
                counts['unexpected'] = 0
            elif cleanup_variant == 'nonzero':
                counts['outboxEvents'] = 1
            return SimpleNamespace(returncode=0, stdout=json.dumps(counts))

        def fake_port_check(port):
            """Ghi nhận port proof mà không bind hoặc dò cổng host thật."""
            events.append('port-released')

        module.ensure_denial_port_closed = fake_port_check

        def capture_thread(*args, **kwargs):
            """Lưu handle thread để test xác nhận không rò thread giả."""
            thread = real_thread(*args, **kwargs)
            threads.append(thread)
            return thread

        argv = ['native_lab_fixture.py'] + (['--disposable-postgres'] if disposable else [])
        stdin = SimpleNamespace(buffer=SimpleNamespace(raw=raw))
        fake_module = module if disposable else None
        real_thread = threading.Thread
        thread_factory = capture_thread
        with (
            patch.object(fixture.sys, 'argv', argv),
            patch.object(fixture.sys, 'stdin', stdin),
            patch.object(fixture.sys, 'stdout', output),
            patch.dict(fixture.os.environ, {'AO_SESSION_ID': 'session-177'}),
            patch.dict(sys.modules, {'run_integrated_lab': fake_module}),
            patch.object(fixture.launcher, 'start_lab', fake_start_backend),
            patch.object(fixture.launcher, 'stop_lab', stop_lab_mock),
            patch.object(fixture.launcher, 'run', fake_run),
            patch.object(fixture.launcher.lab, 'sql', fake_sql),
            patch.object(fixture.launcher.lab, 'CONTAINER', 'legacy-container'),
            patch.object(fixture.threading, 'Thread', side_effect=thread_factory),
        ):
            error = None
            try:
                fixture.main()
            except RuntimeError as caught:
                error = str(caught)
            command_done = raw.command_done.wait(2)
            container_after = fixture.launcher.lab.CONTAINER
            frames = [json.loads(line) for line in output.getvalue().splitlines()]
        for thread in threads:
            thread.join(timeout=2)
        return {
            'events': events,
            'frames': frames,
            'custody': custody_records[0] if custody_records else None,
            'error': error,
            'containerAfter': container_after,
            'commandDone': command_done,
            'threadsAlive': [thread.is_alive() for thread in threads],
            'stopCalls': stop_lab_mock.call_count,
        }

    def test_unknown_flag_and_invalid_session_label_fail_before_packet_or_docker(self):
        """Từ chối argv lạ và session label sai trước khi đọc packet hoặc tạo container."""
        raw = ControlledInput()
        stdin = SimpleNamespace(buffer=SimpleNamespace(raw=raw))
        with patch.object(fixture.sys, 'argv', ['native_lab_fixture.py', '--other']), patch.object(fixture.sys, 'stdin', stdin):
            with self.assertRaises(ValueError):
                fixture.main()
        self.assertTrue(raw.packet_pending)

        with patch.object(fixture.sys, 'argv', ['native_lab_fixture.py', '--disposable-postgres']), \
                patch.object(fixture.sys, 'stdin', stdin), patch.dict(fixture.os.environ, {'AO_SESSION_ID': 'bad/session'}):
            with self.assertRaises(ValueError):
                fixture.main()
        self.assertTrue(raw.packet_pending)

    def test_default_mode_keeps_existing_path_and_does_not_import_disposable_context(self):
        """Mode mặc định giữ nguyên container legacy và không import/call disposable custody."""
        result = self._run_main(disposable=False)
        self.assertIsNone(result['error'])
        self.assertIsNone(result['custody'])
        self.assertEqual(result['containerAfter'], 'legacy-container')
        self.assertEqual([frame['kind'] for frame in result['frames']], ['READY', 'STOPPED'])
        self.assertFalse(any(result['threadsAlive']))

    def test_disposable_mode_emits_stopped_only_after_readback_port_and_container_removal(self):
        """STOPPED chỉ xuất hiện sau launcher cleanup, thread drain, 13-zero readback, port proof và rm."""
        result = self._run_main(disposable=True)
        self.assertIsNone(result['error'])
        self.assertEqual(result['containerAfter'], 'legacy-container')
        self.assertTrue(result['custody']['runtimeTouched'])
        self.assertTrue(result['custody']['safeToRemove'])
        self.assertEqual(result['events'], [
            'container-created', 'launcher-run', 'readback', 'port-released', 'container-removed', 'stopped',
        ])
        self.assertEqual(result['frames'][-1]['kind'], 'STOPPED')
        self.assertEqual(set(result['frames'][-1]['cleanup']), set(CLEANUP_KEYS))
        self.assertFalse(any(result['threadsAlive']))

    def test_unverified_runtime_preserves_custody_and_never_emits_stopped(self):
        """Lỗi runtime sau khi chạm DB giữ container và không phát terminal success."""
        result = self._run_main(disposable=True, fail_before_ready=True)
        self.assertIsNotNone(result['error'])
        self.assertTrue(result['custody']['runtimeTouched'])
        self.assertFalse(result['custody']['safeToRemove'])
        self.assertEqual(result['containerAfter'], OWNED_CONTAINER_ID)
        self.assertIn('custody-preserved', result['events'])
        self.assertNotIn('stopped', result['events'])
        self.assertFalse(any(result['threadsAlive']))

    def test_missing_extra_and_nonzero_counts_never_produce_stopped_or_safe_to_remove(self):
        """Validator đóng đúng schema13 và zero-count; mọi payload sai đều giữ custody."""
        for variant in ('missing', 'extra', 'nonzero'):
            with self.subTest(variant=variant):
                result = self._run_main(disposable=True, cleanup_variant=variant)
                self.assertIsNotNone(result['error'])
                self.assertFalse(result['custody']['safeToRemove'])
                self.assertIn('custody-preserved', result['events'])
                self.assertNotIn('stopped', result['events'])


    def test_stop_during_disposable_setup_skips_runtime_and_removes_only_owned_database(self):
        """STOP during setup wins runtime admission; no READY/STOPPED is fabricated."""
        result = self._run_main(disposable=True, cancel_during_setup=True)
        self.assertIsNotNone(result['error'])
        self.assertFalse(result['custody']['runtimeTouched'])
        self.assertFalse(result['custody']['safeToRemove'])
        self.assertEqual(result['containerAfter'], 'legacy-container')
        self.assertEqual(result['events'], [
            'container-created', 'startup-cancelled', 'container-removed',
        ])
        self.assertEqual(result['frames'], [])
        self.assertFalse(any(result['threadsAlive']))

    def test_eof_during_disposable_setup_skips_runtime_and_removes_only_owned_database(self):
        """EOF during setup follows the STOP admission path without fabricating protocol success."""
        result = self._run_main(disposable=True, cancel_during_setup=True, eof_during_setup=True)
        self.assertIsNotNone(result['error'])
        self.assertFalse(result['custody']['runtimeTouched'])
        self.assertFalse(result['custody']['safeToRemove'])
        self.assertEqual(result['containerAfter'], 'legacy-container')
        self.assertEqual(result['events'], [
            'container-created', 'startup-cancelled', 'container-removed',
        ])
        self.assertEqual(result['frames'], [])
        self.assertFalse(any(result['threadsAlive']))

    def test_stop_after_runtime_claim_before_ready_uses_real_cleanup_receipt(self):
        """STOP after runtime claim before READY emits STOPPED only after proven cleanup."""
        result = self._run_main(disposable=True, stop_before_ready=True)
        self.assertIsNone(result['error'])
        self.assertTrue(result['custody']['runtimeTouched'])
        self.assertTrue(result['custody']['safeToRemove'])
        self.assertEqual([frame['kind'] for frame in result['frames']], ['STOPPED'])
        self.assertEqual(set(result['frames'][0]['cleanup']), set(CLEANUP_KEYS))
        self.assertEqual(result['events'], [
            'container-created', 'launcher-run', 'readback', 'port-released', 'container-removed', 'stopped',
        ])
        self.assertEqual(result['containerAfter'], 'legacy-container')
        self.assertEqual(result['stopCalls'], 1)
        self.assertFalse(any(result['threadsAlive']))


if __name__ == '__main__':
    unittest.main()
