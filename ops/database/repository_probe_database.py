"""Bootstrap, ACL và readback cho PostgreSQL disposable của Template probe."""

import asyncio
import hashlib
import json
import re

from repository_probe_runtime import DATA, ProbeError
from sql_source_documentation import executable_source


# Hai tên này thuộc giao thức connect_local_probe; quyền sở hữu đến từ container ID, role OID và UUID.
DATABASE = 'iot_platform_lab'
ROLE = 'iot_repository_probe'
OWNER = 'iot_migrator'
CLUSTER = DATA + '/cluster'
HBA = f'''local all postgres peer
local {DATABASE} {ROLE} scram-sha-256
local all all reject
host all all all reject
'''

# Quyền UPDATE một cột chỉ phục vụ FOR UPDATE/FOR SHARE của repository IAM.
# Snapshot và audit chỉ thêm/đọc. Audit INSERT không được ghi timestamp do server quản lý.
ACL = {
    # lock_session của Template dùng full account snapshot; password_hash ở đây chỉ là marker fixture.
    'users': {'SELECT': 'user_id account_status must_change_password activation_provenance password_hash', 'UPDATE': 'user_id'},
    'workspaces': {'SELECT': 'workspace_id created_by_user_id status authorization_version', 'UPDATE': 'workspace_id'},
    'memberships': {'SELECT': 'workspace_id user_id status role authorization_version current_grant_generation', 'UPDATE': 'user_id'},
    'membership_grants': {'SELECT': 'workspace_id user_id grant_generation revoked_at', 'UPDATE': 'user_id'},
    'sessions': {
        'SELECT': 'session_id user_id token_digest auth_context_id limited client_type revoked_at expires_at',
        'INSERT': 'session_id user_id token_digest auth_context_id limited client_type issued_at expires_at',
        'UPDATE': 'session_id',
    },
    'devices': {
        'SELECT': 'device_id workspace_id owner_user_id template_version_id',
        'INSERT': 'device_id workspace_id serial_number template_version_id owner_user_id name model hardware_revision',
    },
    'templates': {'SELECT': '*', 'INSERT': '*', 'UPDATE': 'name model description lifecycle_status revision updated_at'},
    'template_versions': {'SELECT': '*', 'INSERT': 'workspace_id template_version_id template_id version_number name model published_at published_by_user_id content_digest source_revision'},
    'datastream_definitions': {'SELECT': '*', 'INSERT': '*'},
    'datastream_enum_values': {'SELECT': '*', 'INSERT': '*'},
    'datastream_capabilities': {'SELECT': '*', 'INSERT': '*'},
    'template_draft_streams': {'SELECT': '*', 'INSERT': '*', 'UPDATE': '*', 'DELETE': '*'},
    'template_draft_enum_values': {'SELECT': '*', 'INSERT': '*', 'DELETE': '*'},
    'template_draft_capabilities': {'SELECT': '*', 'INSERT': '*', 'DELETE': '*'},
    'audit_events': {
        'SELECT': 'workspace_id resource_id event_type',
        'INSERT': 'audit_event_id workspace_id actor_user_id session_id event_type outcome correlation_id client_type resource_type resource_id reason_code redacted_diff',
    },
}
TABLE_PRIVILEGES = 'SELECT INSERT UPDATE DELETE TRUNCATE REFERENCES TRIGGER MAINTAIN'.split()
COLUMN_PRIVILEGES = 'SELECT INSERT UPDATE REFERENCES'.split()
# Trigger capability gọi validator bằng invoker; publication cần đọc cluster identity của DB lab.
PUBLIC_FUNCTIONS = ('public.assert_workspace_capable_admin(uuid)',
                    'public.assert_stream_value(public.datastream_definitions,jsonb,boolean)')
FUNCTIONS = (*PUBLIC_FUNCTIONS, 'pg_catalog.pg_control_system()')


# Áp migration numbered, ưu tiên byte archive đã được kiểm tương đương với nguồn chú thích.
def migrations(directory):
    """Input
    Param: directory — backend/migrations của checkout chứa binary cần kiểm.
    Output: tuple (tên file, version ledger, SHA-256, SQL executable) theo thứ tự tăng.
    Errors: fail closed nếu không có baseline hoặc có hai file cùng số migration.
    """
    sources = sorted((directory / 'platform').glob('[0-9][0-9][0-9][0-9]_*.sql'))
    if not sources or len({path.name[:4] for path in sources}) != len(sources):
        raise ProbeError('MIGRATION_SOURCE_SET')
    result = []
    for source in sources:
        if not re.fullmatch(r'[0-9]{4}_[a-z0-9_]+\.sql', source.name):
            raise ProbeError('MIGRATION_SOURCE_NAME')
        content = executable_source(source).read_bytes()
        result.append((source.name, 'platform-' + source.stem.replace('_', '-'),
                       hashlib.sha256(content).hexdigest(), content.decode('utf-8')))
    return result


# SQL chỉ nhận identifier từ hằng số và literal qua psql variables đã ràng buộc kiểu/shape.
def grants_sql():
    """Output: GRANT đúng allowlist Template và thu hồi mặc định PUBLIC trên schema ứng dụng."""
    statements = [f'GRANT CONNECT ON DATABASE {DATABASE} TO {ROLE};',
                  f'GRANT USAGE ON SCHEMA public TO {ROLE};']
    for table, privileges in ACL.items():
        for privilege, columns in privileges.items():
            scope = '' if columns == '*' else ' (' + ','.join(columns.split()) + ')'
            statements.append(f'GRANT {privilege}{scope} ON public.{table} TO {ROLE};')
    for function in FUNCTIONS:
        statements.append(f'GRANT EXECUTE ON FUNCTION {function} TO {ROLE};')
    return '\n'.join(statements)


# Dùng cùng allowlist để đối chiếu cả quyền hiện diện và quyền thừa trên toàn namespace ứng dụng.
def acl_query():
    """Output: SELECT boolean kiểm role không nâng quyền, schema, relation, cột và hàm hiệu lực."""
    expected = []
    for table, rights in ACL.items():
        for privilege, columns in rights.items():
            expected.extend((table, privilege, column) for column in columns.split())
    # Tất cả literal trong VALUES đều từ hằng ACL, OID/role marker được bind ở câu riêng.
    values = ','.join(f"('{table}','{privilege}','{column}')" for table, privilege, column in expected)
    table_kinds = ','.join(f"('{kind}')" for kind in TABLE_PRIVILEGES)
    column_kinds = ','.join(f"('{kind}')" for kind in COLUMN_PRIVILEGES)
    public_functions = ','.join(f"'{signature}'::regprocedure" for signature in PUBLIC_FUNCTIONS)
    return f'''
WITH expected(table_name, privilege, column_name) AS (VALUES {values}), relations AS (
    SELECT c.oid,c.relname,n.nspname,c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname IN ('public','migration_control')
), tables AS MATERIALIZED (
    -- Cố định loại relation trước khi gọi hàm ACL để planner không áp quyền bảng lên index/sequence.
    SELECT oid,relname,nspname FROM relations WHERE relkind IN ('r','p','v','m','f')
), sequences AS MATERIALIZED (
    SELECT oid FROM relations WHERE relkind='S'
), table_privilege(name) AS (VALUES {table_kinds}), column_privilege(name) AS (VALUES {column_kinds})
SELECT NOT EXISTS (
    SELECT FROM tables r CROSS JOIN table_privilege p WHERE
    (has_table_privilege('{ROLE}',r.oid,p.name) IS DISTINCT FROM EXISTS (
        SELECT FROM expected e WHERE r.nspname='public' AND (e.table_name,e.privilege,e.column_name)=(r.relname,p.name,'*')
    ) OR has_table_privilege('{ROLE}',r.oid,p.name || ' WITH GRANT OPTION'))
) AND NOT EXISTS (
    SELECT FROM tables r JOIN pg_attribute a ON a.attrelid=r.oid CROSS JOIN column_privilege p
    WHERE a.attnum>0 AND NOT a.attisdropped AND
    (has_column_privilege('{ROLE}',r.oid,a.attnum,p.name) IS DISTINCT FROM EXISTS (
        SELECT FROM expected e WHERE r.nspname='public' AND (e.table_name,e.privilege)=(r.relname,p.name)
        AND e.column_name IN ('*',a.attname)
    ) OR has_column_privilege('{ROLE}',r.oid,a.attnum,p.name || ' WITH GRANT OPTION'))
) AND NOT EXISTS (
    SELECT FROM sequences r WHERE has_sequence_privilege('{ROLE}',r.oid,'USAGE,SELECT,UPDATE')
) AND NOT EXISTS (
    SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname IN ('public','migration_control') AND
    (has_function_privilege('{ROLE}',p.oid,'EXECUTE') IS DISTINCT FROM
        (p.oid IN ({public_functions}))
     OR has_function_privilege('{ROLE}',p.oid,'EXECUTE WITH GRANT OPTION'))
) AND has_function_privilege('{ROLE}','pg_catalog.pg_control_system()','EXECUTE')
  AND NOT has_function_privilege('{ROLE}','pg_catalog.pg_control_system()','EXECUTE WITH GRANT OPTION')
  AND has_schema_privilege('{ROLE}','public','USAGE')
  AND NOT has_schema_privilege('{ROLE}','public','CREATE,USAGE WITH GRANT OPTION')
  AND NOT has_schema_privilege('{ROLE}','migration_control','USAGE,CREATE')
  AND has_database_privilege('{ROLE}',current_database(),'CONNECT')
  AND NOT has_database_privilege('{ROLE}',current_database(),'CREATE,TEMP,CONNECT WITH GRANT OPTION')
  AND NOT EXISTS (SELECT FROM pg_database WHERE datname<>current_database()
      AND has_database_privilege('{ROLE}',oid,'CONNECT,CREATE,TEMP'));
'''


class ProbeDatabase:
    """SQL engine thật chỉ được truy cập bằng Unix socket qua container đã chứng minh custody."""

    # Lưu context để cleanup có thể phân biệt role chưa thử tạo và role có OID đã chứng minh.
    def __init__(self, container, receipt):
        """Input
        Param: container — handle Docker exact ID đã được scope.
        Param: receipt — custody ghi marker và OID trước khi chạy probe.
        """
        self.container = container
        self.receipt = receipt
        self.marker = f'repository-probe-template:{container.run_id}'
        self.role_attempted = False
        self.role_oid = None

    # SQL payload quyền admin chỉ qua stdin của psql trong container, không qua host port.
    def sql(self, stage, statement, *, database=DATABASE, variables=()):
        """Input
        Param: stage — mã lỗi công khai của thao tác.
        Param: statement — SQL nội bộ, có thể chứa password synthetic đã ràng buộc.
        Param: database — tên literal thuộc cluster này.
        Param: variables — cặp tên/giá trị psql không bí mật dùng để bind literal.
        Output: projection được caller kiểm tra trước khi ghi vào custody.
        """
        bindings = [part for name, value in variables for part in ('-v', f'{name}={value}')]
        return self.container.docker.run(
            stage, 'exec', '-i', self.container.identity, 'psql', '-XqAt', '-h', '/tmp', '-U', 'postgres',
            '-d', database, '-w', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=sqlstate', *bindings,
            stdin=statement.encode(), timeout=45,
        )

    # initdb và pg_ctl chạy dưới postgres trên tmpfs; chỉ file HBA do runner dựng được nhận qua stdin.
    async def bootstrap(self, directory, *, before_migration=None):
        """Input
        Param: directory — thư mục migration từ checkout đã chọn để chạy probe.
        Param: before_migration — hook fixture tùy chọn, chạy trước từng version trên cùng cluster sở hữu.
        Side effects: tạo cluster mới và áp từng migration/ledger trong database thuộc run.
        """
        self.container.prove(running=True)
        docker = self.container.docker
        identity = self.container.identity
        # Chỉ nhận cancellation giữa các lệnh đồng bộ; toàn bộ cluster đã thuộc container có full ID.
        await asyncio.sleep(0)
        # Mount tmpfs do root giữ, còn initdb phải chmod data directory. Tạo thư mục con dưới UID postgres.
        docker.run('POSTGRES_INITDB', 'exec', identity, 'initdb', '-D', CLUSTER, '-U', 'postgres',
                   '--auth-local=peer', '--auth-host=reject', '--locale=C', '--encoding=UTF8', timeout=45)
        await asyncio.sleep(0)
        docker.run('POSTGRES_HBA_INSTALL', 'exec', '-i', identity, '/bin/sh', '-c',
                   f'cat > {CLUSTER}/pg_hba.conf', stdin=HBA.encode())
        await asyncio.sleep(0)
        settings = ("-c listen_addresses='' -c unix_socket_directories=/tmp -c log_statement=none "
                    '-c log_min_messages=panic -c log_min_error_statement=panic')
        docker.run('POSTGRES_START', 'exec', identity, 'pg_ctl', '-D', CLUSTER,
                   '-w', '-t', '40', '-l', '/dev/null', '-o', settings, 'start', timeout=50)
        await asyncio.sleep(0)
        # HBA phải khớp đúng thứ tự và không có nhánh TCP/Unix trust cho role của bridge.
        boundary = self.sql('POSTGRES_BOUNDARY', '''SELECT json_build_array(
            current_setting('server_version_num')::int / 10000, current_setting('listen_addresses'),
            current_setting('unix_socket_directories'), current_user,
            (SELECT json_agg(json_build_array(type,database,user_name,address,auth_method,error) ORDER BY rule_number)
             FROM pg_hba_file_rules));''', database='postgres')
        expected = [17, '', '/tmp', 'postgres', [
            ['local', ['all'], ['postgres'], None, 'peer', None],
            ['local', [DATABASE], [ROLE], None, 'scram-sha-256', None],
            ['local', ['all'], ['all'], None, 'reject', None],
            ['host', ['all'], ['all'], 'all', 'reject', None],
        ]]
        if json.loads(boundary) != expected:
            raise ProbeError('POSTGRES_BOUNDARY')
        self.receipt.record(postgresMajor=17, postgresTransport='unixPeerAndScopedScram')
        await asyncio.sleep(0)
        # Owner migration và role được migration tham chiếu đều NOLOGIN; probe không có membership vào hai role đó.
        self.sql('POSTGRES_BOOTSTRAP', f'''
CREATE ROLE {OWNER} NOLOGIN;
CREATE ROLE iot_runtime NOLOGIN;
CREATE DATABASE {DATABASE} OWNER {OWNER};
REVOKE ALL ON DATABASE postgres,template0,template1,{DATABASE} FROM PUBLIC;
''', database='postgres')
        # Dùng cùng hợp đồng owner trên cluster riêng trước khi chuyển sang migrator NOLOGIN.
        self.sql('POSTGRES_TEMPLATE_GUARD_BOOTSTRAP',
                 (directory / 'lab/template_guard_role.sql').read_text(encoding='utf-8'))
        template = (directory / 'runner/apply.sql').read_text(encoding='utf-8')
        ledger = (directory / 'runner/ledger.sql').read_text(encoding='utf-8')
        sources = migrations(directory)
        if any(filename.startswith('0038_') for filename, *_ in sources):
            # Bootstrap owner trước migration; probe vẫn không có membership cluster.
            self.sql('POSTGRES_RULE_PROJECTION_BOOTSTRAP',
                     (directory / 'lab/rule_projection_owner.sql').read_text(encoding='utf-8'))
        if any(filename.startswith('0045_') for filename, *_ in sources):
            self.sql('POSTGRES_RULE_PUBLICATION_BOOTSTRAP',
                     (directory / 'lab/rule_publication_guard_owner.sql').read_text(encoding='utf-8'))
        for filename, version, checksum, body in sources:
            # Mỗi migration và ledger commit cùng nhau; checkpoint trước version kế tiếp.
            await asyncio.sleep(0)
            if before_migration is not None:
                before_migration(filename)
            script = template.replace('{{ledger_sql}}', ledger).replace('{{migration_sql}}', body)
            result = self.sql('MIGRATION_' + filename[:4], f'SET ROLE {OWNER};\n' + script,
                              variables=(('migration_version', version), ('migration_checksum', checksum)))
            if result.splitlines().count('APPLIED') != 1:
                raise ProbeError('MIGRATION_APPLY_UNPROVEN')
        await asyncio.sleep(0)
        recorded = self.sql('MIGRATION_READBACK', 'SELECT version,checksum FROM migration_control.applied_migrations ORDER BY version;')
        if recorded.splitlines() != [f'{version}|{checksum}' for _, version, checksum, _ in sources]:
            raise ProbeError('MIGRATION_READBACK')
        self.receipt.record(migrations={name: checksum for name, _, checksum, _ in sources})

    # Fixture được seed dưới owner, role probe chỉ ghi những hàng binary thực sự tạo trong workflow.
    def seed(self, config, workspaces):
        """Input
        Param: config — UUID/email synthetic dùng bởi exact binary.
        Param: workspaces — hai UUID synthetic của workspace quản trị và ngoại tenant.
        """
        # Id/email/marker được bind bằng literal psql, account hash là marker không xác thực được.
        self.sql('FIXTURE_SEED', f'''
BEGIN;
SET LOCAL ROLE {OWNER};
INSERT INTO users (user_id,email_normalized,password_hash,account_status,must_change_password,activated_at,activation_provenance)
VALUES (:'member',:'member_email','fixture-disabled-password','ACTIVE',false,clock_timestamp(),:'provenance'),
       (:'admin',:'admin_email','fixture-disabled-password','ACTIVE',false,clock_timestamp(),:'provenance'),
       (:'foreign',:'foreign_email','fixture-disabled-password','ACTIVE',false,clock_timestamp(),:'provenance');
INSERT INTO workspaces(workspace_id,name,created_by_user_id)
VALUES (:'workspace','Template probe',:'admin'), (:'foreign_workspace','Foreign fixture',:'foreign');
INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
VALUES (:'workspace',:'admin','ADMIN',1), (:'workspace',:'member','USER',1), (:'foreign_workspace',:'foreign','ADMIN',1);
INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
SELECT workspace_id,user_id,current_grant_generation FROM memberships;
COMMIT;
''', variables=(('member', config['userIds'][1]), ('admin', config['userIds'][5]),
                ('foreign', config['userIds'][6]), ('member_email', config['emails'][1]),
                ('admin_email', config['emails'][5]), ('foreign_email', config['emails'][6]),
                ('workspace', workspaces[0]), ('foreign_workspace', workspaces[1]),
                ('provenance', 'REPOSITORY_PROBE:' + config['runId'])))

    # Role mới phải có marker, OID và quyền hiệu lực đúng; không tái sử dụng role nếu trùng tên.
    def provision(self, password):
        """Input
        Param: password — password synthetic dạng hex, chỉ gửi literal trong stdin SQL.
        Side effects: tạo role SCRAM có giới hạn 16 kết nối trong hai pool probe.
        """
        if not re.fullmatch('[0-9a-f]{64}', password):
            raise ProbeError('PROBE_PASSWORD_SHAPE')
        self.receipt.record(role='createPending', roleName=ROLE, roleMarker=self.marker)
        self.role_attempted = True
        # Password CSPRNG đã giới hạn alphabet, cần literal PostgreSQL để CREATE ROLE không dùng argv.
        oid = self.sql('ROLE_CREATE', f'''
BEGIN;
SET LOCAL password_encryption='scram-sha-256';
CREATE ROLE {ROLE} LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    CONNECTION LIMIT 16 PASSWORD '{password}';
COMMENT ON ROLE {ROLE} IS :'marker';
REVOKE ALL ON SCHEMA public,migration_control FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public,migration_control FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public,migration_control FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public,migration_control FROM PUBLIC;
{grants_sql()}
COMMIT;
SELECT oid FROM pg_roles WHERE rolname='{ROLE}' AND shobj_description(oid,'pg_authid')=:'marker';
''', variables=(('marker', self.marker),))
        if not re.fullmatch('[1-9][0-9]*', oid):
            raise ProbeError('ROLE_ID_UNPROVEN')
        self.role_oid = oid
        self.receipt.record(role='created', roleOid=int(oid))
        if self.sql('ROLE_PROOF', f'''
SELECT rolcanlogin AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls OR rolinherit)
       AND rolconnlimit=16 AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=r.oid OR roleid=r.oid)
       AND (SELECT datdba FROM pg_database WHERE datname=current_database())='{OWNER}'::regrole
       AND NOT EXISTS (SELECT FROM pg_shdepend WHERE refclassid='pg_authid'::regclass AND refobjid=r.oid AND deptype='o')
FROM pg_roles r WHERE rolname='{ROLE}' AND oid=:'oid'::oid AND shobj_description(oid,'pg_authid')=:'marker';
''', variables=(('marker', self.marker), ('oid', oid))) != 't':
            raise ProbeError('ROLE_PROOF')
        if self.sql('ACL_READBACK', acl_query()) != 't':
            raise ProbeError('ACL_READBACK')
        self.receipt.record(role='effectiveAclVerified')

    # Kiểm commit của workflow qua connection admin riêng và chỉ xuất count cùng UUID synthetic.
    def readback(self, workspace):
        """Input
        Param: workspace — UUID của tenant Template fixture, được bind vào SQL.
        Output: hai publication UUID, device pin UUID và revision đã commit.
        """
        output = self.sql('TEMPLATE_DB_READBACK', '''SELECT json_build_array(t.revision,
    (SELECT json_agg(v.template_version_id ORDER BY v.version_number) FROM template_versions v
     WHERE (v.workspace_id,v.template_id)=(t.workspace_id,t.template_id)),
    (SELECT d.template_version_id FROM devices d WHERE d.workspace_id=t.workspace_id))
FROM templates t WHERE t.workspace_id=:'workspace'::uuid AND t.lifecycle_status='PUBLISHED';''',
                          variables=(('workspace', workspace),))
        revision, versions, pin = json.loads(output)
        if not isinstance(revision, int) or revision < 4 or len(versions or []) != 2 or versions[0] != pin or versions[0] == versions[1]:
            raise ProbeError('TEMPLATE_DB_READBACK')
        return {'rootRevision': revision, 'publishedVersionIds': versions, 'devicePin': pin}

    # Chỉ drop đúng role sau khi container, OID, marker, các session và quyền sở hữu đã được đọc lại.
    def remove_role(self):
        if not self.role_attempted:
            return
        if self.role_oid is None:
            raise ProbeError('ROLE_ID_UNPROVEN')
        self.container.prove(running=True)
        variables = (('marker', self.marker), ('oid', self.role_oid))
        result = self.sql('ROLE_REMOVE', rf'''
BEGIN;
SELECT EXISTS (SELECT FROM pg_roles WHERE rolname='{ROLE}' AND oid=:'oid'::oid
  AND shobj_description(oid,'pg_authid')=:'marker')
  AND NOT EXISTS (SELECT FROM pg_stat_activity WHERE usesysid=:'oid'::oid OR usename='{ROLE}')
  AND NOT EXISTS (SELECT FROM pg_shdepend WHERE refclassid='pg_authid'::regclass AND refobjid=:'oid'::oid
                  AND deptype='o') AS owned_idle \gset
\if :owned_idle
ALTER ROLE {ROLE} NOLOGIN;
DROP OWNED BY {ROLE} RESTRICT;
DROP ROLE {ROLE};
\else
DO $$ BEGIN RAISE EXCEPTION 'Role custody unproven'; END $$;
\endif
COMMIT;
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname='{ROLE}' OR oid=:'oid'::oid
                   OR shobj_description(oid,'pg_authid')=:'marker')
   AND NOT EXISTS (SELECT FROM pg_stat_activity WHERE usename='{ROLE}' OR usesysid=:'oid'::oid);
''', variables=variables)
        if result != 't':
            raise ProbeError('ROLE_ABSENCE_UNPROVEN')
        self.receipt.record(role='absentByNameOidMarker')
