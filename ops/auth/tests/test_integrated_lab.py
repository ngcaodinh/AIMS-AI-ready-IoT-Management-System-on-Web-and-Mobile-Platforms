"""Kiểm tra ACL, identity runtime và ownership của runner integrated lab."""

import os
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import run_integrated_lab as integrated
import run_local as launcher


class IntegratedAclTests(unittest.TestCase):
    """Giữ role opt-in theo cột và buộc catalog readback khớp allowlist."""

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
        boundary_query = database.sql.call_args_list[2].args[0]
        self.assertIn('public.assert_workspace_capable_admin(uuid)', boundary_query)
        self.assertIn('public.consume_websocket_ticket(bytea)', boundary_query)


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

    def test_build_environment_does_not_copy_ambient_variables(self):
        """Biến môi trường ngoài allowlist không được truyền vào compiler process."""
        target = AUTH_ROOT.parent / 'integrated-target-test'
        with patch.dict(os.environ, {
                'CARGO_HOME': str(AUTH_ROOT / 'cargo-home'),
                'RUSTUP_HOME': str(AUTH_ROOT / 'rustup-home'),
                'INT0508_UNAPPROVED_TEST_SECRET': 'not-forwarded',
        }):
            environment = integrated.integrated_build_environment(target)
        self.assertNotIn('INT0508_UNAPPROVED_TEST_SECRET', environment)
        self.assertEqual(environment['CARGO_TARGET_DIR'], str(target))
        self.assertEqual(environment['CARGO_NET_OFFLINE'], 'true')
        self.assertIn('PATH', environment)
        self.assertNotIn('not-forwarded', environment['PATH'])


if __name__ == '__main__':
    unittest.main()
