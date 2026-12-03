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

from repository_probe_database import CLUSTER, ProbeDatabase
from repository_probe_runtime import (
    Bridge, DatabaseContainer, Docker, ProbeError, prove_port_closed, start_owned, stop_owned,
)
from run_repository_probe import ROOT, Receipt, tool_environment


TEST = 'http_workspace_create'
CASE = 'provider_batch3_preferences_compare_and_swap'
SHARED_TARGET = Path('C:/ao-cargo-target')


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
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,correlation_id,
    client_type,resource_type,resource_id,reason_code,redacted_diff),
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
                return response.status, json.load(response), response.headers
        except HTTPError as error:
            return error.code, {}, {}

    status, login, _ = request('/auth/login', body={
        'email': ready['personas']['admin'], 'password': password, 'clientType': 'ANDROID',
    })
    if status != 200 or not isinstance(login.get('token'), str):
        raise ProbeError(f'BATCH3_HTTP_LOGIN_{status}')
    auth = {'Authorization': 'Bearer ' + login['token']}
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


async def exercise(directory, receipt, session, run_id, serve, smoke):
    """Provision riêng, chạy kiểm chứng và tháo bridge/container đúng identity đã lưu."""
    environment, docker_path, cargo = tool_environment(directory)
    if SHARED_TARGET.is_dir():
        # Cache chung theo volume, nhưng giữ artifact/fingerprint riêng theo worktree.
        # Cargo path-dependency cùng tên trong hai checkout có thể lấy nhầm binary khi dùng cùng target root.
        workspace_key = hashlib.sha256(os.fsencode(ROOT.resolve())).hexdigest()[:16]
        environment['CARGO_TARGET_DIR'] = str(SHARED_TARGET / f'batch3-provider-{workspace_key}')
    binary = build_fixture(cargo, environment, receipt)
    docker_config = directory / 'docker'
    docker_config.mkdir()
    container = DatabaseContainer(Docker(docker_path, docker_config, environment), receipt, run_id, session)
    database = ProbeDatabase(container, receipt)
    bridge = None
    try:
        await container.create()
        await container.start()
        await database.bootstrap(ROOT / 'backend/migrations')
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
    parser.add_argument('--port', type=int, default=None, help='Loopback port; default 3000 for Web and random for smoke.')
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
            asyncio.run(exercise(directory, receipt, session, run_id, serve, args.http_smoke))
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
        print(json.dumps({'status': receipt.data['probe'], 'case': receipt.data['case'], 'cleanup': receipt.data['cleanup'],
                          'binarySha256': receipt.data['binarySha256']}))
        return 0


if __name__ == '__main__':
    raise SystemExit(main())
