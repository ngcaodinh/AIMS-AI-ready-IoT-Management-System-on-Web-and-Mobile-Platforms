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
import sys
import tempfile
from pathlib import Path
from uuid import uuid4

from repository_probe_database import DATABASE, ROLE, ProbeDatabase
from repository_probe_runtime import IMAGE, Bridge, DatabaseContainer, Docker, ProbeError, start_owned, stop_owned


ROOT = Path(__file__).resolve().parents[2]
OPS_DIRECTORY = ROOT / 'ops'
if str(OPS_DIRECTORY) not in sys.path:
    sys.path.insert(0, str(OPS_DIRECTORY))
import cargo_cache_policy


TARGET = cargo_cache_policy.TARGET
BUILD = ('build', '--locked', '--offline', '--features', 'repository-probe', '--bin', 'repository-probe')
CARGO_SHARED_CACHE_ENV = cargo_cache_policy.CACHE_ENV
CARGO_SHARED_CACHE_ROOT = cargo_cache_policy.CACHE_ROOT
CARGO_SHARED_CACHE_PROJECT = cargo_cache_policy.CACHE_PROJECT
CARGO_SHARED_CACHE_LAYOUT = cargo_cache_policy.CACHE_LAYOUT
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


_CARGO_CACHE_ERROR_CODES = {
    'CHECKOUT_PATH': 'CARGO_CHECKOUT_PATH',
    'COMPATIBILITY_INPUT': 'CARGO_COMPATIBILITY_INPUT',
    'SOURCE_REPARSE': 'CARGO_SOURCE_REPARSE',
    'SOURCE_INPUT': 'CARGO_SOURCE_INPUT',
    'CACHE_PATH': 'SHARED_CARGO_CACHE_PATH',
    'CACHE_REPARSE': 'SHARED_CARGO_CACHE_REPARSE',
    'CACHE_SCAN': 'SHARED_CARGO_CACHE_SCAN',
    'BINARY_IDENTITY': 'PROBE_BINARY_IDENTITY',
    'BINARY_MISSING': 'PROBE_BUILD_FAILED',
    'BINARY_CHANGED': 'PROBE_BINARY_CHANGED',
    'SOURCE_CHANGED': 'PROBE_CARGO_SOURCE_CHANGED',
}


def _cargo_cache_call(function, *args, **kwargs):
    """Gọi chính sách cache chung và đổi reason sang marker probe an toàn.

    Input
    Param: function — thao tác cache đã được chọn trong module chính sách.
    Param: args — đối số vị trí truyền cho thao tác đó.
    Param: kwargs — đối số có tên truyền cho thao tác đó.
    Output: kết quả thao tác nếu không phát hiện vi phạm.
    Errors: ProbeError mang marker cố định do repository probe sở hữu.
    """
    try:
        return function(*args, **kwargs)
    except cargo_cache_policy.CargoCachePolicyError as error:
        raise ProbeError(_CARGO_CACHE_ERROR_CODES[error.reason]) from None


def cargo_checkout_identity(checkout_root=ROOT):
    """Nhận diện chính xác worktree chứa repository-probe.

    Input
    Param: checkout_root — thư mục repository cần fingerprint.
    Output: SHA-256 của đường dẫn tuyệt đối đã chuẩn hóa theo host.
    """
    return _cargo_cache_call(cargo_cache_policy.checkout_identity, checkout_root)


def cargo_compatibility_identity(backend_root=ROOT / 'backend'):
    """Tính bucket dùng chung từ manifest, lockfile, toolchain và target đã ghim.

    Input
    Param: backend_root — workspace backend chứa cấu hình Cargo.
    Output: SHA-256 tương thích, không phụ thuộc đường dẫn worktree.
    """
    return _cargo_cache_call(cargo_cache_policy.compatibility_identity, backend_root)


def cargo_source_identity(backend_root=ROOT / 'backend'):
    """Hash source Cargo/contract hiện tại mà không đọc cache hoặc file bí mật.

    Input
    Param: backend_root — workspace chứa Rust source và lockfile.
    Output: SHA-256 của relative path và bytes source/contract được hỗ trợ.
    """
    return _cargo_cache_call(cargo_cache_policy.source_identity, backend_root)


def shared_cargo_target_path(configured_root, backend_root=ROOT / 'backend'):
    """Chọn đúng bucket allowlist khi opt-in bật, hoặc None khi target per-run.

    Input
    Param: configured_root — giá trị opt-in thừa kế từ caller.
    Param: backend_root — workspace dùng fingerprint compatibility.
    Output: target bucket cố định hoặc None nếu cache dùng chung chưa bật.
    """
    return _cargo_cache_call(
        cargo_cache_policy.shared_target_path, configured_root, backend_root,
    )


def is_shared_cargo_target(target_dir, backend_root=ROOT / 'backend'):
    """Phân loại đúng bucket compatibility, độc lập với env sau khởi tạo.

    Input
    Param: target_dir — CARGO_TARGET_DIR do probe chọn.
    Param: backend_root — workspace dùng xác minh bucket compatibility.
    Output: True cho shared target hợp lệ, False cho target của run hiện tại.
    """
    return _cargo_cache_call(cargo_cache_policy.is_shared_target, target_dir, backend_root)


def assert_no_reparse_components(path):
    """Từ chối symlink/junction trên từng thành phần path trước khi Cargo truy cập.

    Input
    Param: path — đường dẫn tuyệt đối cần kiểm tra.
    Errors: ProbeError với marker cố định khi path không an toàn.
    """
    return _cargo_cache_call(cargo_cache_policy.assert_no_reparse_components, path)


def assert_no_reparse_tree(root):
    """Quét cache không đi theo junction và từ chối lỗi đọc thư mục.

    Input
    Param: root — target bucket cần quét trước khi Cargo đọc hoặc ghi.
    Errors: ProbeError với marker cố định khi phát hiện reparse hoặc lỗi scan.
    """
    return _cargo_cache_call(cargo_cache_policy.assert_no_reparse_tree, root)


def prepare_shared_cargo_target(target_dir, backend_root=ROOT / 'backend'):
    """Tạo rồi quét đúng bucket allowlist; runner không xóa cache dùng chung.

    Input
    Param: target_dir — path bucket từ root/project/toolchain/target đã ghim.
    Param: backend_root — workspace xác minh compatibility hiện hành.
    Output: thư mục shared target đã qua kiểm tra reparse.
    """
    return _cargo_cache_call(
        cargo_cache_policy.prepare_shared_target, target_dir, backend_root,
    )


def cargo_target_directory(run_directory, shared_target):
    """Giữ target per-run mặc định hoặc trả target chia sẻ đã phân vùng.

    Input
    Param: run_directory — thư mục temp do probe sở hữu.
    Param: shared_target — bucket compatibility allowlist hoặc None khi chạy mặc định.
    Output: target directory sẽ được truyền tường minh vào Cargo.
    """
    return Path(shared_target) if shared_target is not None else Path(run_directory) / 'target'


def cargo_build_environment(target_dir, run_directory, system_root, linker, cargo_home, rustup_home):
    """Tạo child environment allowlist và buộc Cargo chỉ dùng một build job.

    Input
    Param: target_dir — output Cargo đã chọn cho run hoặc compatibility bucket.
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
    """Dựng path chính xác của repository-probe.exe trong target GNU/debug.

    Input
    Param: target_dir — CARGO_TARGET_DIR do runner chọn.
    Output: executable Cargo cần tạo cho target Windows GNU.
    """
    return cargo_cache_policy.binary_path(target_dir, TARGET, 'repository-probe.exe')


def owned_repository_probe_binary_path(owner_directory, checkout_identity, source_identity):
    """Tạo executable riêng trong thư mục run sau khi kiểm tra source identity.

    Input
    Param: owner_directory — thư mục riêng do probe sở hữu.
    Param: checkout_identity — SHA-256 nhận diện worktree đã build.
    Param: source_identity — SHA-256 source đã ghi vào receipt.
    Output: path repository-probe.exe chỉ thuộc run hiện tại.
    """
    return _cargo_cache_call(
        cargo_cache_policy.owned_binary_path,
        owner_directory, checkout_identity, source_identity, 'repository-probe.exe',
    )


def repository_probe_file_sha256(binary):
    """Hash executable sau khi loại trừ path qua symlink hoặc reparse point.

    Input
    Param: binary — executable path chính xác cần đọc.
    Output: SHA-256 của bytes executable.
    Errors: ProbeError khi file thiếu hoặc đường dẫn không an toàn.
    """
    return _cargo_cache_call(cargo_cache_policy.binary_sha256, binary)


def copy_repository_probe_binary(source, destination):
    """Copy artifact Cargo sang file độc quyền của run và đối chiếu hai hash.

    Input
    Param: source — repository-probe.exe chính xác vừa build.
    Param: destination — path mới trong thư mục sở hữu của run.
    Output: SHA-256 của bản sao đã xác minh.
    """
    return _cargo_cache_call(cargo_cache_policy.copy_verified_binary, source, destination)


def repository_probe_binary_sha256(target_dir):
    """Hash executable repository-probe đúng trong thư mục GNU/debug.

    Input
    Param: target_dir — CARGO_TARGET_DIR của build hiện tại.
    Output: SHA-256 của repository-probe.exe.
    """
    return repository_probe_file_sha256(repository_probe_binary_path(target_dir))


def validate_repository_probe_binary(binary, target_dir, expected_digest, expected_path=None):
    """Đối chiếu lại path/hash binary ngay trước khi spawn repository-probe.

    Input
    Param: binary — path Cargo hoặc bản copy run-owned từ build hiện tại.
    Param: target_dir — CARGO_TARGET_DIR được chọn cho checkout.
    Param: expected_digest — hash receipt ghi sau build/copy.
    Param: expected_path — path exact tùy chọn của executable run-owned.
    Errors: ProbeError nếu path hoặc bytes executable khác build đã xác minh.
    """
    expected = Path(expected_path) if expected_path is not None else repository_probe_binary_path(target_dir)
    return _cargo_cache_call(
        cargo_cache_policy.validate_binary, binary, expected, expected_digest,
    )


def cargo_lock_sha256(backend_root=ROOT / 'backend'):
    """Hash Cargo.lock hiện tại để receipt ràng buộc binary với dependency graph.

    Input
    Param: backend_root — checkout backend chứa lockfile.
    Output: SHA-256 của bytes Cargo.lock.
    """
    return cargo_cache_policy.cargo_lock_sha256(backend_root)


def validate_cargo_source_identity(expected_lock_digest, expected_source_digest,
                                   backend_root=ROOT / 'backend'):
    """Từ chối spawn nếu lockfile hoặc source khác workspace đã build.

    Input
    Param: expected_lock_digest — hash lockfile ghi trong receipt sau build.
    Param: expected_source_digest — hash source ghi trong receipt sau build.
    Param: backend_root — checkout cần xác minh trước khi chạy binary.
    Errors: ProbeError khi lockfile hoặc source hiện tại đã đổi.
    """
    return _cargo_cache_call(
        cargo_cache_policy.validate_source_identity,
        expected_lock_digest, expected_source_digest, backend_root,
    )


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
    shared_target = shared_cargo_target_path(
        os.environ.get(CARGO_SHARED_CACHE_ENV), ROOT / 'backend',
    )
    target_dir = cargo_target_directory(directory, shared_target)
    if shared_target is not None:
        target_dir = prepare_shared_cargo_target(target_dir, ROOT / 'backend')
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
    source_identity = cargo_source_identity()
    bucket_identity = cargo_compatibility_identity()
    checkout_id = cargo_checkout_identity(ROOT)
    cargo_binary = repository_probe_binary_path(target_dir)
    cargo_binary_relative = cargo_binary.relative_to(target_dir).as_posix()
    shared_mode = is_shared_cargo_target(target_dir, ROOT / 'backend')
    binary = cargo_binary
    binary_relative = cargo_binary_relative
    binary_custody = 'cargo-target'
    if shared_mode:
        binary = owned_repository_probe_binary_path(directory, checkout_id, source_identity)
        binary_relative = binary.relative_to(directory).as_posix()
        binary_custody = 'run-owned-copy'
    receipt.record(build='started', cargoCheckoutId=checkout_id, cargoCacheBucketId=bucket_identity,
                   cargoSourceSha256=source_identity, cargoLockSha256=lock_digest,
                   cargoTarget=TARGET, binaryPath=binary_relative,
                   cargoArtifactPath=cargo_binary_relative, binaryCustody=binary_custody)
    try:
        if shared_mode:
            assert_no_reparse_tree(target_dir)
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
    validate_cargo_source_identity(lock_digest, source_identity)
    cargo_digest = repository_probe_binary_sha256(target_dir)
    digest = cargo_digest
    if shared_mode:
        digest = copy_repository_probe_binary(cargo_binary, binary)
        validate_cargo_source_identity(lock_digest, source_identity)
    receipt.record(build='passed', binarySha256=digest, cargoArtifactSha256=cargo_digest,
                   cargoTarget=TARGET,
                   cargoCheckoutId=checkout_id, cargoCacheBucketId=bucket_identity,
                   cargoSourceSha256=source_identity, cargoLockSha256=lock_digest,
                   binaryPath=binary_relative, cargoArtifactPath=cargo_binary_relative,
                   binaryCustody=binary_custody)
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
    validate_cargo_source_identity(
        receipt.data.get('cargoLockSha256'), receipt.data.get('cargoSourceSha256'),
    )
    target_dir = Path(environment['CARGO_TARGET_DIR'])
    shared_mode = is_shared_cargo_target(target_dir, ROOT / 'backend')
    checkout_id = cargo_checkout_identity(ROOT)
    bucket_identity = cargo_compatibility_identity()
    cargo_artifact_path = repository_probe_binary_path(target_dir).relative_to(target_dir).as_posix()
    if (receipt.data.get('cargoCheckoutId') != checkout_id
            or receipt.data.get('cargoCacheBucketId') != bucket_identity
            or receipt.data.get('cargoTarget') != TARGET
            or receipt.data.get('cargoArtifactPath') != cargo_artifact_path
            or receipt.data.get('cargoArtifactSha256') != receipt.data.get('binarySha256')):
        raise ProbeError('PROBE_BINARY_IDENTITY')
    expected_path = repository_probe_binary_path(target_dir)
    if shared_mode:
        source_identity = cargo_source_identity()
        expected_path = owned_repository_probe_binary_path(
            receipt.path.parent, checkout_id, source_identity,
        )
        if (receipt.data.get('binaryCustody') != 'run-owned-copy'
                or receipt.data.get('binaryPath') != expected_path.relative_to(receipt.path.parent).as_posix()):
            raise ProbeError('PROBE_BINARY_IDENTITY')
    elif receipt.data.get('binaryCustody') != 'cargo-target':
        raise ProbeError('PROBE_BINARY_IDENTITY')
    validate_repository_probe_binary(
        binary, target_dir, receipt.data.get('binarySha256'), expected_path,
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
    if receipt.data.get('binaryCustody') == 'run-owned-copy':
        owned_binary = owned_repository_probe_binary_path(
            directory, receipt.data.get('cargoCheckoutId', ''),
            receipt.data.get('cargoSourceSha256', ''),
        )
        assert_no_reparse_components(owned_binary)
        owned_binary.unlink(missing_ok=True)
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
