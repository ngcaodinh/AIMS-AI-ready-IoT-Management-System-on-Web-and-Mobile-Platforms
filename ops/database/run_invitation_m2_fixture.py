"""Chạy riêng fixture HTTP invitation M2 dưới iot_runtime trên PostgreSQL disposable."""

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

from repository_probe_database import CLUSTER, DATABASE, ProbeDatabase, migrations
from repository_probe_runtime import Bridge, DatabaseContainer, Docker, ProbeError, start_owned, stop_owned
from run_repository_probe import ROOT, TARGET, Receipt, remove_work_files, tool_environment


TEST = 'http_workspace_invitations_m2'
CASE = 'invitation_m2_runtime_fixture'
MIGRATIONS = ROOT / 'backend/migrations'
BUILD = ('test', '--offline', '--locked', '--jobs', '2', '--features', 'http-server',
         '--test', TEST, '--no-run', '--message-format=json', '--target', TARGET)
HBA = f'''local all postgres peer
local {DATABASE} iot_runtime,iot_m2_observer scram-sha-256
local all all reject
host all all all reject
'''


def new_fixture(run_id):
    """Tạo UUID/digest cho owner seed và config bí mật chỉ đưa tới test qua private stdin."""
    variables = {key: str(uuid4()) for key in (
        'workspace', 'foreign_workspace', 'used_invite', 'clock_invite', 'receipt', 'other_receipt',
    )}
    config = {key: variables[key] for key in ('workspace', 'used_invite', 'clock_invite', 'receipt', 'other_receipt')}
    for name in ('admin', 'member', 'foreign'):
        token = secrets.token_hex(32)
        variables[name] = str(uuid4())
        variables[f'{name}_email'] = f'{name}-{run_id}@example.invalid'
        variables[f'{name}_context'] = str(uuid4())
        variables[f'{name}_session'] = str(uuid4())
        variables[f'{name}_digest'] = hashlib.sha256(token.encode('ascii')).hexdigest()
        config[f'{name}_token'] = token
    for name in ('used', 'clock'):
        variables[f'{name}_email'] = f'{name}-{run_id}@example.invalid'
    config.update(runtime_password=secrets.token_hex(32), observer_password=secrets.token_hex(32),
                  key=secrets.token_hex(24), email=f'new-{run_id}@example.invalid',
                  signing_key=list(secrets.token_bytes(32)))
    variables['key_digest'] = hashlib.sha256(config['key'].encode('ascii')).hexdigest()
    return config, variables


def build_test(directory, environment, cargo, receipt):
    """Build đúng test executable và lưu SHA-256, không bắt đầu cluster nếu build thất bại."""
    receipt.record(build='started')
    try:
        built = subprocess.run([str(cargo), *BUILD], cwd=ROOT / 'backend', env=environment,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=600, check=False)
    except OSError:
        receipt.record(build='notStarted')
        raise
    receipt.record(build='exited', cargoExitCode=built.returncode)
    if built.returncode:
        raise ProbeError('M2_BUILD_FAILED')
    artifacts = [json.loads(line) for line in built.stdout.splitlines() if line.startswith(b'{')]
    binaries = [Path(item['executable']).resolve() for item in artifacts
                if item.get('reason') == 'compiler-artifact' and item.get('executable')
                and item['target']['name'] == TEST and item['target']['kind'] == ['test']]
    if len(binaries) != 1 or not binaries[0].is_file() or not binaries[0].is_relative_to(directory / 'target'):
        raise ProbeError('M2_BUILD_ARTIFACT_UNPROVEN')
    with binaries[0].open('rb') as binary:
        receipt.record(build='passed', binarySha256=hashlib.file_digest(binary, 'sha256').hexdigest())
    return binaries[0]


async def provision(database, config, variables):
    """Tạo SCRAM login fixture, seed qua role owner và chứng minh HBA chỉ mở hai role hẹp."""
    container = database.container
    container.prove(running=True)
    # Hai giá trị chỉ tới psql Unix socket qua stdin; không đưa vào argv, journal hoặc Docker log.
    runtime, observer = (config[f'{role}_password'] for role in ('runtime', 'observer'))
    if not all(re.fullmatch(r'[0-9a-f]{64}', value) for value in (runtime, observer)):
        raise ProbeError('M2_PASSWORD_SHAPE')
    database.sql('M2_ROLES', f"""
SET password_encryption='scram-sha-256';
ALTER ROLE iot_runtime LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '{runtime}';
CREATE ROLE iot_m2_observer LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '{observer}';
""")
    source = (Path(__file__).with_name('invitation_m2_fixture.sql')).read_text(encoding='utf-8')
    database.sql('M2_FIXTURE', source, variables=tuple(variables.items()))
    container.docker.run('M2_HBA_INSTALL', 'exec', '-i', container.identity, '/bin/sh', '-c',
                         f'cat > {CLUSTER}/pg_hba.conf', stdin=HBA.encode('ascii'))
    previous = database.sql('M2_HBA_LOAD_MARKER', 'SELECT pg_conf_load_time()::text;')
    if database.sql('M2_HBA_RELOAD', 'SELECT pg_reload_conf();') != 't':
        raise ProbeError('M2_HBA_RELOAD_UNPROVEN')
    # pg_reload_conf chỉ gửi signal. Đợi marker mới để login SCRAM không đua với HBA cũ.
    for _ in range(20):
        loaded = database.sql('M2_HBA_LOAD_MARKER', 'SELECT pg_conf_load_time()::text;')
        if loaded != previous:
            break
        await asyncio.sleep(0.1)
    else:
        raise ProbeError('M2_HBA_RELOAD_UNPROVEN')
    actual = database.sql('M2_HBA_READBACK', '''
SELECT json_agg(json_build_array(type,database,user_name,address,auth_method,error) ORDER BY rule_number)
FROM pg_hba_file_rules;
''', database='postgres')
    expected = [
        ['local', ['all'], ['postgres'], None, 'peer', None],
        ['local', [DATABASE], ['iot_runtime', 'iot_m2_observer'], None, 'scram-sha-256', None],
        ['local', ['all'], ['all'], None, 'reject', None],
        ['host', ['all'], ['all'], 'all', 'reject', None],
    ]
    if json.loads(actual) != expected:
        raise ProbeError('M2_HBA_READBACK_MISMATCH')
    database.receipt.record(role='fixtureRuntimeAndObserverProvisioned')


async def run_test(binary, config, environment, receipt):
    """Chạy một case ignored đã pin; chỉ chấp nhận một kết quả thành công và không in stdout thô."""
    receipt.record(process='spawnPending', probe='started')
    process = None
    try:
        process = await start_owned([str(binary), '--ignored', '--exact', CASE, '--test-threads=1'],
                                    {key: environment[key] for key in ('SystemRoot', 'PATH')})
        receipt.record(process='owned', probePid=process.pid)
        output, _ = await asyncio.wait_for(process.communicate(json.dumps(config).encode('utf-8')), timeout=120)
        if process.returncode or f'test {CASE} ... ok'.encode() not in output or b'1 passed; 0 failed' not in output:
            # Chỉ giữ tọa độ Rust có định dạng cố định, không giữ giá trị response hoặc credentials.
            location = re.search(rb'http_workspace_invitations_m2\.rs:(\d+):(\d+)', output)
            if location:
                receipt.record(rustFailureLocation=':'.join(part.decode('ascii') for part in location.groups()))
            raise ProbeError('M2_HTTP_FIXTURE_FAILED')
        receipt.record(probe='passed', probeChecks=1,
                       runtimeCheckout='iot_runtime', observerCheckout='iot_m2_observer')
    except OSError:
        if process is None:
            receipt.record(process='notStarted')
        raise
    except asyncio.CancelledError:
        if process is None:
            receipt.record(process='reapedDuringSpawnCancellation')
        raise
    finally:
        if process is not None:
            await stop_owned(process)
            receipt.record(process='reaped', probeExitCode=process.returncode)


async def cleanup(receipt, bridge, container):
    """Đóng bridge/reap relay trước khi xóa exact cluster; role và dữ liệu mất cùng tmpfs."""
    try:
        if bridge is not None:
            await bridge.close()
        if receipt.data['process'] in ('spawnPending', 'owned'):
            raise ProbeError('M2_PROCESS_EXIT_UNPROVEN')
        if container.identity is not None:
            if bridge is not None:
                container.prove_no_execs()
            container.remove()
        elif receipt.data['container'] != 'notAttempted':
            raise ProbeError('M2_CONTAINER_ID_UNPROVEN')
        receipt.record(cleanup='verified', fixtureStorage='removedWithDisposableCluster')
    except (ProbeError, OSError, TimeoutError):
        receipt.record(cleanup='retained')
        raise ProbeError('M2_CUSTODY_RETAINED') from None


async def exercise(directory, receipt, run_id, config, variables, session):
    """Đi theo chính xác build → bootstrap → ACL/seed → bridge → HTTP → cleanup."""
    environment, docker_path, cargo = tool_environment(directory)
    binary = build_test(directory, environment, cargo, receipt)
    docker_config = directory / 'docker'
    docker_config.mkdir()
    docker = Docker(docker_path, docker_config, environment)
    receipt.record(dockerDaemonId=docker.daemon_id)
    container = DatabaseContainer(docker, receipt, run_id, session)
    database = ProbeDatabase(container, receipt)
    bridge = None
    try:
        await container.create()
        await container.start()
        await database.bootstrap(MIGRATIONS)
        await asyncio.sleep(0)
        await provision(database, config, variables)
        await asyncio.sleep(0)
        bridge = Bridge(container, receipt)
        await bridge.start()
        config['port'] = bridge.port
        await run_test(binary, config, environment, receipt)
        if bridge.failed:
            raise ProbeError('M2_RELAY_RUNTIME')
    finally:
        teardown = asyncio.create_task(cleanup(receipt, bridge, container))
        try:
            await asyncio.shield(teardown)
        except asyncio.CancelledError:
            await teardown
            raise


def main(argv=None):
    """Yêu cầu opt-in, checkout C sạch và prefix 0028; xuất chỉ custody hoặc mã lỗi đã lọc."""
    parser = argparse.ArgumentParser(description='Run the disposable FEAT-TN-066 M2 HTTP fixture.', allow_abbrev=False)
    parser.add_argument('--disposable', required=True, action='store_true')
    parser.parse_args(argv)
    receipt = None
    error = None
    try:
        temp = Path(tempfile.gettempdir()).resolve()
        if ROOT.drive.casefold() != 'c:' or temp.drive.casefold() != 'c:':
            raise ProbeError('M2_C_ONLY')
        session = os.environ.get('AO_SESSION_ID', '')
        if session and not re.fullmatch(r'[A-Za-z0-9._-]{1,100}', session):
            raise ProbeError('M2_SESSION_LABEL')
        head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
        if not re.fullmatch(r'[a-f0-9]{40}', head) or subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT):
            raise ProbeError('M2_CHECKOUT_NOT_PINNED')
        sources = migrations(MIGRATIONS)
        if not sources or sources[-1][0] != '0028_device_metadata.sql':
            raise ProbeError('M2_PREFIX_NOT_0028')
        run_id = str(uuid4())
        config, variables = new_fixture(run_id)
        directory = Path(tempfile.mkdtemp(prefix=f'iot-invitation-m2-{run_id}-', dir=temp)).resolve()
        receipt = Receipt(directory, run_id, [variables['workspace'], variables['foreign_workspace']],
                          [variables[name] for name in ('admin', 'member', 'foreign')], session)
        receipt.record(phase='invitationM2Runtime', sourceCommit=head)
        asyncio.run(exercise(directory, receipt, run_id, config, variables, session))
    except ProbeError as failure:
        error = str(failure)
    except (KeyboardInterrupt, asyncio.CancelledError):
        error = 'M2_INTERRUPTED'
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        error = 'M2_RUN_IO'
    if receipt is None:
        print(json.dumps({'result': 'blocked', 'error': error}))
        return 1
    if receipt.data['cleanup'] == 'verified' or (
        receipt.data['container'] == 'notAttempted' and receipt.data['build'] != 'started'
    ):
        try:
            remove_work_files(receipt.path.parent, receipt)
            receipt.record(workFilesCleanup='removed')
        except (OSError, ProbeError):
            error = error or 'M2_WORK_CLEANUP'
    else:
        error = error or 'M2_CUSTODY_UNPROVEN'
    receipt.record(result='failed' if error else 'passed', error=error)
    print(json.dumps({'result': receipt.data['result'], 'error': error, 'receipt': str(receipt.path)}))
    return int(error is not None)


if __name__ == '__main__':
    raise SystemExit(main())
