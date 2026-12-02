"""Chạy đúng repository-probe Template trên PostgreSQL disposable, theo opt-in rõ ràng."""

import argparse
import asyncio
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path, PureWindowsPath
from uuid import uuid4

from repository_probe_database import DATABASE, ROLE, ProbeDatabase
from repository_probe_runtime import IMAGE, Bridge, DatabaseContainer, Docker, ProbeError, start_owned, stop_owned


ROOT = Path(__file__).resolve().parents[2]
TARGET = 'x86_64-pc-windows-gnu'
BUILD = ('build', '--locked', '--offline', '--features', 'repository-probe', '--bin', 'repository-probe')
CARGO_SHARED_CACHE_ENV = 'AIMS_SHARED_CARGO_TARGET_DIR'
CARGO_SHARED_CACHE_ROOT = PureWindowsPath('C:/ao-cargo-target')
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


def cargo_checkout_identity(checkout_root=ROOT):
    """Tạo danh tính SHA-256 theo đường dẫn checkout đã chuẩn hóa trên Windows.

    Input
    Param: checkout_root — thư mục repository chứa backend cần build.
    Output: SHA-256 ổn định dùng để tách target của các checkout.
    """
    resolved = Path(checkout_root).resolve(strict=True)
    if not resolved.is_dir():
        raise ProbeError('CARGO_CHECKOUT_PATH')
    normalized = os.path.normcase(str(resolved))
    return hashlib.sha256(normalized.encode('utf-8')).hexdigest()


def shared_cargo_target_path(configured_root, checkout_root=ROOT):
    """Chỉ nhận root cache đã duyệt và trả target con riêng của checkout hiện hành.

    Input
    Param: configured_root — giá trị opt-in từ môi trường parent.
    Param: checkout_root — root dùng làm identity của target Cargo.
    Output: target chia sẻ đã định danh hoặc None nếu opt-in chưa bật.
    Errors: ProbeError nếu platform hoặc đường dẫn không khớp allowlist.
    """
    if configured_root is None:
        return None
    if (os.name != 'nt'
            or PureWindowsPath(configured_root) != CARGO_SHARED_CACHE_ROOT):
        raise ProbeError('SHARED_CARGO_CACHE_PATH')
    return Path(str(CARGO_SHARED_CACHE_ROOT)) / cargo_checkout_identity(checkout_root)


def assert_no_reparse_components(path):
    """Từ chối symlink/junction trên mọi thành phần tồn tại của target cache.

    Input
    Param: path — đường dẫn tuyệt đối được kiểm tra trước khi Cargo đọc hoặc ghi.
    Errors: ProbeError nếu path tương đối hoặc chứa thành phần reparse.
    """
    candidate = Path(path)
    if not candidate.is_absolute():
        raise ProbeError('SHARED_CARGO_CACHE_PATH')
    current = Path(candidate.anchor)
    # Cờ 0x400 là FILE_ATTRIBUTE_REPARSE_POINT trên Windows, gồm cả junction.
    reparse_flag = getattr(stat, 'FILE_ATTRIBUTE_REPARSE_POINT', 0x400)
    for component in candidate.parts[1:]:
        current /= component
        try:
            metadata = current.lstat()
        except FileNotFoundError:
            continue
        if current.is_symlink() or getattr(metadata, 'st_file_attributes', 0) & reparse_flag:
            raise ProbeError('SHARED_CARGO_CACHE_REPARSE')


def prepare_shared_cargo_target(target_dir):
    """Tạo target con đã allowlist sau kiểm tra reparse trước và sau khi tạo.

    Input
    Param: target_dir — child path được suy ra từ root cố định và checkout identity.
    Output: thư mục target chia sẻ sẵn sàng cho Cargo.
    Errors: ProbeError nếu path không nằm đúng namespace hoặc có reparse point.
    Side effects: tạo cache nếu thiếu; runner không xóa nội dung cache này.
    """
    target = Path(target_dir)
    cache_root = Path(str(CARGO_SHARED_CACHE_ROOT))
    if target.parent != cache_root or not re.fullmatch(r'[0-9a-f]{64}', target.name):
        raise ProbeError('SHARED_CARGO_CACHE_PATH')
    assert_no_reparse_components(target)
    target.mkdir(parents=True, exist_ok=True)
    assert_no_reparse_components(target)
    if not target.is_dir():
        raise ProbeError('SHARED_CARGO_CACHE_PATH')
    return target


def cargo_target_directory(run_directory, shared_target):
    """Giữ target per-run mặc định hoặc trả target chia sẻ đã phân vùng.

    Input
    Param: run_directory — thư mục temp do probe sở hữu.
    Param: shared_target — target allowlist hoặc None khi chạy mặc định.
    Output: target directory sẽ được truyền tường minh vào Cargo.
    """
    return Path(shared_target) if shared_target is not None else Path(run_directory) / 'target'


def cargo_build_environment(target_dir, run_directory, system_root, linker, cargo_home, rustup_home):
    """Tạo child environment allowlist và buộc Cargo chỉ dùng một build job.

    Input
    Param: target_dir — output Cargo đã chọn cho run hoặc checkout cache.
    Param: run_directory — TEMP/TMP và Docker config riêng của probe.
    Param: system_root — Windows runtime cần để mở công cụ.
    Param: linker — GCC UCRT đã pin trong backend toolchain.
    Param: cargo_home — toolchain Cargo đã kiểm tra trước khi gọi.
    Param: rustup_home — Rustup home cần resolve toolchain đã pin.
    Output: biến môi trường duy nhất được cấp cho Cargo, Docker và binary con.
    """
    return {
        'SystemRoot': str(system_root), 'TEMP': str(run_directory), 'TMP': str(run_directory),
        'PATH': os.pathsep.join(map(str, (linker, Path(system_root) / 'System32', system_root))),
        'CARGO_HOME': str(cargo_home), 'RUSTUP_HOME': str(rustup_home),
        'CARGO_TARGET_DIR': str(target_dir), 'CARGO_BUILD_JOBS': '1', 'CARGO_NET_OFFLINE': 'true',
    }


def repository_probe_binary_path(target_dir):
    """Dựng path đúng của repository-probe cho target Windows GNU đã pin.

    Input
    Param: target_dir — CARGO_TARGET_DIR được runner chọn.
    Output: executable repository-probe.exe trong thư mục GNU/debug.
    """
    return Path(target_dir) / TARGET / 'debug' / 'repository-probe.exe'


def repository_probe_binary_sha256(target_dir):
    """Hash executable đúng sau khi kiểm tra path không qua symlink/reparse.

    Input
    Param: target_dir — CARGO_TARGET_DIR chứa artifact của checkout hiện tại.
    Output: SHA-256 của repository-probe.exe.
    Errors: ProbeError nếu artifact thiếu hoặc path có reparse point.
    """
    binary = repository_probe_binary_path(target_dir)
    assert_no_reparse_components(binary)
    if not binary.is_file():
        raise ProbeError('PROBE_BUILD_FAILED')
    with binary.open('rb') as built:
        return hashlib.file_digest(built, 'sha256').hexdigest()


def validate_repository_probe_binary(binary, target_dir, expected_digest):
    """Kiểm tra path/hash được build vẫn giữ nguyên ngay trước khi spawn probe.

    Input
    Param: binary — executable do build_binary trả về.
    Param: target_dir — CARGO_TARGET_DIR của run hoặc checkout cache.
    Param: expected_digest — SHA-256 được lưu trong receipt sau build.
    Errors: ProbeError nếu path hoặc nội dung khác artifact GNU đã xác nhận.
    """
    if (Path(binary) != repository_probe_binary_path(target_dir)
            or repository_probe_binary_sha256(target_dir) != expected_digest):
        raise ProbeError('PROBE_BINARY_CHANGED')


def cargo_lock_sha256(backend_root=ROOT / 'backend'):
    """Fingerprint Cargo.lock của backend để receipt chứng minh source lock đã dùng.

    Input
    Param: backend_root — backend checkout chứa Cargo.lock.
    Output: SHA-256 của Cargo.lock hiện tại.
    """
    with (Path(backend_root) / 'Cargo.lock').open('rb') as lockfile:
        return hashlib.file_digest(lockfile, 'sha256').hexdigest()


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
    Param: directory — run directory chứa TEMP/Docker config và target mặc định.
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
    shared_target = shared_cargo_target_path(os.environ.get(CARGO_SHARED_CACHE_ENV), ROOT)
    target_dir = cargo_target_directory(directory, shared_target)
    if shared_target is not None:
        target_dir = prepare_shared_cargo_target(target_dir)
    environment = cargo_build_environment(
        target_dir, directory, system_root, linker, cargo_home, rustup_home,
    )
    return environment, docker, cargo


# Cargo đối chiếu fingerprint của source checkout hiện tại kể cả khi target cache được tái dùng.
def build_binary(directory, environment, cargo, receipt):
    """Input
    Param: directory — run directory do probe sở hữu.
    Param: environment — biến allowlist của Rustup/Cargo/Windows.
    Param: cargo — đường dẫn tuyệt đối của Cargo.
    Param: receipt — lưu trạng thái build, checkout, lockfile và SHA-256 executable.
    Output: đường dẫn tới đúng binary repository-probe.
    """
    target_dir = Path(environment['CARGO_TARGET_DIR'])
    lock_digest = cargo_lock_sha256()
    checkout_id = cargo_checkout_identity(ROOT)
    binary = repository_probe_binary_path(target_dir)
    binary_relative = binary.relative_to(target_dir).as_posix()
    receipt.record(build='started', cargoCheckoutId=checkout_id, cargoLockSha256=lock_digest,
                   cargoTarget=TARGET, binaryPath=binary_relative)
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
    if exit_code:
        raise ProbeError('PROBE_BUILD_FAILED')
    if cargo_lock_sha256() != lock_digest:
        raise ProbeError('PROBE_CARGO_SOURCE_CHANGED')
    digest = repository_probe_binary_sha256(target_dir)
    receipt.record(build='passed', binarySha256=digest, cargoTarget=TARGET,
                   cargoCheckoutId=checkout_id, cargoLockSha256=lock_digest,
                   binaryPath=binary_relative)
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
    Param: binary — executable vừa build, được đối chiếu lại path/hash trước spawn.
    Param: config — JSON private feed qua pipe, bao gồm port của bridge.
    Param: environment — env tối thiểu để Windows mở executable.
    Param: receipt — custody lưu PID, source lock và hash build; không lưu config.
    Output: số check Template được phép ghi vào evidence.
    """
    if cargo_lock_sha256() != receipt.data.get('cargoLockSha256'):
        raise ProbeError('PROBE_CARGO_SOURCE_CHANGED')
    validate_repository_probe_binary(
        binary, environment['CARGO_TARGET_DIR'], receipt.data.get('binarySha256'),
    )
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
