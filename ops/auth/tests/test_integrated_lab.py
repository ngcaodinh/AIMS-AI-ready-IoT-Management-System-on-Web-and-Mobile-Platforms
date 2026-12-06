"""Kiểm tra ACL, identity runtime và ownership của runner integrated lab."""

import os
import subprocess
import sys
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import run_integrated_lab as integrated
import run_local as launcher


class IntegratedTemplatePublishDiagnosticTests(unittest.TestCase):
    """Only expose fixed publish stages and explicitly recognized SQLSTATE classes."""

    def test_accepts_legacy_stage_only_receipt(self):
        self.assertEqual(
            integrated._parse_template_publish_diagnostic(
                'TEMPLATE_PUBLISH_DIAGNOSTIC|CAPABILITY_INSERT',
            ),
            'CAPABILITY_INSERT',
        )

    def test_accepts_allowlisted_capability_sqlstate_and_class(self):
        receipt = 'CAPABILITY_INSERT|SQLSTATE=23514|CLASS=23'
        self.assertEqual(
            integrated._parse_template_publish_diagnostic(
                'TEMPLATE_PUBLISH_DIAGNOSTIC|' + receipt,
            ),
            receipt,
        )

    def test_accepts_unknown_when_sqlstate_is_missing_or_unrecognized(self):
        receipt = 'CAPABILITY_INSERT|SQLSTATE=UNKNOWN|CLASS=UNKNOWN'
        self.assertEqual(
            integrated._parse_template_publish_diagnostic(
                'TEMPLATE_PUBLISH_DIAGNOSTIC|' + receipt,
            ),
            receipt,
        )

    def test_rejects_unlisted_codes_and_mismatched_classes(self):
        for receipt in (
            'CAPABILITY_INSERT|SQLSTATE=23514|CLASS=42',
            'CAPABILITY_INSERT|SQLSTATE=23514|CLASS=23|DETAIL=hidden',
            'CAPABILITY_INSERT|SQLSTATE=99999|CLASS=99',
        ):
            with self.subTest(receipt=receipt):
                self.assertIsNone(integrated._parse_template_publish_diagnostic(
                    'TEMPLATE_PUBLISH_DIAGNOSTIC|' + receipt,
                ))

    def test_sqlstate_is_rejected_for_other_stages_and_multiline_output(self):
        self.assertIsNone(integrated._parse_template_publish_diagnostic(
            'TEMPLATE_PUBLISH_DIAGNOSTIC|DEFINITION_INSERT|SQLSTATE=23514|CLASS=23',
        ))
        self.assertIsNone(integrated._parse_template_publish_diagnostic(
            'TEMPLATE_PUBLISH_DIAGNOSTIC|CAPABILITY_INSERT\nraw error',
        ))


class IntegratedAclTests(unittest.TestCase):
    """Giữ role opt-in theo cột và buộc catalog readback khớp allowlist."""

    def test_rule_publication_acl_excludes_marker_and_runtime_mutations(self):
        """Giới hạn publisher ở cột nội dung mới và quyền gọi projection hẹp."""
        statements = integrated.integrated_grants_sql(
            batch_one=True, rule_realtime=True, rule_publication=True,
        ).splitlines()
        self.assertIn(
            'GRANT EXECUTE ON FUNCTION public.read_rule_publication_outbox_v2(uuid,uuid) '
            'TO iot_repository_probe;', statements,
        )
        self.assertTrue(any(line.startswith('GRANT INSERT (') and 'name_snapshot' in line
                            and 'public.rule_versions TO' in line for line in statements))
        self.assertFalse(any(
            marker in line for line in statements for marker in (
                'publication_transaction_id', 'publication_cluster_id', 'active_generation',
                'rule_runtime TO', 'rule_executions TO',
            )
        ))
        self.assertFalse(any(
            line.startswith(('GRANT UPDATE', 'GRANT DELETE')) and 'public.rule_version' in line
            for line in statements
        ))

    def test_shared_rule_draft_acl_keeps_runtime_and_versions_read_only(self):
        """Launcher cấp quyền lưu draft và kiểm lại ACL, giữ version và lịch bất biến."""
        statements = integrated.integrated_grants_sql(batch_one=True).splitlines()
        role = 'iot_repository_probe'
        self.assertIn(
            'GRANT INSERT (workspace_id, rule_id, owner_user_id, name, created_at, updated_at) '
            f'ON TABLE public.rules TO {role};', statements,
        )
        self.assertIn(
            'GRANT UPDATE (name, revision, draft_revision, updated_at) '
            f'ON TABLE public.rules TO {role};', statements,
        )
        for table in ('rule_draft_actions', 'rule_draft_references'):
            with self.subTest(table=table):
                self.assertIn(f'GRANT DELETE ON TABLE public.{table} TO {role};', statements)
        for table in ('rules', 'rule_drafts', 'rule_draft_actions', 'rule_draft_references',
                      'rule_versions', 'schedule_occurrences'):
            self.assertIn(table, integrated.FEATURE_TABLES)
        self.assertFalse(any(
            line.startswith(('GRANT INSERT', 'GRANT UPDATE', 'GRANT DELETE')) and
            any(f'public.{table} TO' in line for table in (
                'rule_versions', 'schedule_occurrences', 'rule_runtime', 'rule_executions',
            )) for line in statements
        ))

    def test_combined_batch_grants_projection_and_history_with_no_raw_outbox_read(self):
        """Giữ quyền producer, chỉ mở cột đọc đã duyệt và không đổi launcher trước 0031."""
        base = integrated.integrated_grants_sql().splitlines()
        combined = integrated.integrated_grants_sql(batch_one=True).splitlines()
        revoke = 'REVOKE SELECT, INSERT ON TABLE public.outbox_events FROM iot_repository_probe;'
        reader = 'GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid,uuid) TO iot_repository_probe;'
        self.assertNotIn(revoke, base)
        self.assertNotIn(reader, base)
        self.assertLess(combined.index(revoke), next(
            index for index, sql in enumerate(combined)
            if sql.startswith('GRANT INSERT (outbox_event_id, ') and 'public.outbox_events' in sql
        ))
        self.assertIn(reader, combined)
        self.assertIn(
            'GRANT INSERT (workspace_id) ON TABLE public.workspace_runtime_quotas TO iot_repository_probe;',
            combined,
        )
        self.assertIn(
            'GRANT INSERT (workspace_id, user_id, enabled, minimum_severity) '
            'ON TABLE public.workspace_notification_preferences TO iot_repository_probe;',
            combined,
        )
        self.assertIn(
            'GRANT SELECT (workspace_id, device_id, ingestion_sequence) '
            'ON TABLE public.telemetry_receipts TO iot_repository_probe;',
            combined,
        )
        self.assertFalse(any(
            sql.startswith('GRANT') and (
                ('public.outbox_events' in sql and sql.startswith('GRANT SELECT'))
                or ('public.telemetry_' in sql and not sql.startswith('GRANT SELECT ('))
            )
            for sql in combined
        ))

    def test_combined_acl_gate_requires_ledger_and_projection_to_agree(self):
        """Không cấp quyền nếu chỉ có function hoặc chỉ có ledger."""
        for status, expected in (('t|t', True), ('f|f', False), ('t|f', None), ('f|t', None)):
            with self.subTest(status=status):
                database = SimpleNamespace(ADMIN='iot_lab_owner',
                                           sql=MagicMock(return_value=SimpleNamespace(stdout=status)))
                if expected is None:
                    with self.assertRaisesRegex(RuntimeError, '^INTEGRATED_LAB_BATCH_ONE_SCHEMA$'):
                        integrated.batch_one_acl_available(database)
                else:
                    self.assertIs(integrated.batch_one_acl_available(database), expected)

    def test_publish_acl_adds_only_approved_snapshot_and_child_columns(self):
        """Kiểm tra role chỉ được INSERT các cột cần cho snapshot, không có quyền sửa hay đọc custody."""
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
        self.assertEqual(
            [statement for statement in statements
             if statement.startswith('GRANT EXECUTE ON FUNCTION')],
            ['GRANT EXECUTE ON FUNCTION public.assert_stream_value('
             'public.datastream_definitions,jsonb,boolean) TO iot_repository_probe;'],
        )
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

    def test_overlay_limits_device_update_to_metadata_cas_columns(self):
        """Overlay chỉ cấp cột CAS đã duyệt; giữ nguyên giới hạn secret và routine."""
        statement = integrated.integrated_grants_sql()
        self.assertIn('GRANT SELECT (workspace_id, device_id, credential_generation, credential_state) '
                      'ON TABLE public.device_credentials TO iot_repository_probe;', statement)
        self.assertIn('GRANT SELECT (workspace_id, actor_user_id, provisioning_operation_id, device_id, '
                      'delivery_channel, state, delivery_status, expires_at, claimed_at, error_code, retry_count) '
                      'ON TABLE public.provisioning_operations TO iot_repository_probe;', statement)
        self.assertIn('GRANT DELETE ON TABLE public.template_draft_streams TO iot_repository_probe;', statement)
        self.assertNotIn('UPDATE ON TABLE public.devices', statement)
        self.assertEqual(
            [line for line in statement.splitlines() if 'ON TABLE public.devices ' in line
             and line.startswith('GRANT UPDATE')],
            ['GRANT UPDATE (name, room, tags, revision, updated_at) '
             'ON TABLE public.devices TO iot_repository_probe;'],
        )
        self.assertNotIn('secret_ciphertext', statement)
        self.assertNotIn('encryption_key_reference', statement)
        self.assertNotIn('verifier_digest', statement)
        self.assertEqual(
            [line for line in statement.splitlines()
             if line.startswith('GRANT EXECUTE ON FUNCTION')],
            ['GRANT EXECUTE ON FUNCTION public.assert_stream_value('
             'public.datastream_definitions,jsonb,boolean) TO iot_repository_probe;'],
        )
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
                SimpleNamespace(stdout='t|f|t|f|f|f|t|t|0|0|0|0|t|t|t'),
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
        self.assertIn(
            'public.assert_stream_value(public.datastream_definitions,jsonb,boolean)',
            boundary_query,
        )

    def test_readback_rejects_source_revision_update_and_publication_custody_reads(self):
        """Kiểm tra readback từ chối UPDATE provenance và quyền SELECT/INSERT lên cột custody."""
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
        # Bật từng quyền bị cấm riêng lẻ để readback phải phát hiện đúng cột vi phạm.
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
        """Kiểm tra readback từ chối UPDATE hoặc DELETE trên snapshot và mọi bảng con bất biến."""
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
        # Mỗi bảng nhận một quyền UPDATE giả lập để xác nhận mọi snapshot đều bất biến.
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

        # DELETE là quyền cấp ở mức bảng nên được kiểm tra riêng cho từng bảng bất biến.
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


class DisposableDatabaseCancellationTests(unittest.TestCase):
    """Xác nhận checkpoint dùng fake Docker và cleanup theo đúng ownership."""

    def _run_cancelled_context(self, cancel_at=None, pass_predicate=True):
        """Chạy disposable context với adapter giả, trả các phase và bằng chứng remove."""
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
        custody = {'runtimeTouched': False, 'safeToRemove': False}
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
