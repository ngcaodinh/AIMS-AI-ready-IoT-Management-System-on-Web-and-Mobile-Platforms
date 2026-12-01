"""Chạy đúng repository-probe Template trên PostgreSQL disposable, theo opt-in rõ ràng."""

import argparse
import asyncio
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import tempfile
from pathlib import Path
from uuid import uuid4

from repository_probe_database import DATABASE, ROLE, ProbeDatabase
from repository_probe_runtime import IMAGE, Bridge, DatabaseContainer, Docker, ProbeError, start_owned, stop_owned


ROOT = Path(__file__).resolve().parents[2]
TARGET = 'x86_64-pc-windows-gnu'
BUILD = ('build', '--locked', '--offline', '--features', 'repository-probe', '--bin', 'repository-probe')
TEMPLATE_CHECKS = (
    'PASS: normalized template create/read and two-pool publish CAS commit one complete version and audit',
    'PASS: direct template-version reads deny USER without an assigned device instead of granting tenant-wide schema access',
    'PASS: published template digest reconstructs from immutable version rows after root edits and v2 leaves device pin on v1',
    'PASS: template channel kind and direction persist independently and ENUM values above two-to-the-fifty-third remain exact',
    'PASS: invalid template, stale revision, USER draft administration and foreign-version selectors are denied without partial mutation',
)


class Receipt:
    """Journal nguyên tử, chỉ chứa metadata cleanup và bằng chứng đã lọc, giữ cả khi lỗi."""

    # Ghi marker trước mọi side effect và dùng directory mới do hệ điều hành cấp.
    def __init__(self, directory, run_id, workspaces, users, session):
        """Input
        Param: directory — thư mục temp do run sở hữu.
        Param: run_id — UUID dùng để ràng buộc container, role và config.
        Param: workspaces — hai fixture UUID synthetic.
        Param: users — UUID synthetic của các tài khoản đã chọn cho seed.
        Param: session — nhãn Orchestrator nếu có.
        """
        self.path = directory / 'custody.json'
        self.data = {}
        self.record(runId=run_id, imageRef=IMAGE, session=session, phase='template', database=DATABASE,
                    workspaceIds=workspaces, fixtureUserIds=users, build='notRun', probe='notRun',
                    process='notStarted', bridge='notStarted', role='notAttempted', container='notAttempted',
                    cleanup='pending', workFilesCleanup='pending')

    # Thay journal hoàn chỉnh để lần gián đoạn sau vẫn để lại receipt đọc được.
    def record(self, **fields):
        """Input
        Param: fields — các enum, mã lỗi và ID không bí mật đã được caller kiểm chứng.
        """
        self.data.update(fields)
        temporary = self.path.with_suffix('.pending')
        with temporary.open('w', encoding='utf-8') as output:
            json.dump(self.data, output, indent=2, sort_keys=True)
            output.write('\n')
            output.flush()
            os.fsync(output.fileno())
        temporary.replace(self.path)


# Không chạy khi CLI thiếu opt-in, và chỉ hỗ trợ phase có fixture, ACL, readback cùng contract.
def parse_args(argv=None):
    """Input
    Param: argv — đối số CLI tùy chọn cho kiểm thử không khởi tạo tài nguyên.
    Output: namespace chỉ chấp nhận cặp cờ disposable/template.
    """
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--phase', required=True, choices=('template',))
    return parser.parse_args(argv)


# Config tổng hợp đúng wire contract, password/key chỉ tồn tại trong bộ nhớ và private stdin.
def new_fixture():
    """Output: run UUID, config probe (private) và hai workspace UUID synthetic."""
    run_id = str(uuid4())
    config = {
        'phase': 'template', 'port': None, 'username': ROLE, 'password': secrets.token_hex(32),
        'limiterKey': list(secrets.token_bytes(32)), 'runId': run_id,
        'userIds': [str(uuid4()) for _ in range(7)],
        'emails': [f'probe-{run_id}-{index}@example.invalid' for index in range(14)],
    }
    return run_id, config, [str(uuid4()), str(uuid4())]


# Chỉ chạy target Windows GNU pin bởi backend; toolchain/probe không kế thừa env ứng dụng.
def tool_environment(directory):
    """Input
    Param: directory — run directory chứa build target riêng và config Docker rỗng.
    Output: env allowlist cùng đường dẫn tuyệt đối Docker/Cargo.
    Errors: thiếu prerequisite thì không tạo cluster hoặc mở port.
    """
    if os.name != 'nt':
        raise ProbeError('WINDOWS_GNU_REQUIRED')
    system_root = Path(os.environ.get('SystemRoot', r'C:\Windows'))
    docker = Path(r'C:\Program Files\Docker\Docker\resources\bin\docker.exe')
    cargo_home = Path.home() / '.cargo'
    rustup_home = Path.home() / '.rustup'
    linker = Path(r'C:\msys64\ucrt64\bin')
    cargo = cargo_home / 'bin/cargo.exe'
    if not all(path.is_file() for path in (docker, cargo, linker / 'gcc.exe')):
        raise ProbeError('WINDOWS_TOOLCHAIN_OR_DOCKER_REQUIRED')
    environment = {
        'SystemRoot': str(system_root), 'TEMP': str(directory), 'TMP': str(directory),
        'PATH': os.pathsep.join(map(str, (linker, system_root / 'System32', system_root))),
        'CARGO_HOME': str(cargo_home), 'RUSTUP_HOME': str(rustup_home),
        'CARGO_TARGET_DIR': str(directory / 'target'), 'CARGO_NET_OFFLINE': 'true',
    }
    return environment, docker, cargo


# Build từ checkout hiện tại vào target trống để binary chính xác không thể là artifact cũ.
def build_binary(directory, environment, cargo, receipt):
    """Input
    Param: directory — target build riêng của run.
    Param: environment — biến allowlist của Rustup/Cargo/Windows.
    Param: cargo — đường dẫn tuyệt đối của Cargo.
    Param: receipt — lưu trạng thái và SHA-256 để QA đối chiếu executable.
    Output: đường dẫn tới đúng binary repository-probe.
    """
    receipt.record(build='started')
    try:
        process = subprocess.Popen([str(cargo), *BUILD, '--target', TARGET], cwd=ROOT / 'backend',
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   env=environment)
    except OSError:
        receipt.record(build='notStarted')
        raise
    try:
        receipt.record(cargoPid=process.pid)
        exit_code = process.wait(timeout=600)
    except BaseException:
        # Reap Cargo theo handle, vẫn giữ target vì chưa có proof cho rustc/linker con của Cargo.
        if process.returncode is None:
            process.kill()
            process.wait(timeout=10)
        raise
    receipt.record(build='exited', cargoExitCode=exit_code)
    binary = directory / 'target' / TARGET / 'debug/repository-probe.exe'
    if exit_code or not binary.is_file():
        raise ProbeError('PROBE_BUILD_FAILED')
    with binary.open('rb') as built:
        digest = hashlib.file_digest(built, 'sha256').hexdigest()
    receipt.record(build='passed', binarySha256=digest, cargoTarget=TARGET)
    return binary


# Chỉ cho phép các check tĩnh đúng phase, không in stdout/stderr thô hay thông tin từ config.
def probe_check_count(code, output):
    """Input
    Param: code — exit status sau khi reap child.
    Param: output — stdout riêng của binary, có thể chứa failure diagnostic.
    Output: số invariant đã chứng minh nếu toàn bộ receipt đúng.
    """
    if code != 0:
        # Chỉ nhận tiến độ từ các literal biết trước và đầu ra theo nhánh FAIL của Rust.
        prefix = re.fullmatch(rb'FAIL:[^\r\n]{1,256}; completed=(\[.*\])\r?\n?', output)
        if prefix:
            try:
                completed = json.loads(prefix[1])
                if isinstance(completed, list) and completed == list(TEMPLATE_CHECKS[:len(completed)]):
                    raise ProbeError(f'TEMPLATE_PROBE_FAILED_AFTER_{len(completed)}_CHECKS')
            except (ValueError, UnicodeError):
                pass
        raise ProbeError('TEMPLATE_PROBE_EXIT_FAILED')
    try:
        if json.loads(output) == list(TEMPLATE_CHECKS):
            return len(TEMPLATE_CHECKS)
    except (ValueError, UnicodeError):
        pass
    raise ProbeError('TEMPLATE_OUTPUT_UNPROVEN')


# Child thuộc runner từ khi spawn tới khi reap, kể cả timeout hoặc cancellation.
async def run_template(binary, config, environment, receipt):
    """Input
    Param: binary — executable vừa build và hash cho exact target.
    Param: config — JSON private feed qua pipe, bao gồm port của bridge.
    Param: environment — env tối thiểu để Windows mở executable.
    Param: receipt — custody lưu PID và kết quả reap, không lưu config.
    Output: số check Template được phép ghi vào evidence.
    """
    receipt.record(process='spawnPending', probe='started')
    process = None
    try:
        process = await start_owned([str(binary)], {'SystemRoot': environment['SystemRoot'], 'PATH': environment['PATH']})
        receipt.record(process='owned', probePid=process.pid)
        try:
            output, _ = await asyncio.wait_for(process.communicate(json.dumps(config).encode()), timeout=120)
        except TimeoutError:
            raise ProbeError('TEMPLATE_PROBE_TIMEOUT') from None
        return probe_check_count(process.returncode, output)
    except OSError:
        # Spawn báo OSError trước khi trả handle, do đó không có child đã được tạo.
        if process is None:
            receipt.record(process='notStarted')
        raise ProbeError('TEMPLATE_PROCESS_IO') from None
    except asyncio.CancelledError:
        if process is None:
            # start_owned đợi spawn settle và reap trước khi phát lại cancellation.
            receipt.record(process='reapedDuringSpawnCancellation')
        raise
    finally:
        if process is not None:
            await stop_owned(process)
            receipt.record(process='reaped', probeExitCode=process.returncode)


# Cleanup đảo chiều acquisition; khi thiếu proof giữ cluster và journal để điều tra đúng custody.
async def exercise(directory, receipt, run_id, config, workspaces, session):
    """Input
    Param: directory — thư mục temp private của run.
    Param: receipt — journal ghi trước mỗi side effect.
    Param: run_id — UUID gắn container, role và config.
    Param: config — stdin private cấp cho exact Template binary.
    Param: workspaces — UUID scope do runner seed.
    Param: session — nhãn Orchestrator nếu có.
    """
    environment, docker_path, cargo = tool_environment(directory)
    docker_config = directory / 'docker'
    docker_config.mkdir()
    docker = Docker(docker_path, docker_config, environment)
    receipt.record(dockerDaemonId=docker.daemon_id)
    container = DatabaseContainer(docker, receipt, run_id, session)
    database = ProbeDatabase(container, receipt)
    bridge = None
    try:
        # Ctrl+C được chuyển thành cancellation ở lần yield kế tiếp. Chỉ yield sau khi bước trước đã ghi custody.
        await asyncio.sleep(0)
        binary = build_binary(directory, environment, cargo, receipt)
        await asyncio.sleep(0)
        await container.create()
        await asyncio.sleep(0)
        await container.start()
        await asyncio.sleep(0)
        await database.bootstrap(ROOT / 'backend/migrations')
        await asyncio.sleep(0)
        database.seed(config, workspaces)
        await asyncio.sleep(0)
        database.provision(config['password'])
        await asyncio.sleep(0)
        container.prove(running=True)
        await asyncio.sleep(0)
        bridge = Bridge(container, receipt)
        await bridge.start()
        await asyncio.sleep(0)
        config['port'] = bridge.port
        count = await run_template(binary, config, environment, receipt)
        if bridge.failed:
            raise ProbeError('RELAY_RUNTIME')
        receipt.record(probe='binaryPassed', probeChecks=count)
        receipt.record(probe='passed', templateReadback=database.readback(workspaces[0]))
    except ProbeError as error:
        receipt.record(executionError=str(error))
        raise
    finally:
        # Cancellation lúc chờ teardown không được hủy task đang giữ các handle. Đợi proof rồi mới báo hủy.
        teardown = asyncio.create_task(cleanup(receipt, bridge, database, container))
        try:
            await asyncio.shield(teardown)
        except asyncio.CancelledError:
            await teardown
            raise


# Chỉ xóa container khi exact port, child/relay và role đều có readback hoặc chưa được tạo.
async def cleanup(receipt, bridge, database, container):
    """Input
    Param: receipt — state của child chính đã được persist.
    Param: bridge — listener/relay handle nếu đã khởi tạo.
    Param: database — phạm vi role có marker và OID của run.
    Param: container — full ID của engine disposable.
    """
    try:
        if bridge is not None:
            await bridge.close()
        if receipt.data.get('build') == 'started':
            raise ProbeError('BUILD_PROCESS_EXIT_UNPROVEN')
        if receipt.data['process'] in ('spawnPending', 'owned'):
            raise ProbeError('PROCESS_EXIT_UNPROVEN')
        if bridge is not None:
            container.prove_no_execs()
        database.remove_role()
        if container.identity is not None:
            container.remove()
        elif receipt.data['container'] != 'notAttempted':
            raise ProbeError('CONTAINER_ID_UNPROVEN')
        receipt.record(cleanup='verified')
    except (ProbeError, OSError, TimeoutError) as error:
        receipt.record(cleanup='retained', cleanupError=str(error) if isinstance(error, ProbeError) else 'CLEANUP_IO')
        raise ProbeError('CUSTODY_RETAINED') from None


# Chỉ xóa build/config sinh dưới đúng run directory sau cleanup đã có proof.
def remove_work_files(directory, receipt):
    """Input
    Param: directory — temp directory riêng, cùng parent với receipt đã lưu.
    Param: receipt — journal còn giữ lại sau khi đã xóa build/config.
    """
    if directory.resolve() != receipt.path.parent or directory.parent != Path(tempfile.gettempdir()).resolve():
        raise ProbeError('WORK_DIRECTORY_UNPROVEN')
    target = directory / 'target'
    if target.exists():
        if target.resolve() != target:
            raise ProbeError('BUILD_DIRECTORY_UNPROVEN')
        shutil.rmtree(target)
    docker_config = directory / 'docker'
    if docker_config.exists():
        docker_config.rmdir()


# Chỉ xuất receipt metadata hoặc mã lỗi đã lọc, không traceback hoặc output thô của các child.
def main(argv=None):
    """Input
    Param: argv — CLI opt-in truyền sang parser.
    Output: 0 khi Template và toàn bộ cleanup đã được chứng minh, khác 0 khi thiếu bất kỳ proof.
    """
    parse_args(argv)
    run_id, config, workspaces = new_fixture()
    session = os.environ.get('AO_SESSION_ID', '')
    if session and not re.fullmatch(r'[A-Za-z0-9._-]{1,100}', session):
        print(json.dumps({'result': 'blocked', 'error': 'SESSION_LABEL_SHAPE'}))
        return 1
    receipt = None
    error = None
    try:
        directory = Path(tempfile.mkdtemp(prefix=f'iot-template-probe-{run_id}-')).resolve()
        receipt = Receipt(directory, run_id, workspaces, [config['userIds'][index] for index in (1, 5, 6)], session)
        asyncio.run(exercise(directory, receipt, run_id, config, workspaces, session))
    except ProbeError as failure:
        error = str(failure)
    except (KeyboardInterrupt, asyncio.CancelledError):
        error = 'PROBE_INTERRUPTED'
    except subprocess.TimeoutExpired:
        error = 'BUILD_TIMEOUT'
    except (OSError, ValueError, RuntimeError):
        error = 'PREFLIGHT_OR_RUN_IO'
    if receipt is None:
        print(json.dumps({'result': 'blocked', 'error': error or 'CUSTODY_CREATE_FAILED'}))
        return 1
    terminal = {'workFilesCleanup': 'retained'}
    if receipt.data['cleanup'] == 'verified' or (
        receipt.data['cleanup'] == 'pending' and receipt.data['build'] in ('notRun', 'notStarted')
        and receipt.data['container'] == 'notAttempted' and receipt.data['process'] == 'notStarted'
    ):
        # Proof tài nguyên độc lập với filesystem. Lỗi xóa file vẫn phải đi qua lần ghi terminal.
        terminal['cleanup'] = 'verified'
        try:
            remove_work_files(directory, receipt)
        except (OSError, ProbeError) as failure:
            work_error = str(failure) if isinstance(failure, ProbeError) else 'WORK_FILE_CLEANUP_IO'
            terminal['workFilesCleanupError'] = work_error
            error = error or work_error
        except KeyboardInterrupt:
            terminal['workFilesCleanupError'] = 'WORK_FILE_CLEANUP_INTERRUPTED'
            error = error or terminal['workFilesCleanupError']
        else:
            terminal['workFilesCleanup'] = 'removed'
    else:
        error = error or 'CUSTODY_UNPROVEN'
    try:
        receipt.record(**terminal, result='failed' if error else 'passed', error=error)
    except (OSError, ProbeError):
        # In đường dẫn journal đã ghi trước side effects ngay cả khi không thể cập nhật trạng thái cuối.
        error = 'TERMINAL_RECEIPT_IO'
    print(json.dumps({'result': 'failed' if error else 'passed', 'error': error, 'receipt': str(receipt.path)}))
    return int(error is not None)


if __name__ == '__main__':
    raise SystemExit(main())
