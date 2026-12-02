"""Kiểm tra các hàng rào của runner trên host, không gọi Docker hoặc Cargo."""

import asyncio
import base64
import hashlib
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import run_repository_probe as runner
from repository_probe_runtime import ProbeError, admitted_container, bind_loopback, prove_port_closed


def _create_test_junction(link, target):
    """Tạo junction Windows trong temp test, không chạm shared cache.

    Input
    Param: link — path junction chỉ thuộc fixture hiện tại.
    Param: target — thư mục temp làm đích kiểm tra.
    Output: True nếu junction được tạo, False nếu host không hỗ trợ.
    """
    powershell = (Path(os.environ.get('SystemRoot', r'C:\Windows')) / 'System32'
                  / 'WindowsPowerShell' / 'v1.0' / 'powershell.exe')
    if not powershell.is_file():
        return False
    encoded_link = base64.b64encode(str(link).encode('utf-16le')).decode('ascii')
    encoded_target = base64.b64encode(str(target).encode('utf-16le')).decode('ascii')
    script = (
        "$ErrorActionPreference='Stop';"
        "$link=[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('" + encoded_link + "'));"
        "$target=[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('" + encoded_target + "'));"
        "New-Item -ItemType Junction -Path $link -Target $target | Out-Null"
    )
    result = subprocess.run(
        [str(powershell), '-NoProfile', '-NonInteractive', '-Command', script],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
    )
    return result.returncode == 0 and link.exists()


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


class CargoCachePolicyTests(unittest.TestCase):
    """Kiểm tra chính sách target Cargo bằng path và file tạm, không gọi tool ngoài."""

    @staticmethod
    def _write_backend(worktree, rust_source):
        """Tạo workspace Cargo và contract giả để tách thay đổi mã nguồn khỏi cấu hình build.

        Input
        Param: worktree — thư mục tạm chứa backend và contract của fixture.
        Param: rust_source — nội dung Rust dùng để thay đổi dấu vân tay mã nguồn.
        Output: đường dẫn thư mục backend của fixture.
        """
        backend = worktree / 'backend'
        files = {
            'Cargo.toml': b'[workspace]\nmembers = ["crates/domain"]\n',
            'Cargo.lock': b'version = 4\n',
            'rust-toolchain.toml': b'[toolchain]\nchannel = "1.99.1"\n',
            '.cargo/config.toml': b'[build]\ntarget = "x86_64-pc-windows-gnu"\n',
            'crates/domain/Cargo.toml': b'[package]\nname = "domain"\nversion = "0.1.0"\n',
            'crates/domain/src/lib.rs': rust_source.encode('utf-8'),
        }
        for relative, contents in files.items():
            path = backend / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
        contract = worktree / 'contracts' / 'openapi' / 'auth.v1.json'
        contract.parent.mkdir(parents=True, exist_ok=True)
        contract.write_bytes(b'{"schema":1}\n')
        return backend

    def test_shared_cache_bucket_is_stable_across_compatible_worktrees(self):
        """Xác nhận hai worktree tương thích dùng chung bucket dù khác checkout và mã nguồn."""
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            first_root = base / 'worktree-a'
            second_root = base / 'worktree-b'
            first_backend = self._write_backend(first_root, 'pub fn source() -> u8 { 1 }\n')
            second_backend = self._write_backend(second_root, 'pub fn source() -> u8 { 1 }\n')
            first = runner.shared_cargo_target_path('C:/ao-cargo-target', first_backend)
            second = runner.shared_cargo_target_path('C:\\ao-cargo-target', second_backend)
            self.assertEqual(first, second)
            self.assertEqual(first.parent, Path(r'C:\ao-cargo-target') / runner.CARGO_SHARED_CACHE_PROJECT)
            self.assertTrue(runner.is_shared_cargo_target(first, first_backend))
            invalid_bucket = first.parent / (f'{runner.TARGET}-' + '0' * 64)
            with self.assertRaisesRegex(ProbeError, 'SHARED_CARGO_CACHE_PATH'):
                runner.is_shared_cargo_target(invalid_bucket, first_backend)
            self.assertEqual(
                first.name,
                f'{runner.TARGET}-{runner.cargo_compatibility_identity(first_backend)}',
            )
            self.assertNotEqual(
                runner.cargo_checkout_identity(first_root),
                runner.cargo_checkout_identity(second_root),
            )
            self.assertEqual(
                runner.cargo_source_identity(first_backend),
                runner.cargo_source_identity(second_backend),
            )
            (second_backend / 'crates/domain/src/lib.rs').write_text(
                'pub fn source() -> u8 { 2 }\n', encoding='utf-8',
            )
            self.assertNotEqual(
                runner.cargo_source_identity(first_backend),
                runner.cargo_source_identity(second_backend),
            )
            self.assertEqual(
                runner.cargo_compatibility_identity(first_backend),
                runner.cargo_compatibility_identity(second_backend),
            )
            self.assertIsNone(runner.shared_cargo_target_path(None, first_backend))
            self.assertEqual(runner.cargo_target_directory(Path('run'), None), Path('run') / 'target')
            self.assertEqual(runner.cargo_target_directory(Path('run'), first), first)
            invalid_target = base / 'arbitrary-target'
            with self.assertRaisesRegex(ProbeError, 'SHARED_CARGO_CACHE_PATH'):
                runner.prepare_shared_cargo_target(invalid_target, first_backend)
            for invalid in ('C:/other-cache', 'C:/ao-cargo-target/../ao-cargo-target', r'\\server\share\cache', ''):
                with self.subTest(invalid=invalid), self.assertRaises(ProbeError):
                    runner.shared_cargo_target_path(invalid, first_backend)

    def test_owned_binary_identity_tracks_checkout_and_a_b_a_source(self):
        """Thư mục run riêng giữ output A/B/A độc lập và receipt gắn với source identity.

        Output: mỗi checkout/source nhận path executable riêng, kể cả khi source quay lại A.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            first_root = base / 'worktree-a'
            first_backend = self._write_backend(first_root, 'pub fn source() -> u8 { 1 }\n')
            second_root = base / 'worktree-b'
            self._write_backend(second_root, 'pub fn source() -> u8 { 1 }\n')
            checkout_a = runner.cargo_checkout_identity(first_root)
            source_a = runner.cargo_source_identity(first_backend)
            path_a_first = runner.owned_repository_probe_binary_path(
                base / 'run-a1', checkout_a, source_a,
            )
            other_checkout_path = runner.owned_repository_probe_binary_path(
                base / 'run-other-checkout', runner.cargo_checkout_identity(second_root), source_a,
            )
            source_file = first_backend / 'crates/domain/src/lib.rs'
            source_a_bytes = source_file.read_bytes()
            source_file.write_bytes(b'pub fn source() -> u8 { 2 }\n')
            source_b = runner.cargo_source_identity(first_backend)
            path_b = runner.owned_repository_probe_binary_path(base / 'run-b', checkout_a, source_b)
            source_file.write_bytes(source_a_bytes)
            path_a_again = runner.owned_repository_probe_binary_path(
                base / 'run-a3', checkout_a, runner.cargo_source_identity(first_backend),
            )
            self.assertEqual(source_a, runner.cargo_source_identity(first_backend))
            self.assertEqual(path_a_first.name, path_a_again.name)
            self.assertNotEqual(path_a_first, path_a_again)
            self.assertNotEqual(path_a_first, path_b)
            self.assertNotEqual(path_a_first, other_checkout_path)

    def test_owned_binary_path_stays_under_legacy_windows_limit(self):
        """Path file trực tiếp giữ dưới giới hạn Windows với run ID dài đã báo cáo.

        Output: binary run-owned tránh path lồng nhau dài 265 ký tự.
        """
        run_directory = Path(
            r'C:\Users\LENOVO\AppData\Local\Temp\qa-temp1\iot-template-probe-f29ccb07-d790-4391-a291-93a18ef2cf6f'
        )
        current = runner.owned_repository_probe_binary_path(run_directory, 'a' * 64, 'b' * 64)
        legacy = (run_directory / 'owned-binaries' / ('a' * 64) / ('b' * 64)
                  / 'repository-probe.exe')
        self.assertEqual(current.parent, run_directory)
        self.assertLess(len(str(current)), 260)
        self.assertEqual(len(str(legacy)), 265)

    def test_shared_cache_bucket_changes_when_compatibility_inputs_change(self):
        """Lockfile/toolchain thay đổi thì target chuyển sang bucket compatibility mới."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = self._write_backend(Path(temporary) / 'worktree', 'pub fn source() -> u8 { 1 }\n')
            first = runner.cargo_compatibility_identity(backend)
            (backend / 'Cargo.lock').write_bytes(b'version = 4\n# compatible graph changed\n')
            after_lock_change = runner.cargo_compatibility_identity(backend)
            self.assertNotEqual(first, after_lock_change)
            (backend / 'rust-toolchain.toml').write_bytes(b'[toolchain]\nchannel = "2.0.0"\n')
            self.assertNotEqual(after_lock_change, runner.cargo_compatibility_identity(backend))

    def test_source_change_after_build_blocks_probe_spawn(self):
        """Source identity phải khớp receipt đến sát thời điểm spawn binary."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = self._write_backend(Path(temporary) / 'worktree', 'pub fn source() -> u8 { 1 }\n')
            lock_digest = runner.cargo_lock_sha256(backend)
            source_digest = runner.cargo_source_identity(backend)
            runner.validate_cargo_source_identity(lock_digest, source_digest, backend)
            source = backend / 'crates/domain/src/lib.rs'
            source.write_text('pub fn source() -> u8 { 2 }\n', encoding='utf-8')
            with self.assertRaisesRegex(ProbeError, 'PROBE_CARGO_SOURCE_CHANGED'):
                runner.validate_cargo_source_identity(lock_digest, source_digest, backend)

    def test_embedded_contract_change_after_build_blocks_probe_spawn(self):
        """Contract ngoài backend được hash vì auth source nhúng file bằng include_str!."""
        with tempfile.TemporaryDirectory() as temporary:
            worktree = Path(temporary) / 'worktree'
            backend = self._write_backend(worktree, 'pub fn source() -> u8 { 1 }\n')
            lock_digest = runner.cargo_lock_sha256(backend)
            source_digest = runner.cargo_source_identity(backend)
            contract = worktree / 'contracts' / 'openapi' / 'auth.v1.json'
            contract.write_bytes(b'{"schema":2}\n')
            with self.assertRaisesRegex(ProbeError, 'PROBE_CARGO_SOURCE_CHANGED'):
                runner.validate_cargo_source_identity(lock_digest, source_digest, backend)

    def test_build_environment_is_allowlisted_and_uses_one_job(self):
        """Child environment giữ đủ toolchain nhưng không nhận biến parent tự do."""
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            target = directory / 'target'
            environment = runner.cargo_build_environment(
                target, directory, Path(r'C:\Windows'), Path(r'C:\msys64\ucrt64\bin'),
                directory / 'cargo-home', directory / 'rustup-home',
            )
        self.assertEqual(set(environment), {
            'SystemRoot', 'TEMP', 'TMP', 'PATH', 'CARGO_HOME', 'RUSTUP_HOME',
            'CARGO_TARGET_DIR', 'CARGO_BUILD_JOBS', 'CARGO_NET_OFFLINE',
        })
        self.assertEqual(environment['CARGO_BUILD_JOBS'], '1')
        self.assertEqual(environment['CARGO_NET_OFFLINE'], 'true')
        self.assertIn('--locked', runner.BUILD)
        self.assertIn('--offline', runner.BUILD)

    def test_reparse_components_are_rejected_using_temporary_symlink(self):
        """Kiểm tra reparse guard bằng symlink tạm, không chạm shared cache."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / 'cache'
            root.mkdir()
            runner.assert_no_reparse_components(root)
            link = Path(temporary) / 'cache-link'
            try:
                link.symlink_to(root, target_is_directory=True)
            except (NotImplementedError, OSError):
                self.skipTest('Directory symlink creation is unavailable')
            with self.assertRaisesRegex(ProbeError, 'SHARED_CARGO_CACHE_REPARSE'):
                runner.assert_no_reparse_components(link)

    def test_nested_reparse_point_is_rejected_without_following_or_deleting_target(self):
        """Junction lồng nhau bị từ chối mà không đi theo hoặc xóa target đích.

        Output: file sentinel bên ngoài còn nguyên sau preflight cache.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / 'cache'
            nested = root / 'build' / 'fingerprints'
            nested.mkdir(parents=True)
            outside = base / 'outside'
            outside.mkdir()
            sentinel = outside / 'sentinel.txt'
            sentinel.write_text('preserve', encoding='utf-8')
            junction = nested / 'redirect'
            if not _create_test_junction(junction, outside):
                self.skipTest('Directory junction creation is unavailable')
            try:
                with self.assertRaisesRegex(ProbeError, 'SHARED_CARGO_CACHE_REPARSE'):
                    runner.assert_no_reparse_tree(root)
                self.assertEqual(sentinel.read_text(encoding='utf-8'), 'preserve')
            finally:
                junction.rmdir()

    def test_exact_gnu_binary_path_and_hash(self):
        """SHA-256 chỉ đọc executable đúng trong thư mục GNU/debug."""
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary)
            binary = runner.repository_probe_binary_path(target)
            self.assertEqual(binary, target / runner.TARGET / 'debug' / 'repository-probe.exe')
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b'repository-probe test artifact')
            self.assertEqual(
                runner.repository_probe_binary_sha256(target),
                hashlib.sha256(b'repository-probe test artifact').hexdigest(),
            )

    def test_shared_artifact_is_copied_to_private_run_binary(self):
        """Bản sao executable giữ nguyên bytes sau khi output cache dùng chung đổi.

        Output: hash và custody của file thuộc run độc lập với shared target.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            target = base / 'shared-target'
            cargo_binary = runner.repository_probe_binary_path(target)
            cargo_binary.parent.mkdir(parents=True)
            cargo_binary.write_bytes(b'current cargo output')
            owner = base / 'run'
            destination = runner.owned_repository_probe_binary_path(owner, 'a' * 64, 'b' * 64)
            digest = runner.copy_repository_probe_binary(cargo_binary, destination)
            runner.validate_repository_probe_binary(destination, target, digest, destination)
            cargo_binary.write_bytes(b'other checkout output')
            runner.validate_repository_probe_binary(destination, target, digest, destination)
            destination.write_bytes(b'replaced owned output')
            with self.assertRaisesRegex(ProbeError, 'PROBE_BINARY_CHANGED'):
                runner.validate_repository_probe_binary(destination, target, digest, destination)

    def test_binary_identity_is_rechecked_before_probe_spawn(self):
        """Phát hiện executable bị thay bytes sau build trước khi probe chạy."""
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary)
            binary = runner.repository_probe_binary_path(target)
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b'repository-probe artifact')
            digest = runner.repository_probe_binary_sha256(target)
            runner.validate_repository_probe_binary(binary, target, digest)
            binary.write_bytes(b'replaced artifact')
            with self.assertRaisesRegex(ProbeError, 'PROBE_BINARY_CHANGED'):
                runner.validate_repository_probe_binary(binary, target, digest)

    def test_lockfile_fingerprint_tracks_current_checkout(self):
        """Lockfile digest thay đổi khi source lock thay đổi, không gọi Cargo."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = Path(temporary) / 'backend'
            backend.mkdir()
            lockfile = backend / 'Cargo.lock'
            lockfile.write_bytes(b'locked-source-a')
            first = runner.cargo_lock_sha256(backend)
            lockfile.write_bytes(b'locked-source-b')
            self.assertNotEqual(first, runner.cargo_lock_sha256(backend))

    def test_run_cleanup_preserves_external_cache_files(self):
        """Cleanup xóa file thuộc run nhưng giữ nguyên artifact ngoài custody.

        Output: cache dùng chung và marker bên ngoài không bị runner xóa.
        """
        with tempfile.TemporaryDirectory() as run_temp, tempfile.TemporaryDirectory() as cache_temp:
            directory = Path(run_temp).resolve()
            cache = Path(cache_temp).resolve()
            (directory / 'target').mkdir()
            (directory / 'docker').mkdir()
            checkout_id, source_id = 'a' * 64, 'b' * 64
            owned = runner.owned_repository_probe_binary_path(directory, checkout_id, source_id)
            owned.parent.mkdir(parents=True, exist_ok=True)
            owned.write_bytes(b'run-owned executable')
            sentinel = cache / 'artifact.bin'
            sentinel.write_bytes(b'preserved cache data')
            receipt = SimpleNamespace(
                path=directory / 'custody.json',
                data={
                    'binaryCustody': 'run-owned-copy',
                    'cargoCheckoutId': checkout_id,
                    'cargoSourceSha256': source_id,
                },
            )

            runner.remove_work_files(directory, receipt)

            self.assertFalse((directory / 'target').exists())
            self.assertFalse((directory / 'docker').exists())
            self.assertFalse(owned.exists())
            self.assertFalse((directory / 'owned-binaries').exists())
            self.assertEqual(sentinel.read_bytes(), b'preserved cache data')

class CleanupTests(unittest.IsolatedAsyncioTestCase):
    # Ownership role chưa xác nhận phải giữ container nguyên và ghi trạng thái retained.
    async def test_role_proof_failure_retains_container(self):
        receipt = SimpleNamespace(data={'process': 'reaped'}, record=Mock())
        database = SimpleNamespace(remove_role=Mock(side_effect=ProbeError('ROLE_ID_UNPROVEN')))
        container = SimpleNamespace(identity='a' * 64, remove=Mock())
        with self.assertRaisesRegex(ProbeError, '^CUSTODY_RETAINED$'):
            await runner.cleanup(receipt, None, database, container)
        container.remove.assert_not_called()
        receipt.record.assert_called_once_with(cleanup='retained', cleanupError='ROLE_ID_UNPROVEN')

    # Spawn pending không chứng minh process đã thoát, vì vậy chưa được thu hồi role/container.
    async def test_process_pending_stops_role_and_container_cleanup(self):
        receipt = SimpleNamespace(data={'process': 'spawnPending'}, record=Mock())
        database = SimpleNamespace(remove_role=Mock())
        container = SimpleNamespace(identity='a' * 64, remove=Mock())
        with self.assertRaisesRegex(ProbeError, '^CUSTODY_RETAINED$'):
            await runner.cleanup(receipt, None, database, container)
        database.remove_role.assert_not_called()
        container.remove.assert_not_called()


class SetupCancellationTests(unittest.IsolatedAsyncioTestCase):
    # Mô phỏng Ctrl+C đang chờ sau I/O đồng bộ; cleanup vẫn dùng danh tính đã ghi của bước hiện tại.
    async def test_pending_cancel_stops_next_setup_step(self):
        for stage in ('build', 'create', 'seed'):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as temp:
                with (
                    patch.object(runner, 'tool_environment', return_value=({}, None, None)),
                    patch.object(runner, 'Docker'),
                    patch.object(runner, 'DatabaseContainer', autospec=True) as container_factory,
                    patch.object(runner, 'ProbeDatabase', autospec=True) as database_factory,
                    patch.object(runner, 'Bridge', autospec=True) as bridge_factory,
                    patch.object(runner, 'build_binary') as build,
                    patch.object(runner, 'run_template'),
                ):
                    container = container_factory.return_value
                    database = database_factory.return_value
                    container.identity = None
                    bridge_factory.return_value.failed = False
                    bridge_factory.return_value.port = 1
                    receipt = SimpleNamespace(data={'process': 'notStarted', 'container': 'notAttempted'}, record=Mock())

                    # Bước create công bố full ID trước khi trình điều khiển gặp checkpoint tiếp theo.
                    def create_container(*_):
                        container.identity = 'a' * 64
                        if stage == 'create':
                            asyncio.current_task().cancel()

                    # Mô phỏng yêu cầu hủy đúng lúc build hoặc seed đồng bộ hoàn tất.
                    def request_cancel(*_):
                        asyncio.current_task().cancel()

                    container.create.side_effect = create_container
                    if stage == 'build':
                        build.side_effect = request_cancel
                    elif stage == 'seed':
                        database.seed.side_effect = request_cancel
                    task = asyncio.create_task(runner.exercise(Path(temp), receipt, 'run', {'password': ''}, ['workspace'], ''))
                    with self.assertRaises(asyncio.CancelledError):
                        await task

                    database.provision.assert_not_called()
                    bridge_factory.assert_not_called()
                    database.remove_role.assert_called_once_with()
                    receipt.record.assert_called_with(cleanup='verified')
                    if stage == 'build':
                        container.create.assert_not_called()
                        container.remove.assert_not_called()
                    elif stage == 'create':
                        container.start.assert_not_called()
                        database.bootstrap.assert_not_called()
                        container.remove.assert_called_once_with()
                    else:
                        container.remove.assert_called_once_with()

    # Image đã xác nhận nhưng container chưa được tạo khi cancellation tới trong preflight Docker.
    async def test_cancel_during_image_preflight_skips_create(self):
        # Trả digest hợp lệ để chỉ checkpoint mới chặn lệnh create tiếp theo.
        def image_readback(*_):
            asyncio.current_task().cancel()
            return 'sha256:' + 'a' * 64

        docker = Mock()
        docker.run.side_effect = image_readback
        receipt = Mock()
        container = runner.DatabaseContainer(docker, receipt, 'run', '')
        with self.assertRaises(asyncio.CancelledError):
            await asyncio.create_task(container.create())
        docker.run.assert_called_once_with('PINNED_IMAGE_UNAVAILABLE', 'image', 'inspect', '--format', '{{.Id}}', runner.IMAGE)
        receipt.record.assert_not_called()
        self.assertIsNone(container.identity)

    # Yêu cầu hủy sau initdb không được chạy bước ghi HBA hay khởi động PostgreSQL kế tiếp.
    async def test_cancel_after_initdb_skips_next_bootstrap_command(self):
        # Giữ lệnh initdb đồng bộ như thật để cancellation chỉ tới ở ranh giới bootstrap.
        def finish_initdb(*_, **_options):
            asyncio.current_task().cancel()

        container = Mock(identity='a' * 64, run_id='run')
        container.docker.run.side_effect = finish_initdb
        database = runner.ProbeDatabase(container, Mock())
        with self.assertRaises(asyncio.CancelledError):
            await asyncio.create_task(database.bootstrap(Path('unused')))
        self.assertEqual([call.args[0] for call in container.docker.run.call_args_list], ['POSTGRES_INITDB'])

    # Hủy trong lúc cleanup đang chờ I/O vẫn phải đợi cleanup hoàn tất và truyền cancellation cho caller.
    async def test_cancel_during_cleanup_waits_for_owned_teardown(self):
        entered = asyncio.Event()
        release = asyncio.Event()
        finished = asyncio.Event()

        # Dùng event để giữ đúng thời điểm cleanup, không dựa vào thời gian thực.
        async def controlled_cleanup(*_):
            entered.set()
            await release.wait()
            finished.set()

        with (
            tempfile.TemporaryDirectory() as temp,
            patch.object(runner, 'tool_environment', return_value=({}, None, None)),
            patch.object(runner, 'Docker'),
            patch.object(runner, 'DatabaseContainer'),
            patch.object(runner, 'ProbeDatabase'),
            patch.object(runner, 'build_binary', side_effect=ProbeError('TEST_BUILD_FAILED')),
            patch.object(runner, 'cleanup', side_effect=controlled_cleanup),
        ):
            task = asyncio.create_task(runner.exercise(Path(temp), Mock(), 'run', {}, [], ''))
            await asyncio.wait_for(entered.wait(), timeout=5)
            task.cancel()
            await asyncio.sleep(0)
            release.set()
            with self.assertRaises(asyncio.CancelledError):
                await task
            self.assertTrue(finished.is_set())


class TerminalReceiptTests(unittest.TestCase):
    # Lỗi xóa target phải ghi terminal failure mà vẫn giữ độc lập proof của tài nguyên đã dọn.
    def test_work_file_deletion_failure_persists_terminal_receipt(self):
        proof = {'cleanup': 'verified', 'container': 'absentByIdNameLabel', 'role': 'absentByNameOidMarker',
                 'process': 'reaped', 'bridge': 'relaysReapedPortClosed', 'activeDockerExecs': 0}

        for execution_error in (None, 'TEST_PROBE_FAILED'):
            with self.subTest(execution_error=execution_error), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp).resolve()
                target = directory / 'target'
                target.mkdir()

                # Ghi proof thực vào journal trước khi mô phỏng lỗi filesystem ở đường CLI.
                async def completed_run(_directory, receipt, *_):
                    receipt.record(**proof)
                    if execution_error:
                        raise ProbeError(execution_error)

                with (
                    patch.object(runner.tempfile, 'mkdtemp', return_value=str(directory)),
                    patch.object(runner, 'exercise', side_effect=completed_run),
                    patch.object(runner.shutil, 'rmtree', side_effect=PermissionError) as remove_tree,
                    patch('sys.stdout', new_callable=io.StringIO) as output,
                ):
                    self.assertEqual(runner.main(['--disposable', '--phase', 'template']), 1)

                remove_tree.assert_called_once_with(target)
                self.assertTrue(target.is_dir())
                result = json.loads((directory / 'custody.json').read_text(encoding='utf-8'))
                self.assertEqual({name: result[name] for name in proof}, proof)
                self.assertEqual(result['workFilesCleanup'], 'retained')
                self.assertEqual(result['workFilesCleanupError'], 'WORK_FILE_CLEANUP_IO')
                self.assertEqual(result['result'], 'failed')
                self.assertEqual(result['error'], execution_error or 'WORK_FILE_CLEANUP_IO')
                self.assertEqual(json.loads(output.getvalue())['error'], result['error'])


if __name__ == '__main__':
    unittest.main()
