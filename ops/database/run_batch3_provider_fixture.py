"""Kiểm chứng HTTP provider Batch 3 trên PostgreSQL riêng có nhãn Orchestrator."""

import argparse
import asyncio
import hashlib
import json
import os
import re
import secrets
import subprocess
import tempfile
from pathlib import Path
from uuid import uuid4

from repository_probe_database import CLUSTER, ProbeDatabase
from repository_probe_runtime import Bridge, DatabaseContainer, Docker, ProbeError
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
    workspace_runtime_quotas,workspace_notification_preferences,global_idempotency_records,push_installations TO iot_repository_probe;
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,correlation_id,
    client_type,resource_type,resource_id,reason_code,redacted_diff),
    SELECT(workspace_id,audit_event_id,created_at,actor_user_id,event_type,resource_type,resource_id,
    outcome,correlation_id,reason_code,occurred_at,redacted_diff) ON audit_events TO iot_repository_probe;
GRANT SELECT ON events,rules,devices,rule_executions,push_deliveries,push_delivery_attempts TO iot_repository_probe;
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


async def exercise(directory, receipt, session, run_id):
    """Provision riêng, chạy kiểm chứng và tháo bridge/container đúng identity đã lưu."""
    environment, docker_path, cargo = tool_environment(directory)
    if SHARED_TARGET.is_dir():
        environment['CARGO_TARGET_DIR'] = str(SHARED_TARGET)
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
        await run_test(binary, environment, dict(
            database_port=bridge.port, runtime_password=runtime,
            custodian_username='iot_migrator', custodian_password=owner,
            observer_username='iot_batch3_observer', observer_password=observer,
        ), receipt)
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
    parser.parse_args()
    session = os.environ.get('AO_SESSION_ID')
    if not session:
        raise SystemExit('BATCH3_SESSION_LABEL_REQUIRED')
    run_id = str(uuid4())
    with tempfile.TemporaryDirectory(prefix='aims-batch3-provider-') as work:
        directory = Path(work)
        receipt = Receipt(directory, run_id, [], [], session)
        try:
            asyncio.run(exercise(directory, receipt, session, run_id))
        except ProbeError as error:
            print(json.dumps({'status': str(error), 'cleanup': receipt.data['cleanup'],
                              'location': receipt.data.get('rustFailureLocation')}))
            return 1
        print(json.dumps({'status': 'passed', 'case': CASE, 'cleanup': receipt.data['cleanup'],
                          'binarySha256': receipt.data['binarySha256']}))
        return 0


if __name__ == '__main__':
    raise SystemExit(main())
