"""Kiểm tra các hàng rào của runner trên host, không gọi Docker hoặc Cargo."""

import io
import json
import unittest
from unittest.mock import patch

import run_repository_probe as runner
from repository_probe_runtime import ProbeError, admitted_container, bind_loopback, prove_port_closed


class RepositoryProbeTests(unittest.TestCase):
    # Probe chỉ nhận opt-in rõ ràng và phase đã có fixture/ACL tương ứng.
    def test_requires_opt_in_and_template_phase(self):
        with patch('sys.stderr', new=io.StringIO()):
            for argv in ([], ['--phase', 'template'], ['--disposable', '--phase', 'normal']):
                with self.subTest(argv=argv), self.assertRaises(SystemExit):
                    runner.parse_args(argv)
        self.assertEqual(runner.parse_args(['--disposable', '--phase', 'template']).phase, 'template')

    # Chỉ cấu hình qua stdin, nonce khớp marker và không lặp UUID fixture.
    def test_private_config_shape(self):
        run_id, config, workspaces = runner.new_fixture()
        self.assertEqual(set(config), {
            'phase', 'port', 'username', 'password', 'limiterKey', 'runId', 'userIds', 'emails',
        })
        self.assertEqual(config['runId'], run_id)
        self.assertEqual(config['phase'], 'template')
        self.assertEqual(len(set(config['userIds'])), 7)
        self.assertEqual(len(set(workspaces)), 2)
        self.assertEqual(len(config['emails']), 14)
        self.assertEqual(len(config['limiterKey']), 32)
        self.assertLess(len(json.dumps(config)), 8192)

    # Chỉ chấp nhận danh sách check tĩnh của Template, kể cả khi process trả 0.
    def test_evidence_rejects_unknown_and_partial_output(self):
        expected = json.dumps(runner.TEMPLATE_CHECKS).encode()
        self.assertEqual(runner.probe_check_count(0, expected), len(runner.TEMPLATE_CHECKS))
        for code, output in ((1, expected), (0, b'[]'), (0, b'["unexpected"]')):
            with self.subTest(code=code), self.assertRaises(ProbeError):
                runner.probe_check_count(code, output)

    # Một field lệch chặn cả SQL bootstrap lẫn quyền xóa container exact ID.
    def test_container_proof_rejects_storage_network_and_identity_drift(self):
        expected = {
            'id': 'a' * 64, 'image': 'sha256:' + 'b' * 64, 'imageRef': runner.IMAGE,
            'name': '/exact', 'runLabel': 'run', 'purpose': 'repository-probe-template',
            'session': 'session', 'network': 'none', 'bindings': {}, 'ports': {'5432/tcp': None},
            'tmpfs': {'/var/lib/postgresql/data': 'rw,mode=1777'}, 'mounts': [], 'user': 'postgres',
            'privileged': False, 'logDriver': 'none', 'autoRemove': False,
            'publishAll': False, 'networks': ['none'], 'restart': 'no',
        }
        self.assertTrue(admitted_container(expected, 'a' * 64, 'sha256:' + 'b' * 64, '/exact', 'run', 'session'))
        for key, value in (
            ('id', 'c' * 64), ('imageRef', 'postgres:latest'), ('runLabel', 'other'),
            ('session', 'other'), ('network', 'bridge'), ('ports', {'5432/tcp': [{}]}),
            ('tmpfs', {}), ('mounts', [{'Type': 'bind'}]), ('user', 'root'), ('logDriver', 'json-file'),
        ):
            with self.subTest(key=key):
                actual = dict(expected, **{key: value})
                self.assertFalse(admitted_container(actual, 'a' * 64, expected['image'], '/exact', 'run', 'session'))

    # Port tự cấp chỉ bind IPv4 loopback, reader phải thất bại khi owner còn giữ socket.
    def test_exact_port_readback(self):
        with bind_loopback() as listener:
            address, port = listener.getsockname()
            self.assertEqual(address, '127.0.0.1')
            listener.listen()
            with self.assertRaises(ProbeError):
                prove_port_closed(port)
        prove_port_closed(port)


class CleanupTests(unittest.IsolatedAsyncioTestCase):
    # Ownership role chưa xác nhận phải giữ container nguyên và ghi trạng thái retained.
    async def test_role_proof_failure_retains_container(self):
        from types import SimpleNamespace
        from unittest.mock import Mock

        receipt = SimpleNamespace(data={'process': 'reaped'}, record=Mock())
        database = SimpleNamespace(remove_role=Mock(side_effect=ProbeError('ROLE_ID_UNPROVEN')))
        container = SimpleNamespace(identity='a' * 64, remove=Mock())
        with self.assertRaisesRegex(ProbeError, '^CUSTODY_RETAINED$'):
            await runner.cleanup(receipt, None, database, container)
        container.remove.assert_not_called()
        receipt.record.assert_called_once_with(cleanup='retained', cleanupError='ROLE_ID_UNPROVEN')

    # Spawn pending không chứng minh process đã thoát, vì vậy chưa được thu hồi role/container.
    async def test_process_pending_stops_role_and_container_cleanup(self):
        from types import SimpleNamespace
        from unittest.mock import Mock

        receipt = SimpleNamespace(data={'process': 'spawnPending'}, record=Mock())
        database = SimpleNamespace(remove_role=Mock())
        container = SimpleNamespace(identity='a' * 64, remove=Mock())
        with self.assertRaisesRegex(ProbeError, '^CUSTODY_RETAINED$'):
            await runner.cleanup(receipt, None, database, container)
        database.remove_role.assert_not_called()
        container.remove.assert_not_called()


if __name__ == '__main__':
    unittest.main()
