"""Kiểm tra ACL, identity runtime và ownership của runner integrated lab."""

import base64
import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import run_integrated_lab as integrated
import run_local as launcher


def _create_test_junction(link, target):
    """Tạo junction Windows trong temp test, không chạm vào shared cache.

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


class IntegratedAclTests(unittest.TestCase):
    """Giữ role opt-in theo cột và buộc catalog readback khớp allowlist."""

    def test_publish_acl_adds_only_approved_snapshot_and_child_columns(self):
        """Chỉ cấp INSERT cần thiết cho snapshot/children, không cấp custody hay mutation.

        Output: xác nhận SQL GRANT giữ nguyên allowlist publish đã duyệt.
        """
        statements = integrated.integrated_grants_sql().splitlines()
        expected = (
            'GRANT SELECT (workspace_id, template_version_id, template_id, version_number, name, model, '
            'published_at, published_by_user_id, content_digest, source_revision) '
            'ON TABLE public.template_versions TO iot_repository_probe;',
            'GRANT INSERT (workspace_id, template_version_id, template_id, version_number, name, model, '
            'published_at, published_by_user_id, content_digest, source_revision) '
            'ON TABLE public.template_versions TO iot_repository_probe;',
            'GRANT INSERT (workspace_id, template_version_id, stream_key, display_name, data_type, direction, '
            'channel_kind, unit, min_value, max_value, string_max_length, default_value) '
            'ON TABLE public.datastream_definitions TO iot_repository_probe;',
            'GRANT INSERT (workspace_id, template_version_id, stream_key, enum_value) '
            'ON TABLE public.datastream_enum_values TO iot_repository_probe;',
            'GRANT INSERT (workspace_id, template_version_id, stream_key, command_type, safe_value) '
            'ON TABLE public.datastream_capabilities TO iot_repository_probe;',
        )
        for statement in expected:
            with self.subTest(statement=statement):
                self.assertIn(statement, statements)
        immutable_tables = (
            'template_versions', 'datastream_definitions',
            'datastream_enum_values', 'datastream_capabilities',
        )
        for table in immutable_tables:
            self.assertFalse(any(
                statement.startswith(('GRANT UPDATE ', 'GRANT DELETE '))
                and f'public.{table}' in statement for statement in statements
            ))
            self.assertNotIn(table, integrated.DRAFT_DELETE_TABLES)
        self.assertFalse(any(
            'publication_transaction_id' in statement or 'publication_cluster_id' in statement
            for statement in statements
        ))

    def test_overlay_does_not_grant_devices_update_secrets_or_extra_routines(self):
        """Overlay không cấp devices UPDATE, secret columns hoặc routine ngoài scope."""
        statement = integrated.integrated_grants_sql()
        self.assertIn('GRANT SELECT (workspace_id, device_id, credential_generation, credential_state) '
                      'ON TABLE public.device_credentials TO iot_repository_probe;', statement)
        self.assertIn('GRANT SELECT (workspace_id, actor_user_id, provisioning_operation_id, device_id, '
                      'delivery_channel, state, delivery_status, expires_at, claimed_at, error_code, retry_count) '
                      'ON TABLE public.provisioning_operations TO iot_repository_probe;', statement)
        self.assertIn('GRANT DELETE ON TABLE public.template_draft_streams TO iot_repository_probe;', statement)
        self.assertNotIn('UPDATE ON TABLE public.devices', statement)
        self.assertNotIn('secret_ciphertext', statement)
        self.assertNotIn('encryption_key_reference', statement)
        self.assertNotIn('verifier_digest', statement)
        self.assertNotIn('GRANT EXECUTE', statement)
        self.assertNotIn('template_versions (', statement)

    def test_catalog_readback_rejects_any_unapproved_column_grant(self):
        """Catalog readback phải fail khi phát hiện thêm privilege ngoài allowlist."""
        rows = []
        for table, grants in integrated.COLUMN_PRIVILEGES.items():
            columns = set().union(*(set(values) for values in grants.values()))
            for column in sorted(columns):
                expected = {privilege for privilege, values in grants.items() if column in values}
                bits = ['t' if privilege in expected else 'f' for privilege in ('SELECT', 'INSERT', 'UPDATE')]
                rows.append('|'.join((table, column, *bits)))
        rows.extend((
            'device_credentials|verifier_digest|f|f|f',
            'provisioning_operations|secret_ciphertext|f|f|f',
            'provisioning_operations|encryption_key_reference|f|f|f',
            'template_versions|publication_transaction_id|f|f|f',
            'template_versions|publication_cluster_id|f|f|f',
            'devices|description|f|f|t',
        ))
        database = SimpleNamespace(
            ADMIN='iot_lab_owner',
            sql=MagicMock(side_effect=[
                SimpleNamespace(stdout='\n'.join(rows)),
                SimpleNamespace(stdout='|'.join('t' if table in integrated.DRAFT_DELETE_TABLES else 'f'
                                                for table in integrated.FEATURE_TABLES)),
            ]),
        )
        with self.assertRaisesRegex(
                RuntimeError,
                '^INTEGRATED_LAB_ACL_MISMATCH:devices\\.description:expected=NONE:actual=UPDATE$'):
            integrated.verify_effective_acl(database)

    def test_catalog_readback_accepts_only_the_declared_column_policy(self):
        """Catalog readback chấp nhận đúng column, table, schema và routine policy."""
        rows = []
        for table, grants in integrated.COLUMN_PRIVILEGES.items():
            columns = set().union(*(set(values) for values in grants.values()))
            for column in sorted(columns):
                expected = {privilege for privilege, values in grants.items() if column in values}
                bits = ['t' if privilege in expected else 'f' for privilege in ('SELECT', 'INSERT', 'UPDATE')]
                rows.append('|'.join((table, column, *bits)))
        rows.extend((
            'device_credentials|verifier_digest|f|f|f',
            'device_credentials|credential_identifier|f|f|f',
            'provisioning_operations|secret_ciphertext|f|f|f',
            'provisioning_operations|encryption_key_reference|f|f|f',
            'template_versions|publication_transaction_id|f|f|f',
            'template_versions|publication_cluster_id|f|f|f',
            'devices|description|f|f|f',
        ))
        database = SimpleNamespace(
            ADMIN='iot_lab_owner',
            sql=MagicMock(side_effect=[
                SimpleNamespace(stdout='\n'.join(rows)),
                SimpleNamespace(stdout='|'.join('t' if table in integrated.DRAFT_DELETE_TABLES else 'f'
                                                for table in integrated.FEATURE_TABLES)),
                SimpleNamespace(stdout='t|f|t|f|f|f|t|t|0|0|0|0|t|t'),
            ]),
        )
        evidence = integrated.verify_effective_acl(database)
        self.assertEqual(evidence['columnPrivilegesReadBack'], len(rows))
        self.assertEqual(evidence['unapprovedRoutineExecute'], 0)
        self.assertIn('template_versions|source_revision|t|t|f', rows)
        self.assertIn('template_versions|publication_transaction_id|f|f|f', rows)
        self.assertIn('template_versions|publication_cluster_id|f|f|f', rows)
        boundary_query = database.sql.call_args_list[2].args[0]
        self.assertIn('public.assert_workspace_capable_admin(uuid)', boundary_query)
        self.assertIn('public.consume_websocket_ticket(bytea)', boundary_query)

    def test_readback_rejects_source_revision_update_and_publication_custody_reads(self):
        """Readback chỉ cho source_revision SELECT/INSERT và giấu cột custody publish.

        Output: từng quyền UPDATE/SELECT/INSERT không duyệt đều bị từ chối.
        """
        rows = []
        for table, grants in integrated.COLUMN_PRIVILEGES.items():
            columns = set().union(*(set(values) for values in grants.values()))
            for column in sorted(columns):
                expected = {privilege for privilege, values in grants.items() if column in values}
                bits = ['t' if privilege in expected else 'f' for privilege in ('SELECT', 'INSERT', 'UPDATE')]
                rows.append('|'.join((table, column, *bits)))
        rows.extend((
            'template_versions|publication_transaction_id|f|f|f',
            'template_versions|publication_cluster_id|f|f|f',
        ))
        rows.extend((
            'device_credentials|verifier_digest|f|f|f',
            'device_credentials|credential_identifier|f|f|f',
            'provisioning_operations|secret_ciphertext|f|f|f',
            'provisioning_operations|encryption_key_reference|f|f|f',
            'devices|description|f|f|f',
        ))
        invalid_rows = (
            (
                'template_versions|source_revision|t|t|t',
                r'^INTEGRATED_LAB_ACL_MISMATCH:template_versions\.source_revision:'
                r'expected=INSERT,SELECT:actual=INSERT,SELECT,UPDATE$',
            ),
            (
                'template_versions|publication_transaction_id|t|f|f',
                r'^INTEGRATED_LAB_ACL_MISMATCH:template_versions\.publication_transaction_id:'
                r'expected=NONE:actual=SELECT$',
            ),
            (
                'template_versions|publication_cluster_id|f|t|f',
                r'^INTEGRATED_LAB_ACL_MISMATCH:template_versions\.publication_cluster_id:'
                r'expected=NONE:actual=INSERT$',
            ),
        )
        for invalid, message in invalid_rows:
            changed_rows = [row for row in rows if row.split('|')[:2] != invalid.split('|')[:2]]
            changed_rows.append(invalid)
            database = SimpleNamespace(
                ADMIN='iot_lab_owner',
                sql=MagicMock(return_value=SimpleNamespace(stdout='\n'.join(changed_rows))),
            )
            with self.subTest(invalid=invalid), self.assertRaisesRegex(RuntimeError, message):
                integrated.verify_effective_acl(database)

    def test_readback_rejects_update_and_delete_on_immutable_publish_tables(self):
        """Catalog từ chối UPDATE/DELETE trên snapshot và cả ba nhóm bảng con bất biến.

        Output: quyền thêm trái allowlist bị verify_effective_acl từ chối.
        """
        rows = []
        for table, grants in integrated.COLUMN_PRIVILEGES.items():
            columns = set().union(*(set(values) for values in grants.values()))
            for column in sorted(columns):
                expected = {privilege for privilege, values in grants.items() if column in values}
                bits = ['t' if privilege in expected else 'f' for privilege in ('SELECT', 'INSERT', 'UPDATE')]
                rows.append('|'.join((table, column, *bits)))
        rows.extend((
            'template_versions|publication_transaction_id|f|f|f',
            'template_versions|publication_cluster_id|f|f|f',
            'device_credentials|verifier_digest|f|f|f',
            'provisioning_operations|secret_ciphertext|f|f|f',
        ))

        immutable_tables = (
            'template_versions', 'datastream_definitions',
            'datastream_enum_values', 'datastream_capabilities',
        )
        for table in immutable_tables:
            column = next(column for column in integrated.COLUMN_PRIVILEGES[table]['INSERT']
                          if column not in ('workspace_id', 'template_version_id'))
            changed_rows = [row for row in rows if row.split('|')[:2] != [table, column]]
            changed_rows.append(f'{table}|{column}|t|t|t')
            database = SimpleNamespace(
                ADMIN='iot_lab_owner',
                sql=MagicMock(return_value=SimpleNamespace(stdout='\n'.join(changed_rows))),
            )
            with self.subTest(table=table), self.assertRaisesRegex(
                    RuntimeError, f'^INTEGRATED_LAB_ACL_MISMATCH:{table}\\.{column}:'):
                integrated.verify_effective_acl(database)

        for table in immutable_tables:
            delete_bits = ['t' if feature == table else 't' if feature in integrated.DRAFT_DELETE_TABLES else 'f'
                           for feature in integrated.FEATURE_TABLES]
            database = SimpleNamespace(
                ADMIN='iot_lab_owner',
                sql=MagicMock(side_effect=[
                    SimpleNamespace(stdout='\n'.join(rows)),
                    SimpleNamespace(stdout='|'.join(delete_bits)),
                ]),
            )
            with self.subTest(table=table, privilege='DELETE'), self.assertRaisesRegex(
                    RuntimeError,
                    f'^INTEGRATED_LAB_ACL_DELETE:{table}:expected=NONE:actual=DELETE$'):
                integrated.verify_effective_acl(database)


class IntegratedFixtureTests(unittest.TestCase):
    """Fixture published và poll được seed riêng bằng owner đặc quyền của lab."""

    def test_published_parent_children_and_poll_pair_use_one_admin_transaction(self):
        """Parent/version/children/poll pair cùng nằm trong transaction fixture owner."""
        workspace_id = uuid4()
        database = SimpleNamespace(
            ADMIN='iot_lab_owner',
            sql=MagicMock(side_effect=[
                SimpleNamespace(stdout=str(workspace_id)),
                SimpleNamespace(stdout=str(uuid4())),
                SimpleNamespace(stdout='', returncode=0),
            ]),
        )
        run_id, admin_user_id = uuid4(), uuid4()
        fixture = integrated.seed_published_fixture(database, run_id, admin_user_id)
        self.assertEqual(fixture['workspaceId'], str(workspace_id))
        self.assertNotEqual(fixture['workspaceId'], fixture['userWorkspaceId'])
        self.assertTrue(fixture['pollDeviceSerial'].startswith('INT0508-POLL-'))
        first, second, third = database.sql.call_args_list
        self.assertEqual(first.kwargs['role'], 'iot_lab_owner')
        self.assertEqual(second.kwargs['role'], 'iot_lab_owner')
        self.assertIn("role='USER' AND status='ACTIVE'", second.args[0])
        statement = third.args[0]
        self.assertEqual(third.kwargs['role'], 'iot_lab_owner')
        self.assertTrue(statement.startswith('BEGIN;'))
        self.assertTrue(statement.rstrip().endswith('COMMIT;'))
        self.assertIn('INSERT INTO public.template_versions', statement)
        self.assertIn('INSERT INTO public.datastream_definitions', statement)
        self.assertIn('INSERT INTO public.datastream_capabilities', statement)
        self.assertIn('INSERT INTO public.device_credentials', statement)
        self.assertIn('INSERT INTO public.provisioning_operations', statement)
        self.assertIn(f"decode('{integrated.FIXTURE_CONTENT_DIGEST}','hex')", statement)
        self.assertIn("transaction_timestamp()+interval '10 minutes'", statement)
        self.assertIn("decode(repeat('00',32),'hex')", statement)
        self.assertNotIn('secret_ciphertext,', statement)
        self.assertNotIn('encryption_key_reference,', statement)
        self.assertNotIn('CREATE ROLE', statement)
        self.assertNotIn('GRANT ', statement)
        self.assertNotIn(launcher.ROLE, statement)
        self.assertNotIn('noninitiator', statement.lower())
        self.assertIsNone(fixture['secretCiphertext'])
        self.assertEqual(fixture['broker'], 'NOT_CONFIGURED')

    def test_denial_mode_seeds_only_the_run_owned_noninitiator_membership_pair(self):
        """Actor A Admin mới và grant hiện hành được seed cùng transaction bởi owner disposable."""
        workspace_id = uuid4()
        noninitiator_id = uuid4()
        database = SimpleNamespace(
            ADMIN='iot_lab_owner',
            sql=MagicMock(side_effect=[
                SimpleNamespace(stdout=str(workspace_id)),
                SimpleNamespace(stdout=str(uuid4())),
                SimpleNamespace(stdout='', returncode=0),
            ]),
        )
        fixture = integrated.seed_published_fixture(
            database, uuid4(), uuid4(), denial_smoke=True,
            noninitiator_user_id=noninitiator_id,
        )
        statement = database.sql.call_args.args[0]
        self.assertTrue(statement.startswith('BEGIN;'))
        self.assertTrue(statement.rstrip().endswith('COMMIT;'))
        self.assertIn(
            f"VALUES('{workspace_id}','{noninitiator_id}','ADMIN',1);", statement
        )
        self.assertIn(
            f"VALUES('{workspace_id}','{noninitiator_id}',1);", statement
        )
        self.assertEqual(fixture['noninitiatorUserId'], str(noninitiator_id))
        self.assertEqual(database.sql.call_args.kwargs['role'], 'iot_lab_owner')
        self.assertNotIn('GRANT ', statement)
        self.assertNotIn(launcher.ROLE, statement)

    def test_public_defaults_are_removed_only_from_the_disposable_database(self):
        """Thu hồi default PUBLIC qua đúng admin và database disposable."""
        database = SimpleNamespace(ADMIN='iot_lab_owner', sql=MagicMock())
        integrated.restrict_disposable_public_defaults(database)
        statement = database.sql.call_args.args[0]
        self.assertIn('REVOKE CONNECT, TEMPORARY ON DATABASE iot_platform_lab FROM PUBLIC;', statement)
        self.assertIn('REVOKE ALL ON SCHEMA public FROM PUBLIC;', statement)
        self.assertIn('REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;', statement)
        self.assertEqual(database.sql.call_args.kwargs, {
            'role': 'iot_lab_owner', 'database': 'iot_platform_lab',
        })


class IntegratedAttestationTests(unittest.TestCase):
    """Từ chối marker nếu binary không chứng minh đúng identity PgPool runtime."""

    def test_pool_marker_requires_exact_role_database_and_positive_pid(self):
        """Marker yêu cầu role, database và backend PID khớp hoàn toàn."""
        attestation = launcher.parse_integrated_role_attestation(
            'AUTH_LAB_ROLE_ATTESTED|iot_repository_probe|iot_repository_probe|iot_platform_lab|1234'
        )
        self.assertEqual(attestation, {
            'currentUser': 'iot_repository_probe',
            'sessionUser': 'iot_repository_probe',
            'database': 'iot_platform_lab',
            'backendPid': 1234,
        })
        for invalid in (
                'AUTH_LAB_ROLE_ATTESTED|postgres|iot_repository_probe|iot_platform_lab|1234',
                'AUTH_LAB_ROLE_ATTESTED|iot_repository_probe|iot_repository_probe|other_db|1234',
                'AUTH_LAB_ROLE_ATTESTED|iot_repository_probe|iot_repository_probe|iot_platform_lab|0',
        ):
            with self.subTest(invalid=invalid):
                with self.assertRaises(ValueError):
                    launcher.parse_integrated_role_attestation(invalid)

    def test_denial_marker_requires_exact_states_rollback_and_same_backend(self):
        """Marker SQLSTATE cố định phải khớp PID backend đã attest."""
        role = {'backendPid': 4321}
        marker = (
            'AUTH_LAB_DENIAL_ACL_PASS|42501|42501|ROLLBACKS_CONFIRMED|'
            'ZERO_ROW_CONTROLS_CONFIRMED|4321'
        )
        self.assertEqual(launcher.parse_integrated_denial_attestation(marker, role), {
            'excludedColumnSqlstate': '42501',
            'snapshotWriteSqlstate': '42501',
            'rollbacksConfirmed': True,
            'zeroRowControlsConfirmed': True,
            'backendPid': 4321,
        })
        for invalid in (
                marker.replace('|42501|42501|', '|42501|23505|'),
                marker.replace('|ROLLBACKS_CONFIRMED|', '|ROLLBACK_UNCONFIRMED|'),
                marker.replace('|4321', '|9999'),
                marker + '|extra',
        ):
            with self.subTest(invalid=invalid):
                with self.assertRaises(ValueError):
                    launcher.parse_integrated_denial_attestation(invalid, role)


class IntegratedBuildEnvironmentTests(unittest.TestCase):
    """Build Cargo chỉ nhận environment cần cho toolchain cố định và output riêng."""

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

    def test_build_environment_does_not_copy_ambient_variables(self):
        """Biến môi trường ngoài allowlist không được truyền vào compiler process."""
        target = AUTH_ROOT.parent / 'integrated-target-test'
        with patch.dict(os.environ, {
                'CARGO_HOME': str(AUTH_ROOT / 'cargo-home'),
                'RUSTUP_HOME': str(AUTH_ROOT / 'rustup-home'),
                'AIMS_SHARED_CARGO_TARGET_DIR': 'C:/ao-cargo-target',
                'INT0508_UNAPPROVED_TEST_SECRET': 'not-forwarded',
        }):
            environment = integrated.integrated_build_environment(target)
        self.assertNotIn('INT0508_UNAPPROVED_TEST_SECRET', environment)
        self.assertNotIn('AIMS_SHARED_CARGO_TARGET_DIR', environment)
        self.assertEqual(environment['CARGO_TARGET_DIR'], str(target))
        self.assertEqual(environment['CARGO_NET_OFFLINE'], 'true')
        self.assertEqual(environment['CARGO_BUILD_JOBS'], '1')
        self.assertIn('PATH', environment)
        self.assertNotIn('not-forwarded', environment['PATH'])

    def test_shared_cache_bucket_is_stable_across_compatible_worktrees(self):
        """Xác nhận hai worktree tương thích dùng chung bucket dù khác checkout và mã nguồn."""
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            first_root = base / 'worktree-a'
            second_root = base / 'worktree-b'
            first_backend = self._write_backend(first_root, 'pub fn source() -> u8 { 1 }\n')
            second_backend = self._write_backend(second_root, 'pub fn source() -> u8 { 1 }\n')
            first = integrated.shared_cargo_target_path('C:/ao-cargo-target', first_backend)
            second = integrated.shared_cargo_target_path('C:\\ao-cargo-target', second_backend)
            self.assertEqual(first, second)
            self.assertEqual(first.parent, Path(r'C:\ao-cargo-target') / integrated.CARGO_SHARED_CACHE_PROJECT)
            self.assertTrue(integrated.is_shared_cargo_target(first, first_backend))
            invalid_bucket = first.parent / (f'{integrated.CARGO_TARGET}-' + '0' * 64)
            with self.assertRaisesRegex(RuntimeError, 'CARGO_CACHE_PATH'):
                integrated.is_shared_cargo_target(invalid_bucket, first_backend)
            self.assertEqual(
                first.name,
                f'{integrated.CARGO_TARGET}-{integrated.cargo_compatibility_identity(first_backend)}',
            )
            self.assertNotEqual(
                integrated.cargo_checkout_identity(first_root),
                integrated.cargo_checkout_identity(second_root),
            )
            self.assertEqual(
                integrated.cargo_source_identity(first_backend),
                integrated.cargo_source_identity(second_backend),
            )
            (second_backend / 'crates/domain/src/lib.rs').write_text(
                'pub fn source() -> u8 { 2 }\n', encoding='utf-8',
            )
            self.assertNotEqual(
                integrated.cargo_source_identity(first_backend),
                integrated.cargo_source_identity(second_backend),
            )
            self.assertEqual(
                integrated.cargo_compatibility_identity(first_backend),
                integrated.cargo_compatibility_identity(second_backend),
            )
            self.assertIsNone(integrated.shared_cargo_target_path(None, first_backend))
            invalid_target = base / 'arbitrary-target'
            with self.assertRaisesRegex(RuntimeError, 'CARGO_CACHE_PATH'):
                integrated.prepare_shared_cargo_target(invalid_target, first_backend)
            for invalid in ('C:/other-cache', 'C:/ao-cargo-target/../ao-cargo-target', r'\\server\share\cache', ''):
                with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                    integrated.shared_cargo_target_path(invalid, first_backend)

    def test_owned_binary_identity_tracks_checkout_and_a_b_a_source(self):
        """Thư mục run riêng giữ output A/B/A độc lập và metadata gắn với source identity.

        Output: mỗi checkout/source có path executable riêng, kể cả khi source quay lại A.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            first_root = base / 'worktree-a'
            first_backend = self._write_backend(first_root, 'pub fn source() -> u8 { 1 }\n')
            second_root = base / 'worktree-b'
            self._write_backend(second_root, 'pub fn source() -> u8 { 1 }\n')
            checkout_a = integrated.cargo_checkout_identity(first_root)
            source_a = integrated.cargo_source_identity(first_backend)
            path_a_first = integrated.owned_auth_lab_binary_path(
                base / 'run-a1', checkout_a, source_a,
            )
            other_checkout_path = integrated.owned_auth_lab_binary_path(
                base / 'run-other-checkout', integrated.cargo_checkout_identity(second_root), source_a,
            )
            source_file = first_backend / 'crates/domain/src/lib.rs'
            source_a_bytes = source_file.read_bytes()
            source_file.write_bytes(b'pub fn source() -> u8 { 2 }\n')
            source_b = integrated.cargo_source_identity(first_backend)
            path_b = integrated.owned_auth_lab_binary_path(base / 'run-b', checkout_a, source_b)
            source_file.write_bytes(source_a_bytes)
            path_a_again = integrated.owned_auth_lab_binary_path(
                base / 'run-a3', checkout_a, integrated.cargo_source_identity(first_backend),
            )
            self.assertEqual(source_a, integrated.cargo_source_identity(first_backend))
            self.assertEqual(path_a_first.name, path_a_again.name)
            self.assertNotEqual(path_a_first, path_a_again)
            self.assertNotEqual(path_a_first, path_b)
            self.assertNotEqual(path_a_first, other_checkout_path)

    def test_shared_cache_bucket_changes_when_compatibility_inputs_change(self):
        """Lockfile/toolchain thay đổi thì target chuyển sang bucket compatibility mới."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = self._write_backend(Path(temporary) / 'worktree', 'pub fn source() -> u8 { 1 }\n')
            first = integrated.cargo_compatibility_identity(backend)
            (backend / 'Cargo.lock').write_bytes(b'version = 4\n# compatible graph changed\n')
            after_lock_change = integrated.cargo_compatibility_identity(backend)
            self.assertNotEqual(first, after_lock_change)
            (backend / 'rust-toolchain.toml').write_bytes(b'[toolchain]\nchannel = "2.0.0"\n')
            self.assertNotEqual(after_lock_change, integrated.cargo_compatibility_identity(backend))

    def test_source_change_after_build_blocks_binary_use(self):
        """Source identity phải còn nguyên cả sau build và trước khi executable chạy."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = self._write_backend(Path(temporary) / 'worktree', 'pub fn source() -> u8 { 1 }\n')
            lock_digest = integrated.cargo_lock_sha256(backend)
            source_digest = integrated.cargo_source_identity(backend)
            integrated.validate_cargo_source_identity(lock_digest, source_digest, backend)
            source = backend / 'crates/domain/src/lib.rs'
            source.write_text('pub fn source() -> u8 { 2 }\n', encoding='utf-8')
            with self.assertRaisesRegex(RuntimeError, 'CARGO_SOURCE_CHANGED'):
                integrated.validate_cargo_source_identity(lock_digest, source_digest, backend)

    def test_embedded_contract_change_after_build_blocks_binary_use(self):
        """Contract ngoài backend được hash vì auth-lab nhúng file bằng include_str!."""
        with tempfile.TemporaryDirectory() as temporary:
            worktree = Path(temporary) / 'worktree'
            backend = self._write_backend(worktree, 'pub fn source() -> u8 { 1 }\n')
            lock_digest = integrated.cargo_lock_sha256(backend)
            source_digest = integrated.cargo_source_identity(backend)
            contract = worktree / 'contracts' / 'openapi' / 'auth.v1.json'
            contract.write_bytes(b'{"schema":2}\n')
            with self.assertRaisesRegex(RuntimeError, 'CARGO_SOURCE_CHANGED'):
                integrated.validate_cargo_source_identity(lock_digest, source_digest, backend)

    def test_reparse_components_are_rejected_without_touching_shared_cache(self):
        """Guard thử symlink thật trong temp, không truy cập root cache đã duyệt."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / 'cache'
            root.mkdir()
            integrated.assert_no_reparse_components(root)
            link = Path(temporary) / 'cache-link'
            try:
                link.symlink_to(root, target_is_directory=True)
            except (NotImplementedError, OSError):
                self.skipTest('Directory symlink creation is unavailable')
            with self.assertRaisesRegex(RuntimeError, 'CARGO_CACHE_REPARSE'):
                integrated.assert_no_reparse_components(link)

    def test_nested_reparse_point_is_rejected_without_following_or_deleting_target(self):
        """Từ chối junction lồng nhau mà không đi theo hoặc xóa target bên ngoài.

        Output: file sentinel ngoài cache còn nguyên sau khi scan fail-closed.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / 'cache'
            nested = root / 'debug' / 'fingerprints'
            nested.mkdir(parents=True)
            outside = base / 'outside'
            outside.mkdir()
            sentinel = outside / 'sentinel.txt'
            sentinel.write_text('preserve', encoding='utf-8')
            junction = nested / 'redirect'
            if not _create_test_junction(junction, outside):
                self.skipTest('Directory junction creation is unavailable')
            try:
                with self.assertRaisesRegex(RuntimeError, 'CARGO_CACHE_REPARSE'):
                    integrated.assert_no_reparse_tree(root)
                self.assertEqual(sentinel.read_text(encoding='utf-8'), 'preserve')
            finally:
                junction.rmdir()

    def test_exact_gnu_binary_path_and_hash(self):
        """Hash lấy từ file auth-lab chính xác dưới target GNU được chọn."""
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary)
            binary = integrated.auth_lab_binary_path(target)
            self.assertEqual(binary, target / 'x86_64-pc-windows-gnu' / 'debug' / 'auth-lab.exe')
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b'auth-lab test artifact')
            self.assertEqual(
                integrated.auth_lab_binary_sha256(target),
                hashlib.sha256(b'auth-lab test artifact').hexdigest(),
            )
        self.assertIn('--locked', integrated.INTEGRATED_CARGO_BUILD)
        self.assertIn('--offline', integrated.INTEGRATED_CARGO_BUILD)
        self.assertIn('--target', integrated.INTEGRATED_CARGO_BUILD)

    def test_shared_artifact_is_copied_to_private_run_binary(self):
        """Bản chạy riêng được hash độc lập với artifact trong target dùng chung.

        Output: thay đổi cache không thay đổi bytes executable thuộc run.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            target = base / 'shared-target'
            cargo_binary = integrated.auth_lab_binary_path(target)
            cargo_binary.parent.mkdir(parents=True)
            cargo_binary.write_bytes(b'current cargo output')
            owner = base / 'owned-run'
            destination = integrated.owned_auth_lab_binary_path(owner, 'a' * 64, 'b' * 64)
            digest = integrated.copy_auth_lab_binary(cargo_binary, destination)
            integrated.validate_auth_lab_binary(destination, target, digest, destination)
            with self.assertRaises(FileExistsError):
                integrated.copy_auth_lab_binary(cargo_binary, destination)
            self.assertEqual(destination.read_bytes(), b'current cargo output')
            cargo_binary.write_bytes(b'other checkout output')
            integrated.validate_auth_lab_binary(destination, target, digest, destination)
            destination.write_bytes(b'replaced owned output')
            with self.assertRaisesRegex(RuntimeError, 'BINARY_CHANGED'):
                integrated.validate_auth_lab_binary(destination, target, digest, destination)

    def test_owned_binary_cleanup_is_exact_and_retains_uncertain_child_output(self):
        """Cleanup chỉ xóa bản sao riêng khi child chắc chắn đã dừng.

        Output: shared sentinel luôn còn và binary được giữ khi liveness chưa rõ.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            outside = base / 'shared-sentinel.txt'
            outside.write_bytes(b'preserve')
            owner = base / 'owned-run'
            binary = integrated.owned_auth_lab_binary_path(owner, 'a' * 64, 'b' * 64)
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b'run-owned executable')
            custody = {
                '_ownedBinaryPath': str(binary),
                'binaryMayBeRunning': True,
                'backendShutdownState': integrated.BACKEND_SHUTDOWN_UNCERTAIN,
            }
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())
            custody.pop('binaryMayBeRunning')
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())
            custody['binaryMayBeRunning'] = False
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())
            custody.pop('backendShutdownState')
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())
            custody['backendShutdownState'] = integrated.BACKEND_SHUTDOWN_VERIFIED
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertFalse(owner.exists())
            self.assertEqual(outside.read_bytes(), b'preserve')

    def test_binary_identity_is_rechecked_before_launch(self):
        """Phát hiện thay đổi bytes trong cache sau build trước khi spawn backend."""
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary)
            binary = integrated.auth_lab_binary_path(target)
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b'auth-lab artifact')
            digest = integrated.auth_lab_binary_sha256(target)
            integrated.validate_auth_lab_binary(binary, target, digest)
            binary.write_bytes(b'replaced artifact')
            with self.assertRaisesRegex(RuntimeError, 'BINARY_CHANGED'):
                integrated.validate_auth_lab_binary(binary, target, digest)

    def test_lockfile_fingerprint_tracks_current_checkout(self):
        """Fingerprint thay đổi khi lockfile checkout đổi, không gọi Cargo."""
        with tempfile.TemporaryDirectory() as temporary:
            backend = Path(temporary) / 'backend'
            backend.mkdir()
            lockfile = backend / 'Cargo.lock'
            lockfile.write_bytes(b'locked-source-a')
            first = integrated.cargo_lock_sha256(backend)
            lockfile.write_bytes(b'locked-source-b')
            self.assertNotEqual(first, integrated.cargo_lock_sha256(backend))


class IntegratedStartupBinaryCustodyTests(unittest.TestCase):
    """Kiểm tra chỉ xóa auth-lab khi Popen chưa tạo child hoặc child đã được reap."""

    @staticmethod
    def _owned_fixture(directory):
        """Tạo binary giả và receipt custody bên trong một thư mục temp riêng.

        Input
        Param: directory — thư mục temp chỉ dành cho test hiện tại.
        Output: tuple owner path, executable path và trạng thái custody ban đầu.
        """
        owner = directory / 'auth-owner'
        binary = owner / 'auth-lab.exe'
        owner.mkdir()
        binary.write_bytes(b'private Auth test executable')
        return owner, binary, {
            '_ownedBinaryPath': str(binary),
            'binaryMayBeRunning': False,
            'backendShutdownState': integrated.BACKEND_SHUTDOWN_NOT_STARTED,
        }

    def test_popen_failure_proves_no_child_and_allows_owned_binary_cleanup(self):
        """Popen lỗi chứng minh chưa có child và cho phép dọn binary của run.

        Output: executable và thư mục owner được xóa sau lỗi spawn.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            with patch.object(launcher.subprocess, 'Popen', side_effect=OSError('spawn failed')):
                with self.assertRaisesRegex(OSError, 'spawn failed'):
                    launcher.start_lab({}, binary_path=binary, binary_custody=custody)
            self.assertFalse(custody['binaryMayBeRunning'])
            self.assertEqual(
                custody['backendShutdownState'], integrated.BACKEND_SHUTDOWN_NOT_STARTED,
            )
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertFalse(owner.exists())

    def test_readiness_failure_reaps_child_before_owned_binary_cleanup(self):
        """Readiness lỗi chỉ xóa custody sau khi stop_lab xác nhận child đã thoát.

        Output: executable được dọn sau khi child terminal được xác nhận.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            process = SimpleNamespace(stdin=io.StringIO(), poll=lambda: 0)
            with patch.object(launcher.subprocess, 'Popen', return_value=process), \
                    patch.object(launcher, 'read_ready'), \
                    patch.object(launcher.time, 'monotonic', side_effect=(0, 46)):
                with self.assertRaisesRegex(RuntimeError, 'failed to initialize'):
                    launcher.start_lab({}, binary_path=binary, binary_custody=custody)
            self.assertFalse(custody['binaryMayBeRunning'])
            self.assertEqual(
                custody['backendShutdownState'], integrated.BACKEND_SHUTDOWN_VERIFIED,
            )
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertFalse(owner.exists())

    def test_never_started_backend_still_allows_disposable_container_cleanup(self):
        """Child chưa từng spawn vẫn cho phép dọn container thuộc disposable run.

        Output: container cleanup được gọi khi cả hai custody signal chứng minh an toàn.
        """
        with tempfile.TemporaryDirectory() as temporary:
            run_id = uuid4()
            container_id = 'a' * 64
            database = SimpleNamespace(
                ADMIN='iot_lab_owner', IMAGE='postgres:test', PURPOSE='integrated-test',
                DATA_DIRECTORY='/var/lib/postgresql/data', CONTAINER=None,
                docker=MagicMock(side_effect=lambda *args, **_kwargs: SimpleNamespace(
                    stdout=(container_id if args[0] == 'create' else str(run_id)
                            if args[0] == 'inspect' else ''),
                    returncode=0,
                )),
                inspect_lab=lambda: None,
                bootstrap_database=lambda _name: None,
                sql=lambda *_args, **_kwargs: SimpleNamespace(stdout='', returncode=0),
            )
            custody = {
                'runtimeTouched': False,
                'safeToRemove': False,
                'binaryMayBeRunning': False,
                'backendShutdownState': integrated.BACKEND_SHUTDOWN_NOT_STARTED,
            }
            journal = Path(temporary) / 'ownership.json'
            with patch.object(integrated.launcher, 'lab', database), \
                    patch.object(integrated.launcher.repository.platform, 'apply'), \
                    patch.object(integrated, 'restrict_disposable_public_defaults'), \
                    patch.object(integrated, '_ownership_journal_path', return_value=journal), \
                    patch.object(integrated, '_remove_owned_container') as remove_container:
                with integrated.disposable_database(run_id, custody):
                    pass
            remove_container.assert_called_once_with(database, container_id, run_id)
            self.assertFalse(journal.exists())

    def test_possible_live_child_signal_alone_retains_owned_binary(self):
        """binaryMayBeRunning chặn cleanup kể cả shutdown state khác mâu thuẫn.

        Output: executable vẫn còn nếu receipt nói child có thể đang chạy.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            custody['binaryMayBeRunning'] = True
            custody['backendShutdownState'] = integrated.BACKEND_SHUTDOWN_VERIFIED
            self.assertFalse(integrated._backend_shutdown_is_proven(custody))
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())

    def test_unverified_shutdown_state_alone_retains_owned_binary(self):
        """Shutdown state chưa xác minh chặn cleanup dù cờ liveness đã hạ.

        Output: executable vẫn còn khi status là UNCERTAIN.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            custody['binaryMayBeRunning'] = False
            custody['backendShutdownState'] = integrated.BACKEND_SHUTDOWN_UNCERTAIN
            self.assertFalse(integrated._backend_shutdown_is_proven(custody))
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())

    def test_unverified_child_shutdown_retains_owned_binary(self):
        """Không xác minh được reap thì giữ custody và không xóa executable.

        Output: binary riêng và thư mục owner vẫn còn để tránh xóa file đang dùng.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            process = SimpleNamespace(stdin=io.StringIO(), poll=lambda: None)
            with patch.object(launcher.subprocess, 'Popen', return_value=process), \
                    patch.object(launcher, 'read_ready'), \
                    patch.object(launcher.time, 'monotonic', side_effect=(0, 46)), \
                    patch.object(launcher, 'stop_lab', side_effect=RuntimeError('reap uncertain')):
                with self.assertRaisesRegex(RuntimeError, 'reap uncertain'):
                    launcher.start_lab({}, binary_path=binary, binary_custody=custody)
            self.assertTrue(custody['binaryMayBeRunning'])
            self.assertEqual(
                custody['backendShutdownState'], integrated.BACKEND_SHUTDOWN_UNCERTAIN,
            )
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())

    def test_outer_reap_failure_marks_uncertain_and_retains_owned_binary(self):
        """Outer cleanup ghi UNCERTAIN nếu không thể reap child có handle.

        Output: binary riêng vẫn tồn tại và không thể mở khóa DB cleanup.
        """
        with tempfile.TemporaryDirectory() as temporary:
            owner, binary, custody = self._owned_fixture(Path(temporary))
            custody['binaryMayBeRunning'] = True
            custody['backendShutdownState'] = integrated.BACKEND_SHUTDOWN_RUNNING
            with patch.object(launcher, 'stop_lab', side_effect=OSError('wait failed')):
                stopped = integrated._stop_integrated_backend(SimpleNamespace(), custody)
            self.assertFalse(stopped)
            self.assertEqual(
                custody['backendShutdownState'], integrated.BACKEND_SHUTDOWN_UNCERTAIN,
            )
            self.assertTrue(custody['binaryMayBeRunning'])
            integrated.cleanup_owned_auth_binary(owner, custody)
            self.assertTrue(binary.is_file())
            self.assertTrue(owner.is_dir())

    def test_integrated_startup_uncertainty_retains_binary_journal_and_container(self):
        """Startup dừng không rõ phải chặn role/container cleanup và giữ custody journal.

        Output: binary và journal được giữ; role revoke và container removal không chạy.
        """
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            target = base / 'shared-target'
            owner = base / 'auth-owner'
            journal = base / 'ownership.json'
            state = {'owner': owner, 'binary': None, 'runId': None}
            container_id = 'a' * 64

            def make_owner(*_args, **_kwargs):
                """Tạo thư mục riêng của fixture để kiểm tra trạng thái giữ lại sau lỗi.

                Output: đường dẫn thư mục riêng theo giao diện mkdtemp.
                """
                owner.mkdir()
                return str(owner)

            def build(_target, owned_binary_directory, custody):
                """Giả lập artifact và metadata của lần build để chạy kiểm thử mà không gọi Cargo.

                Input
                Param: _target — target giả dùng để dựng đường dẫn Cargo tương đối trong metadata.
                Param: owned_binary_directory — thư mục tạm chứa executable riêng của lượt chạy.
                Param: custody — trạng thái được cập nhật đường dẫn executable để kiểm tra dọn dẹp.
                Output: đường dẫn executable thử nghiệm và metadata build đi kèm.
                """
                binary = integrated.owned_auth_lab_binary_path(
                    owned_binary_directory, 'b' * 64, 'c' * 64,
                )
                binary.write_bytes(b'private integrated binary')
                custody['_ownedBinaryPath'] = str(binary)
                state['binary'] = binary
                return binary, {
                    'cargoArtifactPath': integrated.auth_lab_binary_path(_target).relative_to(_target).as_posix(),
                    'binaryCustody': 'run-owned-copy',
                    'binaryPath': 'auth-lab.exe',
                    'cargoCheckoutId': 'b' * 64,
                    'cargoCacheBucketId': 'd' * 64,
                    'cargoSourceSha256': 'c' * 64,
                    'cargoLockSha256': 'e' * 64,
                    'cargoTarget': integrated.CARGO_TARGET,
                    'binarySha256': 'f' * 64,
                    'cargoArtifactSha256': 'f' * 64,
                }

            def docker(*args, **_kwargs):
                """Mô phỏng các lệnh Docker để runner xác minh quyền sở hữu container trong test.

                Input
                Param: args — tên lệnh và các đối số, gồm nhãn lượt chạy khi tạo container.
                Output: kết quả giả chứa ID container hoặc nhãn đã lưu để đối chiếu quyền sở hữu.
                """
                if args[0] == 'create':
                    for index, value in enumerate(args[:-1]):
                        if value == '--label' and args[index + 1].startswith(integrated.RUN_LABEL + '='):
                            state['runId'] = args[index + 1].split('=', 1)[1]
                    return SimpleNamespace(stdout=container_id, returncode=0)
                if args[0] == 'inspect':
                    return SimpleNamespace(stdout=state['runId'], returncode=0)
                return SimpleNamespace(stdout='', returncode=0)

            fake_database = SimpleNamespace(
                ADMIN='iot_lab_owner', IMAGE='postgres:test', PURPOSE='integrated-test',
                DATA_DIRECTORY='/var/lib/postgresql/data', CONTAINER=None,
                docker=docker, inspect_lab=lambda: None, bootstrap_database=lambda _name: None,
                sql=lambda *_args, **_kwargs: SimpleNamespace(
                    stdout=str(len(integrated.launcher.repository.platform.SOURCE_NAMES)),
                    returncode=0,
                ),
            )
            fake_server = SimpleNamespace(
                server_address=('127.0.0.1', 55432), serve_forever=lambda: None,
                allowed_user=None, read_only=False,
            )

            def fail_start(_config, **kwargs):
                """Mô phỏng lỗi khởi động khi child có thể còn chạy và caller chưa nhận handle.

                Input
                Param: kwargs — chứa binary_custody để ghi trạng thái dừng chưa xác minh.
                Errors: RuntimeError cố định để kích hoạt nhánh dọn dẹp sau lỗi khởi động.
                """
                custody = kwargs['binary_custody']
                custody['binaryMayBeRunning'] = True
                custody['backendShutdownState'] = integrated.BACKEND_SHUTDOWN_UNCERTAIN
                raise RuntimeError('startup shutdown unverified')

            with ExitStack() as stack:
                stack.enter_context(patch.object(integrated, 'integrated_build_target', return_value=target))
                stack.enter_context(patch.object(integrated, 'is_shared_cargo_target', return_value=True))
                stack.enter_context(patch.object(integrated.tempfile, 'mkdtemp', side_effect=make_owner))
                stack.enter_context(patch.object(integrated, 'build_integrated_binary', side_effect=build))
                stack.enter_context(patch.object(integrated, 'cargo_checkout_identity', return_value='b' * 64))
                stack.enter_context(patch.object(integrated, 'cargo_compatibility_identity', return_value='d' * 64))
                stack.enter_context(patch.object(integrated, 'validate_cargo_source_identity'))
                stack.enter_context(patch.object(integrated, 'validate_auth_lab_binary'))
                stack.enter_context(patch.object(integrated, 'ensure_denial_port_available'))
                stack.enter_context(patch.object(integrated, 'ensure_denial_port_closed'))
                stack.enter_context(patch.object(
                    integrated, 'verify_effective_acl', return_value={'verified': True},
                ))
                stack.enter_context(patch.object(integrated, 'restrict_disposable_public_defaults'))
                stack.enter_context(patch.object(integrated, '_ownership_journal_path', return_value=journal))
                revoke_role = stack.enter_context(patch.object(integrated, '_revoke_integrated_role'))
                remove_container = stack.enter_context(patch.object(integrated, '_remove_owned_container'))
                stack.enter_context(patch.object(integrated, '_close_bridge'))
                stack.enter_context(patch.object(integrated.launcher, 'provision'))
                stack.enter_context(patch.object(integrated.launcher, 'lab', fake_database))
                stack.enter_context(patch.object(integrated.launcher, 'start_lab', side_effect=fail_start))
                stack.enter_context(patch.object(
                    integrated.launcher.bridge, 'InspectionServer', return_value=fake_server,
                ))
                stack.enter_context(patch.object(integrated.launcher.repository.platform, 'apply'))
                with self.assertRaisesRegex(RuntimeError, 'INTEGRATED_LAB_CLEANUP_UNVERIFIED'):
                    integrated.run(verify=True, port=3000, denial_smoke=True)

            self.assertIsNotNone(state['binary'])
            self.assertTrue(state['binary'].is_file())
            self.assertTrue(journal.is_file())
            receipt = json.loads(journal.read_text(encoding='utf-8'))
            self.assertEqual(receipt['backendShutdownState'], integrated.BACKEND_SHUTDOWN_UNCERTAIN)
            self.assertIs(receipt['binaryMayBeRunning'], True)
            self.assertIs(receipt['safeToRemove'], False)
            revoke_role.assert_not_called()
            remove_container.assert_not_called()


class DisposableDatabaseCancellationTests(unittest.TestCase):
    """Xác nhận checkpoint dùng fake Docker và cleanup theo đúng ownership."""

    def _run_cancelled_context(self, cancel_at=None, pass_predicate=True):
        """Chạy vòng đời DB giả để kiểm tra quyền dọn container tại mỗi điểm hủy.

        Input
        Param: cancel_at — tên giai đoạn phát tín hiệu hủy, hoặc None nếu không hủy.
        Param: pass_predicate — có truyền hàm kiểm tra tín hiệu hủy cho context hay không.
        Output: các giai đoạn đã chạy, kết quả và bằng chứng dọn dẹp hoặc giữ lại tài nguyên.
        """
        run_id = uuid4()
        container_id = 'a' * 64
        image_id = 'sha256:' + 'b' * 64
        cancellation = threading.Event()
        phases = []
        cleanup = []
        journals = []
        result = {'error': None, 'yielded': False}

        def record_phase(name):
            """Ghi phase start và phát cancel đúng barrier được chọn."""
            phases.append(name)
            if cancel_at == name:
                cancellation.set()

        def fake_inspect_lab():
            """Thay inspection local bằng phase có thể cancel, không kết nối Docker."""
            record_phase('inspect')

        def fake_bootstrap(*args, **kwargs):
            """Mô phỏng bootstrap như một phase nguyên tử trước checkpoint kế tiếp."""
            record_phase('bootstrap')

        def fake_apply():
            """Mô phỏng migration apply đã settle trước khi checkpoint dừng phase kế tiếp."""
            record_phase('apply')

        def fake_restrict(database):
            """Mô phỏng revoke default trên DB disposable trước checkpoint trước yield."""
            record_phase('restrict')

        def fake_retain_journal(journal_run_id, journal_custody):
            """Ghi nhận journal ownership mà không tạo file hoặc tài nguyên host trong test."""
            journals.append((journal_run_id, dict(journal_custody)))

        def fake_docker(*args, **kwargs):
            """Giả lập Docker command và trả metadata chỉ đúng run/container hiện tại."""
            command = args[0]
            if command == 'create':
                record_phase('create')
                if cancel_at == 'create-unconfirmed':
                    cancellation.set()
                    raise subprocess.TimeoutExpired('docker create', 120)
                return SimpleNamespace(returncode=0, stdout=container_id)
            if command == 'start':
                record_phase('start')
                return SimpleNamespace(returncode=0, stdout='')
            if command == 'exec' and 'pg_isready' in args:
                record_phase('readiness')
                return SimpleNamespace(returncode=1 if cancellation.is_set() else 0, stdout='')
            if command == 'inspect':
                format_value = args[args.index('--format') + 1]
                if format_value.startswith('{{.Id}}|'):
                    cleanup.append('ownership-inspect')
                    metadata = '|'.join((
                        container_id, integrated.launcher.lab.PURPOSE, str(run_id), 'none', '{}', 'postgres',
                    ))
                    return SimpleNamespace(returncode=0, stdout=metadata)
                if format_value == '{{.Image}}':
                    cleanup.append('image-readback')
                    return SimpleNamespace(returncode=0, stdout=image_id)
                if integrated.RUN_LABEL in format_value:
                    record_phase('ownership')
                    return SimpleNamespace(returncode=0, stdout=str(run_id))
            if command == 'image':
                cleanup.append('expected-image')
                return SimpleNamespace(returncode=0, stdout=image_id)
            if command == 'rm':
                cleanup.append('remove')
                return SimpleNamespace(returncode=0, stdout='')
            if command == 'ps':
                cleanup.append('absence-readback')
                return SimpleNamespace(returncode=0, stdout='')
            raise AssertionError('unexpected fake Docker operation')

        database = integrated.launcher.lab
        custody = {
            'runtimeTouched': False,
            'safeToRemove': False,
            'binaryMayBeRunning': False,
            'backendShutdownState': integrated.BACKEND_SHUTDOWN_NOT_STARTED,
        }
        with (
            patch.object(database, 'CONTAINER', 'legacy-container'),
            patch.object(database, 'docker', side_effect=fake_docker),
            patch.object(database, 'inspect_lab', side_effect=fake_inspect_lab),
            patch.object(database, 'bootstrap_database', side_effect=fake_bootstrap),
            patch.object(integrated.launcher.repository.platform, 'apply', side_effect=fake_apply),
            patch.object(integrated, 'restrict_disposable_public_defaults', side_effect=fake_restrict),
            patch.object(integrated, '_retain_ownership_journal', side_effect=fake_retain_journal),
            patch.dict(integrated.os.environ, {'AO_SESSION_ID': 'session-test'}),
        ):
            if cancel_at == 'before-create':
                cancellation.set()
            try:
                if pass_predicate:
                    context = integrated.disposable_database(
                        run_id, custody, cancel_requested=cancellation.is_set,
                    )
                else:
                    context = integrated.disposable_database(run_id, custody)
                with context:
                    result['yielded'] = True
                    phases.append('yield')
            except RuntimeError as error:
                result['error'] = str(error)
        return {'phases': phases, 'cleanup': cleanup, 'journals': journals, 'result': result, 'custody': custody,
                'containerId': container_id, 'runId': run_id}

    def test_cancel_checkpoints_stop_before_next_startup_phase_and_verify_owned_removal(self):
        """Mỗi cancel barrier ngăn phase kế tiếp và chỉ ACK sau cleanup full-ID verified."""
        expected_phases = {
            'before-create': [],
            'create': ['create'],
            'inspect': ['create', 'inspect'],
            'ownership': ['create', 'inspect', 'ownership'],
            'start': ['create', 'inspect', 'ownership', 'start'],
            'readiness': ['create', 'inspect', 'ownership', 'start', 'readiness'],
            'bootstrap': ['create', 'inspect', 'ownership', 'start', 'readiness', 'bootstrap'],
            'apply': ['create', 'inspect', 'ownership', 'start', 'readiness', 'bootstrap', 'apply'],
            'restrict': ['create', 'inspect', 'ownership', 'start', 'readiness', 'bootstrap', 'apply', 'restrict'],
        }
        for cancel_at, expected in expected_phases.items():
            with self.subTest(cancel_at=cancel_at):
                result = self._run_cancelled_context(cancel_at=cancel_at)
                self.assertEqual(result['result']['error'], 'INTEGRATED_LAB_CANCELLED')
                self.assertFalse(result['result']['yielded'])
                self.assertEqual(result['phases'], expected)
                if cancel_at == 'before-create':
                    self.assertEqual(result['cleanup'], [])
                else:
                    self.assertEqual(result['cleanup'][-2:], ['remove', 'absence-readback'])
                    self.assertEqual(result['custody']['containerId'], result['containerId'])

    def test_optional_cancel_predicate_preserves_existing_disposable_caller(self):
        """Caller cũ không truyền predicate vẫn hoàn tất context và xóa owned container."""
        result = self._run_cancelled_context(pass_predicate=False)
        self.assertIsNone(result['result']['error'])
        self.assertTrue(result['result']['yielded'])
        self.assertEqual(result['phases'], [
            'create', 'inspect', 'ownership', 'start', 'readiness', 'bootstrap', 'apply', 'restrict', 'yield',
        ])
        self.assertEqual(result['cleanup'][-2:], ['remove', 'absence-readback'])

    def test_ambiguous_create_retains_journal_without_guessing_container_identity(self):
        """Create timeout giữ journal run-owned, không thử remove khi full ID chưa được xác nhận."""
        result = self._run_cancelled_context(cancel_at='create-unconfirmed')
        self.assertEqual(result['result']['error'], 'INTEGRATED_LAB_CREATE_UNCONFIRMED')
        self.assertEqual(result['phases'], ['create'])
        self.assertEqual(result['cleanup'], [])
        self.assertEqual(len(result['journals']), 1)
        self.assertEqual(result['journals'][0][0], result['runId'])
        self.assertIsNone(result['journals'][0][1].get('containerId'))


if __name__ == '__main__':
    unittest.main()
