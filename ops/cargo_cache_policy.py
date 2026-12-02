"""Chính sách dùng chung cho target Cargo opt-in và executable theo từng run."""

import hashlib
import os
import re
import shutil
import stat
from pathlib import Path, PureWindowsPath


CACHE_ENV = 'AIMS_SHARED_CARGO_TARGET_DIR'
CACHE_ROOT = PureWindowsPath('C:/ao-cargo-target')
CACHE_PROJECT = 'aims-ai-ready-iot-backend'
CACHE_LAYOUT = 'v2'
TARGET = 'x86_64-pc-windows-gnu'


class CargoCachePolicyError(RuntimeError):
    """Lỗi chính sách không gắn với runner; caller đổi reason sang mã lỗi sở hữu."""

    def __init__(self, reason):
        """Tạo lỗi chính sách với reason cố định.

        Input
        Param: reason — mã cố định mô tả hàng rào chính sách bị vi phạm.
        """
        self.reason = reason
        super().__init__(reason)


def checkout_identity(checkout_root):
    """Nhận diện chính xác checkout để receipt không nhầm hai worktree.

    Input
    Param: checkout_root — thư mục repository cần nhận diện.
    Output: SHA-256 của đường dẫn tuyệt đối đã chuẩn hóa theo host.
    Errors: CargoCachePolicyError khi checkout không phải thư mục.
    """
    resolved = Path(checkout_root).resolve(strict=True)
    if not resolved.is_dir():
        raise CargoCachePolicyError('CHECKOUT_PATH')
    return hashlib.sha256(os.path.normcase(str(resolved)).encode('utf-8')).hexdigest()


def compatibility_identity(backend_root):
    """Hash manifest, lockfile và toolchain để chọn bucket tương thích tuần tự.

    Input
    Param: backend_root — workspace backend đang chứa cấu hình Cargo đã ghim.
    Output: SHA-256 độc lập với đường dẫn worktree nhưng gắn với dependency/toolchain.
    Errors: CargoCachePolicyError khi thiếu hoặc symlink một compatibility input.
    """
    backend = Path(backend_root).resolve(strict=True)
    inputs = [
        backend / 'Cargo.toml', backend / 'Cargo.lock', backend / 'rust-toolchain.toml',
        backend / '.cargo' / 'config.toml',
    ]
    inputs.extend(sorted((backend / 'crates').glob('*/Cargo.toml')))
    if not inputs or any(not path.is_file() or path.is_symlink() for path in inputs):
        raise CargoCachePolicyError('COMPATIBILITY_INPUT')
    digest = hashlib.sha256()
    digest.update(f'{CACHE_PROJECT}|{CACHE_LAYOUT}|{TARGET}\0'.encode('utf-8'))
    for path in inputs:
        relative = path.relative_to(backend).as_posix().encode('utf-8')
        contents = path.read_bytes()
        digest.update(len(relative).to_bytes(8, 'big'))
        digest.update(relative)
        digest.update(len(contents).to_bytes(8, 'big'))
        digest.update(contents)
    return digest.hexdigest()


def source_identity(backend_root):
    """Tính fingerprint source Cargo và API compile-time mà không đọc file bí mật.

    Input
    Param: backend_root — workspace chứa Rust source và cấu hình Cargo.
    Output: SHA-256 của relative path đã chuẩn hóa và bytes source.
    Errors: CargoCachePolicyError khi gặp reparse hoặc thiếu source được hỗ trợ.
    """
    backend = Path(backend_root).resolve(strict=True)
    project_root = backend.parent
    extensions = {'.rs', '.sql', '.json', '.toml', '.lock'}
    excluded = {'.git', 'target', '.env', '.secrets', 'secrets'}
    inputs = []
    for directory, subdirectories, filenames in os.walk(backend):
        retained_directories = []
        for name in subdirectories:
            if (name.casefold() in excluded
                    or name.casefold().startswith(('.env', '.secret'))):
                continue
            if (Path(directory) / name).is_symlink():
                raise CargoCachePolicyError('SOURCE_REPARSE')
            retained_directories.append(name)
        subdirectories[:] = retained_directories
        for name in filenames:
            path = Path(directory) / name
            if path.suffix.casefold() not in extensions:
                continue
            if path.is_symlink():
                raise CargoCachePolicyError('SOURCE_REPARSE')
            if name.casefold().startswith(('.env', '.secret')):
                continue
            inputs.append((f'{backend.name}/{path.relative_to(backend).as_posix()}', path))
    contract = project_root / 'contracts' / 'openapi' / 'auth.v1.json'
    if contract.is_symlink():
        raise CargoCachePolicyError('SOURCE_REPARSE')
    if contract.is_file():
        inputs.append(('contracts/openapi/auth.v1.json', contract))
    if not inputs:
        raise CargoCachePolicyError('SOURCE_INPUT')
    digest = hashlib.sha256()
    digest.update(b'AIMS_CARGO_SOURCE_V1\0')
    for name, path in sorted(inputs):
        encoded = name.encode('utf-8')
        contents = path.read_bytes()
        digest.update(len(encoded).to_bytes(8, 'big'))
        digest.update(encoded)
        digest.update(len(contents).to_bytes(8, 'big'))
        digest.update(contents)
    return digest.hexdigest()


def shared_target_path(configured_root, backend_root):
    """Chỉ đổi root cache Windows đã duyệt thành bucket compatibility ổn định.

    Input
    Param: configured_root — giá trị opt-in thừa kế từ môi trường caller.
    Param: backend_root — workspace dùng tạo compatibility identity.
    Output: target path được duyệt hoặc None khi cache dùng chung chưa bật.
    Errors: CargoCachePolicyError khi platform hoặc root chưa được duyệt.
    """
    if configured_root is None:
        return None
    if os.name != 'nt' or PureWindowsPath(configured_root) != CACHE_ROOT:
        raise CargoCachePolicyError('CACHE_PATH')
    bucket = f'{TARGET}-{compatibility_identity(backend_root)}'
    return Path(str(CACHE_ROOT)) / CACHE_PROJECT / bucket


def is_shared_target(target_dir, backend_root):
    """Chỉ nhận diện đúng bucket đã duyệt, không phụ thuộc env thay đổi về sau.

    Input
    Param: target_dir — target path do runner chọn.
    Param: backend_root — workspace dùng tính lại compatibility bucket.
    Output: True cho shared bucket chính xác, False cho target thuộc run.
    Errors: CargoCachePolicyError khi path trong namespace không khớp tuyệt đối.
    """
    expected = shared_target_path(str(CACHE_ROOT), backend_root)
    target = Path(target_dir)
    namespace = Path(str(CACHE_ROOT)) / CACHE_PROJECT
    try:
        target.relative_to(namespace)
    except ValueError:
        return False
    if expected is None or target != expected:
        raise CargoCachePolicyError('CACHE_PATH')
    return True


def assert_no_reparse_components(path):
    """Từ chối symlink và Windows reparse point trên mọi thành phần path tồn tại.

    Input
    Param: path — đường dẫn tuyệt đối cần kiểm tra trước khi truy cập cache.
    Errors: CargoCachePolicyError khi path tương đối hoặc có thành phần reparse.
    """
    candidate = Path(path)
    if not candidate.is_absolute():
        raise CargoCachePolicyError('CACHE_PATH')
    current = Path(candidate.anchor)
    reparse_flag = getattr(stat, 'FILE_ATTRIBUTE_REPARSE_POINT', 0x400)
    for component in candidate.parts[1:]:
        current /= component
        try:
            metadata = current.lstat()
        except FileNotFoundError:
            continue
        if current.is_symlink() or getattr(metadata, 'st_file_attributes', 0) & reparse_flag:
            raise CargoCachePolicyError('CACHE_REPARSE')


def assert_no_reparse_tree(root):
    """Quét cache không đi theo thư mục con và từ chối khi có lỗi scan.

    Input
    Param: root — bucket target hoặc thư mục executable riêng của run.
    Errors: CargoCachePolicyError khi path sai, gặp reparse hoặc không đọc được entry.
    """
    root = Path(root)
    assert_no_reparse_components(root)
    if not root.exists():
        return
    if not root.is_dir():
        raise CargoCachePolicyError('CACHE_PATH')
    reparse_flag = getattr(stat, 'FILE_ATTRIBUTE_REPARSE_POINT', 0x400)
    pending = [root]
    while pending:
        directory = pending.pop()
        assert_no_reparse_components(directory)
        try:
            with os.scandir(directory) as entries:
                children = list(entries)
        except OSError:
            raise CargoCachePolicyError('CACHE_SCAN') from None
        for entry in children:
            try:
                metadata = entry.stat(follow_symlinks=False)
            except OSError:
                raise CargoCachePolicyError('CACHE_SCAN') from None
            if (entry.is_symlink()
                    or getattr(metadata, 'st_file_attributes', 0) & reparse_flag):
                raise CargoCachePolicyError('CACHE_REPARSE')
            if stat.S_ISDIR(metadata.st_mode):
                pending.append(Path(entry.path))


def prepare_shared_target(target_dir, backend_root):
    """Xác minh, tạo và quét lại bucket chính xác mà không xóa nội dung dùng chung.

    Input
    Param: target_dir — bucket suy ra từ root allowlist và identity hiện tại.
    Param: backend_root — workspace dùng xác minh bucket identity.
    Output: thư mục shared target đã kiểm tra.
    Errors: CargoCachePolicyError khi path chưa duyệt hoặc chứa reparse.
    Side effects: tạo cache nếu thiếu; không xóa file cache dùng chung.
    """
    target = Path(target_dir)
    cache_root = Path(str(CACHE_ROOT))
    expected = shared_target_path(str(CACHE_ROOT), backend_root)
    bucket_pattern = re.escape(TARGET) + r'-[0-9a-f]{64}'
    if (target != expected or target.parent.parent != cache_root
            or target.parent.name != CACHE_PROJECT
            or not re.fullmatch(bucket_pattern, target.name)):
        raise CargoCachePolicyError('CACHE_PATH')
    assert_no_reparse_components(target)
    target.mkdir(parents=True, exist_ok=True)
    assert_no_reparse_tree(target)
    if not target.is_dir():
        raise CargoCachePolicyError('CACHE_PATH')
    return target


def cargo_lock_sha256(backend_root):
    """Hash chính xác file Cargo.lock được dùng trong run hiện tại.

    Input
    Param: backend_root — checkout chứa lockfile.
    Output: SHA-256 của bytes Cargo.lock.
    """
    with (Path(backend_root) / 'Cargo.lock').open('rb') as lockfile:
        return hashlib.file_digest(lockfile, 'sha256').hexdigest()


def validate_source_identity(expected_lock_digest, expected_source_digest, backend_root):
    """Bắt buộc lockfile và source identity khớp trước khi chạy executable.

    Input
    Param: expected_lock_digest — hash lockfile ghi sau bước build.
    Param: expected_source_digest — hash source ghi sau bước build.
    Param: backend_root — checkout cần xác minh ngay trước khi chạy.
    Errors: CargoCachePolicyError khi source hoặc lockfile đổi sau build.
    """
    if (cargo_lock_sha256(backend_root) != expected_lock_digest
            or source_identity(backend_root) != expected_source_digest):
        raise CargoCachePolicyError('SOURCE_CHANGED')


def binary_path(target_dir, target, executable_name):
    """Dựng path target/debug chính xác cho executable của runner.

    Input
    Param: target_dir — thư mục output Cargo do runner chọn.
    Param: target — target triple đã ghim.
    Param: executable_name — tên binary cố định do runner sở hữu.
    Output: path chính xác tới executable trong target/debug.
    """
    return Path(target_dir) / target / 'debug' / executable_name


def owned_binary_path(owner_directory, checkout_digest, source_digest, executable_name):
    """Dựng path executable thuộc run sau khi xác thực digest source và checkout.

    Input
    Param: owner_directory — thư mục riêng được tạo cho run hiện tại.
    Param: checkout_digest — identity đã chuẩn hóa của checkout cụ thể.
    Param: source_digest — source identity chụp sau khi Cargo hoàn tất.
    Param: executable_name — tên executable cố định do runner chọn.
    Output: path executable nằm trong thư mục riêng đã cấp.
    Errors: CargoCachePolicyError nếu identity không phải SHA-256 hex.
    """
    if (not re.fullmatch(r'[0-9a-f]{64}', checkout_digest)
            or not re.fullmatch(r'[0-9a-f]{64}', source_digest)):
        raise CargoCachePolicyError('BINARY_IDENTITY')
    return Path(owner_directory) / executable_name


def binary_sha256(binary):
    """Hash executable sau khi từ chối path có thành phần reparse.

    Input
    Param: binary — path executable chính xác do runner chọn.
    Output: SHA-256 của bytes executable.
    Errors: CargoCachePolicyError khi thiếu file hoặc path không an toàn.
    """
    binary = Path(binary)
    assert_no_reparse_components(binary)
    if not binary.is_file():
        raise CargoCachePolicyError('BINARY_MISSING')
    with binary.open('rb') as built:
        return hashlib.file_digest(built, 'sha256').hexdigest()


def copy_verified_binary(source, destination):
    """Copy độc quyền artifact Cargo và xác minh hash nguồn lẫn bản sao.

    Input
    Param: source — executable output chính xác của Cargo.
    Param: destination — path mới thuộc run; không ghi đè file đã tồn tại.
    Output: SHA-256 của bytes đã copy.
    Errors: CargoCachePolicyError khi bytes đổi lúc copy hoặc path không an toàn.
    Side effects: tạo một file riêng cho run và chỉ xóa file mới đó nếu lỗi.
    """
    source, destination = Path(source), Path(destination)
    source_digest = binary_sha256(source)
    assert_no_reparse_components(destination.parent)
    destination.parent.mkdir(parents=True, exist_ok=True)
    assert_no_reparse_components(destination.parent)
    created = False
    try:
        descriptor = os.open(
            destination,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_BINARY', 0),
            0o600,
        )
        created = True
        with os.fdopen(descriptor, 'wb') as copied, source.open('rb') as source_file:
            shutil.copyfileobj(source_file, copied)
            copied.flush()
            os.fsync(copied.fileno())
        destination_digest = binary_sha256(destination)
        if binary_sha256(source) != source_digest or destination_digest != source_digest:
            raise CargoCachePolicyError('BINARY_CHANGED')
        return destination_digest
    except BaseException:
        if created:
            try:
                destination.unlink(missing_ok=True)
            except OSError:
                pass
        raise


def validate_binary(binary, expected_path, expected_digest):
    """Kiểm tra lại custody và bytes executable ngay trước khi tạo process.

    Input
    Param: binary — path trả về từ Cargo build hoặc bước copy riêng.
    Param: expected_path — path artifact checkout hoặc executable riêng chính xác.
    Param: expected_digest — digest ghi ngay sau build/copy.
    Errors: CargoCachePolicyError khi path hoặc bytes executable đã đổi.
    """
    expected = Path(expected_path)
    if Path(binary) != expected or binary_sha256(expected) != expected_digest:
        raise CargoCachePolicyError('BINARY_CHANGED')
