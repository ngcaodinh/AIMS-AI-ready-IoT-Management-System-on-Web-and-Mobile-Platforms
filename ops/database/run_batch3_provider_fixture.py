"""Kiểm chứng HTTP provider Batch 3 trên PostgreSQL riêng có nhãn Orchestrator."""

import argparse
import asyncio
import getpass
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from pathlib import Path
from uuid import uuid4

from repository_probe_database import CLUSTER, OWNER, ProbeDatabase, migrations
from repository_probe_runtime import (
    Bridge, DatabaseContainer, Docker, ProbeError, prove_port_closed, start_owned, stop_owned,
)
from run_repository_probe import ROOT, Receipt, tool_environment
from sql_source_documentation import executable_source
from verify_platform import bundle_sql


TEST = 'http_workspace_create'
CASE = 'provider_batch3_preferences_compare_and_swap'
SHARED_TARGET = Path('C:/ao-cargo-target')
MIGRATIONS = ROOT / 'backend/migrations'
BATCH3_VERSIONS = {'0041', '0042', '0043', '0044'}


def seed_upgrade_rows(database, filename):
    """Tạo account có preference và account thiếu preference ngay trước migration backfill."""
    if not filename.startswith('0041_'):
        return
    database.sql('BATCH3_UPGRADE_SEED', f"""
BEGIN;
SET LOCAL ROLE {OWNER};
INSERT INTO users(user_id,email_normalized,password_hash,account_status,activation_provenance)
VALUES('00000000-0000-4000-8000-000000000041','missing-batch3@example.invalid','fixture-marker','ACTIVE','TEST_FIXTURE'),
      ('00000000-0000-4000-8000-000000000042','existing-batch3@example.invalid','fixture-marker','ACTIVE','TEST_FIXTURE');
INSERT INTO user_preferences(user_id,display_timezone,revision,updated_at)
VALUES('00000000-0000-4000-8000-000000000042','Asia/Ho_Chi_Minh',7,'2024-01-01T00:00:00Z');
INSERT INTO push_installations(installation_id,installation_proof_digest,platform,permission_state)
VALUES('00000000-0000-4000-8000-000000000043',decode(repeat('00',32),'hex'),'ANDROID','UNKNOWN');
COMMIT;
""")


def verify_candidate_catalog(database, receipt):
    """Xác minh replay byte-exact, guard catalog và dữ liệu legacy giữ nguyên trên PostgreSQL riêng."""
    source_rows = migrations(MIGRATIONS)
    candidates = [row for row in source_rows if row[0][:4] in BATCH3_VERSIONS]
    if {filename[:4] for filename, *_ in candidates} != BATCH3_VERSIONS:
        raise ProbeError('BATCH3_MIGRATION_SOURCE_SET')
    template = (MIGRATIONS / 'runner/apply.sql').read_text(encoding='utf-8')
    ledger = (MIGRATIONS / 'runner/ledger.sql').read_text(encoding='utf-8')
    fingerprint = (MIGRATIONS / 'runner/fingerprint.sql').read_text(encoding='utf-8')
    before = database.sql('BATCH3_CATALOG_BEFORE_REPLAY', fingerprint)
    # Dùng đúng renderer canonical nhưng không ghi platform.sql hoặc sửa danh sách SOURCE_NAMES.
    candidate_sources = tuple(executable_source(MIGRATIONS / 'platform' / row[0]) for row in source_rows)
    bundle = bundle_sql(migration_sources=candidate_sources)
    replayed = database.sql('BATCH3_BUNDLE_REPLAY', f'SET ROLE {OWNER};\n' + bundle)
    if [line for line in replayed.splitlines() if line] != ['ALREADY_APPLIED'] * len(source_rows):
        raise ProbeError('BATCH3_MIGRATION_REPLAY')
    _, version, checksum, body = candidates[-1]
    statement = template.replace('{{ledger_sql}}', ledger).replace('{{migration_sql}}', body)
    drifted = ('0' if checksum[0] != '0' else '1') + checksum[1:]
    try:
        database.sql('BATCH3_CHECKSUM_DRIFT', f'SET ROLE {OWNER};\n' + statement,
                     variables=(('migration_version', version), ('migration_checksum', drifted)))
    except ProbeError as error:
        if str(error) != 'BATCH3_CHECKSUM_DRIFT_P0001':
            raise
    else:
        raise ProbeError('BATCH3_CHECKSUM_DRIFT_ACCEPTED')
    if database.sql('BATCH3_CATALOG_AFTER_REPLAY', fingerprint) != before:
        raise ProbeError('BATCH3_REPLAY_CATALOG_CHANGED')
    observed_checksum = database.sql('BATCH3_LEDGER_AFTER_DRIFT',
                                     "SELECT checksum FROM migration_control.applied_migrations WHERE version=:'version';",
                                     variables=(('version', version),))
    if observed_checksum != checksum:
        raise ProbeError('BATCH3_REPLAY_LEDGER_CHANGED')
    checks = database.sql('BATCH3_CATALOG', """
SELECT json_build_array(
  (SELECT display_timezone='UTC' AND revision=1 FROM user_preferences
   WHERE user_id='00000000-0000-4000-8000-000000000041'),
  (SELECT display_timezone='Asia/Ho_Chi_Minh' AND revision=7 AND updated_at='2024-01-01T00:00:00Z'
   FROM user_preferences WHERE user_id='00000000-0000-4000-8000-000000000042'),
  (SELECT client_installation_id IS NULL AND last_request_digest IS NULL AND last_registered_at IS NULL
   FROM push_installations WHERE installation_id='00000000-0000-4000-8000-000000000043'),
  (SELECT count(*)=4 FROM pg_constraint WHERE convalidated AND
   conname IN ('ck_push_installation_registration','ck_events_wire_provenance','ck_push_delivery_diagnostic','ck_push_dispatch_attempt_fence')),
  (SELECT count(*)=5 FROM pg_index WHERE indisvalid AND indpred IS NOT NULL AND indexrelid::regclass::text IN
   ('uq_push_installations_client_id','ix_push_delivery_diagnostic_page','ix_audit_http_projection_page',
    'ix_push_delivery_expired_leases','ix_push_test_account_cap')),
  (SELECT count(*)=20 AND bool_and(col_description(attrelid,attnum) IS NOT NULL)
   FROM pg_attribute WHERE attnum>0 AND NOT attisdropped AND
   (attrelid,attname) IN (
     ('push_installations'::regclass,'client_installation_id'),('push_installations'::regclass,'last_request_digest'),
     ('push_installations'::regclass,'last_registered_at'),('push_installations'::regclass,'token_invalidated_at'),
     ('push_installations'::regclass,'registration_disabled'),('events'::regclass,'wire_event_type'),
     ('events'::regclass,'wire_payload_digest'),('events'::regclass,'wire_updated_at'),
     ('events'::regclass,'resolved_by_user_id'),('events'::regclass,'resolution_reason'),
     ('push_deliveries'::regclass,'diagnostic_revision'),('push_deliveries'::regclass,'diagnostic_updated_at'),
     ('push_deliveries'::regclass,'diagnostic_reason_code'),('push_deliveries'::regclass,'active_session_id_snapshot'),
     ('push_delivery_attempts'::regclass,'diagnostic_http_status'),('push_delivery_attempts'::regclass,'diagnostic_error_code'),
     ('push_delivery_attempts'::regclass,'diagnostic_latency_ms'),('push_delivery_attempts'::regclass,'dispatch_token_digest'),
     ('push_delivery_attempts'::regclass,'dispatch_lease_generation'),('push_delivery_attempts'::regclass,'late_accepted_at'))));
""")
    if json.loads(checks) != [True] * 6:
        raise ProbeError('BATCH3_MIGRATION_CATALOG')
    receipt.record(probe='passed', case='candidate-migration-upgrade',
                   bundleSha256=hashlib.sha256(bundle.encode('utf-8')).hexdigest(),
                   migrationChecksums={filename: checksum for filename, _, checksum, _ in candidates})


def build_fixture(cargo, environment, receipt):
    """Build đúng binary HTTP test từ checkout hiện hành bằng hai GNU jobs."""
    completed = subprocess.run(
        [str(cargo), 'test', '--offline', '--locked', '--jobs', '2', '--features', 'http-server',
         '--test', TEST, '--no-run', '--message-format=json'],
        cwd=ROOT / 'backend', env=environment, capture_output=True, check=False, timeout=600,
    )
    if completed.returncode:
        raise ProbeError('BATCH3_BUILD_FAILED')
    messages = [json.loads(line) for line in completed.stdout.splitlines()]
    tests = [Path(row['executable']) for row in messages if row['reason'] == 'compiler-artifact'
             and row.get('executable') and row['target']['name'] == TEST and row['target']['kind'] == ['test']]
    if len(tests) != 1 or not tests[0].is_relative_to(Path(environment['CARGO_TARGET_DIR'])):
        raise ProbeError('BATCH3_TEST_BINARY_UNPROVEN')
    with tests[0].open('rb') as binary:
        receipt.record(build='passed', binarySha256=hashlib.file_digest(binary, 'sha256').hexdigest())
    return tests[0]


async def grant_fixture(database, runtime, owner, observer):
    """Tạo login SCRAM chỉ trong fixture; giữ privilege audit theo cột để kiểm rollback thật."""
    # Literal password do token_hex sinh và chỉ ghi qua stdin psql ở Unix socket riêng.
    if not all(re.fullmatch('[0-9a-f]{64}', value) for value in (runtime, owner, observer)):
        raise ProbeError('BATCH3_FIXTURE_CREDENTIAL_SHAPE')
    database.sql('BATCH3_ACL', f"""
SET password_encryption='scram-sha-256';
CREATE ROLE iot_repository_probe LOGIN NOINHERIT PASSWORD '{runtime}';
ALTER ROLE iot_migrator LOGIN PASSWORD '{owner}';
CREATE ROLE iot_batch3_observer LOGIN NOINHERIT PASSWORD '{observer}';
GRANT CONNECT ON DATABASE iot_platform_lab TO iot_repository_probe, iot_batch3_observer;
GRANT USAGE ON SCHEMA public TO iot_repository_probe, iot_batch3_observer;
GRANT SELECT,INSERT,UPDATE ON users,sessions,workspaces,memberships,membership_grants,user_preferences,
    workspace_runtime_quotas,workspace_notification_preferences,global_idempotency_records,
    login_attempt_buckets,push_installations TO iot_repository_probe;
GRANT SELECT (user_id,session_id,revoked_at), UPDATE (revoked_at)
    ON websocket_tickets TO iot_repository_probe;
-- Ghi audit bắt buộc của đăng nhập luôn chèn occurred_at, kể cả khi dùng thời gian giao dịch mặc định.
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,correlation_id,
    client_type,resource_type,resource_id,reason_code,redacted_diff,occurred_at),
    SELECT(workspace_id,audit_event_id,created_at,actor_user_id,event_type,resource_type,resource_id,
    outcome,correlation_id,reason_code,occurred_at,redacted_diff) ON audit_events TO iot_repository_probe;
GRANT SELECT ON events,rules,devices,rule_executions,push_deliveries,push_delivery_attempts TO iot_repository_probe;
GRANT INSERT ON push_deliveries,notifications TO iot_repository_probe;
GRANT UPDATE (state,lease_generation,lease_until,next_attempt_at,diagnostic_revision,diagnostic_updated_at,
    diagnostic_reason_code,terminal_at) ON push_deliveries TO iot_repository_probe;
GRANT INSERT,UPDATE ON push_delivery_attempts TO iot_repository_probe;
GRANT SELECT,INSERT,UPDATE ON workspace_idempotency_records TO iot_repository_probe;
GRANT SELECT,UPDATE(read_at) ON notifications TO iot_repository_probe;
GRANT INSERT ON outbox_events,outbox_consumptions TO iot_repository_probe;
GRANT EXECUTE ON FUNCTION public.assert_workspace_capable_admin(uuid) TO iot_repository_probe;
GRANT SELECT ON workspaces,memberships,membership_grants,workspace_runtime_quotas,
    workspace_notification_preferences,global_idempotency_records,audit_events,user_preferences,push_installations
    TO iot_batch3_observer;
""")
    hba = """local all postgres peer
local iot_platform_lab iot_repository_probe,iot_migrator,iot_batch3_observer scram-sha-256
local all all reject
host all all all reject
"""
    container = database.container
    container.docker.run('BATCH3_HBA', 'exec', '-i', container.identity, '/bin/sh', '-c',
                         f'cat > {CLUSTER}/pg_hba.conf', stdin=hba.encode())
    previous = database.sql('BATCH3_CONFIG_MARKER', 'SELECT pg_conf_load_time()::text;', database='postgres')
    if database.sql('BATCH3_RELOAD', 'SELECT pg_reload_conf()', database='postgres') != 't':
        raise ProbeError('BATCH3_HBA_RELOAD')
    for _ in range(20):
        if database.sql('BATCH3_CONFIG_MARKER', 'SELECT pg_conf_load_time()::text;', database='postgres') != previous:
            break
        await asyncio.sleep(0.1)
    else:
        raise ProbeError('BATCH3_HBA_RELOAD')


async def run_test(binary, environment, config, receipt):
    """Gửi profile riêng qua stdin và chỉ phát mã pass hoặc tọa độ lỗi kiểm thử đã lọc."""
    process = await asyncio.create_subprocess_exec(
        str(binary), '--ignored', '--exact', CASE, '--test-threads=1', stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
        env={key: environment[key] for key in ('SystemRoot', 'PATH')},
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(json.dumps(config).encode()), timeout=120)
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    if process.returncode or b'1 passed; 0 failed' not in output:
        location = re.search(rb'http_workspace_create\.rs:(\d+):(\d+)', output)
        if location:
            receipt.record(rustFailureLocation=':'.join(part.decode() for part in location.groups()))
        raise ProbeError('BATCH3_PROVIDER_FAILED')
    receipt.record(probe='passed', case=CASE)


def smoke_http(ready, password):
    """Đăng nhập thật và gọi provider bằng bearer; chỉ trả số route qua, không in login/cookie/token."""
    base_url = ready['url'] + '/api/v1'

    def request(path, headers=None, body=None, method=None):
        """Thực hiện HTTP loopback với deadline ngắn và trả status/body cho smoke trong memory."""
        data = None if body is None else json.dumps(body).encode()
        headers = {} if headers is None else dict(headers)
        if data is not None:
            headers['Content-Type'] = 'application/json'
        try:
            with urlopen(Request(base_url + path, headers=headers, data=data, method=method), timeout=10) as response:
                payload = response.read() if response.status == 204 else json.load(response)
                return response.status, payload, response.headers
        except HTTPError as error:
            return error.code, {}, {}

    def login_android():
        """Mở bearer session riêng của cùng Admin để kiểm scope logout."""
        status, login, _ = request('/auth/login', body={
            'email': ready['personas']['admin'], 'password': password, 'clientType': 'ANDROID',
        })
        if status != 200 or not isinstance(login.get('token'), str):
            raise ProbeError(f'BATCH3_HTTP_LOGIN_{status}')
        return {'Authorization': 'Bearer ' + login['token']}

    auth = login_android()
    scoped = {**auth, 'X-Workspace-Id': ready['workspaceA']}
    for path in ('/me', '/workspaces', '/notifications', '/events', '/push-deliveries', '/audit-logs'):
        status, _, _ = request(path, auth if path in ('/me', '/workspaces') else scoped)
        if status != 200:
            raise ProbeError(f'BATCH3_HTTP_SMOKE_READ_{status}')
    status, _, _ = request('/me/preferences', {**auth, 'If-Match': '"1"'},
                            {'displayTimezone': 'UTC'}, 'PATCH')
    if status != 200:
        raise ProbeError(f'BATCH3_HTTP_SMOKE_PROFILE_{status}')
    status, pref, _ = request('/me/workspace-notification-preferences', scoped)
    if status != 200:
        raise ProbeError(f'BATCH3_HTTP_SMOKE_PREFERENCE_{status}')
    status, _, _ = request('/me/workspace-notification-preferences',
                           {**scoped, 'If-Match': f'"{pref["revision"]}"'}, {'pushEnabled': True}, 'PATCH')
    if status != 200:
        raise ProbeError(f'BATCH3_HTTP_SMOKE_CAS_{status}')
    status, audit, headers = request('/audit-logs', scoped)
    if (status != 200 or headers.get('X-Audit-Coverage') != 'verified-batch3-http-v1'
            or not any(row['action'] == 'WORKSPACE_PUSH_PREFERENCE_CHANGED' for row in audit.get('items', ()))):
        raise ProbeError('BATCH3_HTTP_SMOKE_AUDIT_PROVENANCE')
    status, _, web = request('/auth/login', {'Origin': ready['webOrigin']}, {
        'email': ready['personas']['member'], 'password': password, 'clientType': 'WEB',
    })
    if status != 200 or not all(web.get(name) for name in ('Set-Cookie', 'X-Auth-Context-Id', 'X-CSRF-Token')):
        raise ProbeError(f'BATCH3_HTTP_WEB_LOGIN_{status}')
    browser = {
        'Origin': ready['webOrigin'], 'Cookie': web['Set-Cookie'].split(';', 1)[0],
        'X-Auth-Context-Id': web['X-Auth-Context-Id'], 'X-CSRF-Token': web['X-CSRF-Token'],
    }
    status, _, _ = request('/me/preferences', {**browser, 'If-Match': '"1"'},
                           {'displayTimezone': 'Asia/Saigon'}, 'PATCH')
    if status != 200:
        raise ProbeError(f'BATCH3_HTTP_WEB_MUTATION_{status}')
    sibling = login_android()
    for _ in range(2):
        status, payload, headers = request('/auth/logout', auth, method='POST')
        if status != 204 or payload != b'' or headers.get('Cache-Control') != 'no-store' or headers.get('Set-Cookie'):
            raise ProbeError(f'BATCH3_HTTP_APP_LOGOUT_{status}')
    status, _, _ = request('/me', auth)
    if status != 401:
        raise ProbeError(f'BATCH3_HTTP_REVOKED_SESSION_{status}')
    status, _, _ = request('/me', sibling)
    if status != 200:
        raise ProbeError(f'BATCH3_HTTP_OTHER_SESSION_{status}')
    status, payload, headers = request('/auth/logout', browser, method='POST')
    clear_cookie = 'iot_session=; Path=/api/v1; Secure; HttpOnly; SameSite=Lax; Max-Age=0'
    if (status != 204 or payload != b'' or headers.get('Cache-Control') != 'no-store'
            or headers.get('Set-Cookie') != clear_cookie):
        raise ProbeError(f'BATCH3_HTTP_WEB_LOGOUT_{status}')
    status, _, _ = request('/me', browser)
    if status != 401:
        raise ProbeError(f'BATCH3_HTTP_REVOKED_WEB_SESSION_{status}')
    status, _, _ = request('/me', {'Host': 'fixture.invalid'})
    if status != 421:
        raise ProbeError('BATCH3_HTTP_FOREIGN_HOST_NOT_REJECTED')


async def serve_http(binary, environment, config, receipt, smoke):
    """Khởi động handle Rust do runner sở hữu, validate marker và chứng minh đóng cổng theo cùng port."""
    process = await start_owned([str(binary), '--ignored', '--exact', CASE, '--test-threads=1', '--nocapture'],
                                {key: environment[key] for key in ('SystemRoot', 'PATH')})
    port = None
    try:
        process.stdin.write(json.dumps(config).encode())
        await process.stdin.drain()
        process.stdin.close()
        output = asyncio.get_running_loop().time() + 40
        marker = b'BATCH3_HTTP_READY '
        while asyncio.get_running_loop().time() < output:
            line = await asyncio.wait_for(process.stdout.readline(), timeout=max(0.1, output - asyncio.get_running_loop().time()))
            if not line:
                raise ProbeError('BATCH3_HTTP_START_FAILED')
            index = line.find(marker)
            if index >= 0:
                ready = json.loads(line[index + len(marker):])
                break
        else:
            raise ProbeError('BATCH3_HTTP_READY_TIMEOUT')
        match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})', ready.get('url', ''))
        if not match or set(ready) != {'url', 'webOrigin', 'workspaceA', 'workspaceB', 'personas'}:
            raise ProbeError('BATCH3_HTTP_READY_UNPROVEN')
        port = int(match.group(1))
        print('BATCH3_HTTP_READY ' + json.dumps(ready), flush=True)
        if smoke:
            await asyncio.to_thread(smoke_http, ready, config['serve']['password'])
            receipt.record(probe='passed', case='loopback-transport-smoke')
        else:
            print('Batch 3 fixture stops on Ctrl+C or after 45 minutes.', flush=True)
            try:
                await asyncio.wait_for(process.wait(), timeout=45 * 60)
            except TimeoutError:
                pass
            else:
                raise ProbeError('BATCH3_HTTP_PROCESS_EXITED')
            receipt.record(probe='served', case='loopback-fixture')
    finally:
        await stop_owned(process)
        if port is not None:
            prove_port_closed(port)


async def exercise(directory, receipt, session, run_id, serve, smoke, upgrade, target_dir):
    """Provision riêng, chạy kiểm chứng và tháo bridge/container đúng identity đã lưu."""
    environment, docker_path, cargo = tool_environment(directory)
    if target_dir is not None:
        # Dùng volume scratch riêng khi ổ mặc định không đủ chỗ, không đổi cache của worker khác.
        environment['CARGO_TARGET_DIR'] = str(target_dir.resolve())
    elif SHARED_TARGET.is_dir():
        # Cache chung theo volume, nhưng giữ artifact/fingerprint riêng theo worktree.
        # Cargo path-dependency cùng tên trong hai checkout có thể lấy nhầm binary khi dùng cùng target root.
        workspace_key = hashlib.sha256(os.fsencode(ROOT.resolve())).hexdigest()[:16]
        environment['CARGO_TARGET_DIR'] = str(SHARED_TARGET / f'batch3-provider-{workspace_key}')
    binary = None if upgrade else build_fixture(cargo, environment, receipt)
    docker_config = directory / 'docker'
    docker_config.mkdir()
    container = DatabaseContainer(Docker(docker_path, docker_config, environment), receipt, run_id, session)
    database = ProbeDatabase(container, receipt)
    bridge = None
    try:
        await container.create()
        await container.start()
        hook = (lambda filename: seed_upgrade_rows(database, filename)) if upgrade else None
        await database.bootstrap(MIGRATIONS, before_migration=hook)
        if upgrade:
            verify_candidate_catalog(database, receipt)
            return
        runtime, owner, observer = (secrets.token_hex(32) for _ in range(3))
        await grant_fixture(database, runtime, owner, observer)
        bridge = Bridge(container, receipt)
        await bridge.start()
        config = dict(
            database_port=bridge.port, runtime_password=runtime,
            custodian_username='iot_migrator', custodian_password=owner,
            observer_username='iot_batch3_observer', observer_password=observer,
        )
        if serve is None:
            await run_test(binary, environment, config, receipt)
        else:
            config['serve'] = serve
            await serve_http(binary, environment, config, receipt, smoke)
    finally:
        if bridge is not None:
            await bridge.close()
            container.prove_no_execs()
        if container.identity is not None:
            container.remove()
            receipt.record(cleanup='verified')


def main():
    """Opt-in fixture tự sở hữu; metadata test chỉ in sau khi cleanup và không chứa credential."""
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', required=True, action='store_true')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--serve', action='store_true', help='Run synthetic HTTP fixture on local loopback.')
    mode.add_argument('--http-smoke', action='store_true', help='Start a random loopback port, exercise HTTP, then stop.')
    mode.add_argument('--migration-upgrade', action='store_true', help='Verify Batch 3 upgrade and replay without an HTTP listener.')
    parser.add_argument('--port', type=int, default=None, help='Loopback port; default 3000 for Web and random for smoke.')
    parser.add_argument('--target-dir', type=Path, help='Session-owned Cargo target directory on a scratch volume.')
    args = parser.parse_args()
    serve = None
    if args.serve or args.http_smoke:
        port = args.port if args.port is not None else (3000 if args.serve else 0)
        if not (0 <= port <= 65535):
            parser.error('--port must be between 0 and 65535')
        if args.serve and not sys.stdin.isatty():
            parser.error('--serve requires an interactive terminal for the hidden fixture password prompt')
        password = getpass.getpass('New Batch 3 disposable password (all three personas): ') if args.serve else ('Aa1!' + secrets.token_hex(16))
        if not 12 <= len(password) <= 64:
            parser.error('Choose a disposable password of 12–64 characters')
        serve = dict(port=port, web_origin='http://localhost:5173', password=password)
    session = os.environ.get('AO_SESSION_ID')
    if not session:
        raise SystemExit('BATCH3_SESSION_LABEL_REQUIRED')
    run_id = str(uuid4())
    with tempfile.TemporaryDirectory(prefix='aims-batch3-provider-') as work:
        directory = Path(work)
        receipt = Receipt(directory, run_id, [], [], session)
        try:
            asyncio.run(exercise(directory, receipt, session, run_id, serve, args.http_smoke,
                                 args.migration_upgrade, args.target_dir))
        except KeyboardInterrupt:
            print(json.dumps({'status': 'stopped', 'cleanup': receipt.data['cleanup']}))
            return 0 if receipt.data['cleanup'] == 'verified' else 1
        except TimeoutError:
            print(json.dumps({'status': 'BATCH3_TIMEOUT', 'cleanup': receipt.data['cleanup']}))
            return 1
        except ProbeError as error:
            print(json.dumps({'status': str(error), 'cleanup': receipt.data['cleanup'],
                              'location': receipt.data.get('rustFailureLocation')}))
            return 1
        result = {'status': receipt.data['probe'], 'case': receipt.data['case'], 'cleanup': receipt.data['cleanup']}
        for optional in ('binarySha256', 'bundleSha256', 'migrationChecksums'):
            if optional in receipt.data:
                result[optional] = receipt.data[optional]
        print(json.dumps(result))
        return 0


if __name__ == '__main__':
    raise SystemExit(main())
