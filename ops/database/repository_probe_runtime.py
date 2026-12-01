"""Custody Docker, process và bridge loopback dành riêng cho repository-probe."""

import asyncio
import errno
import json
import re
import socket
import struct
import subprocess


IMAGE = 'postgres@sha256:858bb5e98eed02eb8cafbcdc007f9a65d1b613972028944a8ec2133ccaf80d27'
PURPOSE = 'repository-probe-template'
RUN_LABEL = 'com.iot.repository-probe.run'
PURPOSE_LABEL = 'com.iot.repository-probe.purpose'
DATA = '/var/lib/postgresql/data'
DATA_OPTIONS = 'rw,mode=1777'
LOOPBACK = '127.0.0.1'
HEX_ID = re.compile('[0-9a-f]{64}')

INSPECT_FIELDS = {
    'id': '.Id', 'image': '.Image', 'imageRef': '.Config.Image', 'name': '.Name',
    'runLabel': f'(index .Config.Labels "{RUN_LABEL}")',
    'purpose': f'(index .Config.Labels "{PURPOSE_LABEL}")',
    'session': '(index .Config.Labels "ao.session")', 'network': '.HostConfig.NetworkMode',
    'bindings': '.HostConfig.PortBindings', 'ports': '.NetworkSettings.Ports',
    'tmpfs': '.HostConfig.Tmpfs', 'mounts': '.Mounts', 'user': '.Config.User',
    'privileged': '.HostConfig.Privileged', 'logDriver': '.HostConfig.LogConfig.Type',
    'autoRemove': '.HostConfig.AutoRemove', 'publishAll': '.HostConfig.PublishAllPorts',
    'networks': '.NetworkSettings.Networks', 'restart': '.HostConfig.RestartPolicy.Name',
    'running': '.State.Running',
}

# Relay chỉ mở Unix socket dưới UID nobody. HBA peer từ chối principal bootstrap dù packet giả danh.
RELAY = r'''
use strict; use warnings; use IO::Socket::UNIX; use IO::Select;
binmode STDIN; binmode STDOUT;
my $pg = IO::Socket::UNIX->new(Type=>SOCK_STREAM, Peer=>'/tmp/.s.PGSQL.5432') or exit 1;
my $selector = IO::Select->new(\*STDIN, $pg);
while (my @ready = $selector->can_read()) {
    for my $input (@ready) {
        my $size = sysread($input, my $buffer, 65536);
        exit 0 unless defined($size) && $size > 0;
        my $out = fileno($input) == fileno(STDIN) ? $pg : \*STDOUT;
        my $offset = 0;
        while ($offset < $size) {
            my $written = syswrite($out, $buffer, $size - $offset, $offset);
            exit 1 unless $written;
            $offset += $written;
        }
    }
}
'''


class ProbeError(RuntimeError):
    """Mã lỗi cố định được phép xuất vào receipt, không đính kèm dữ liệu đầu vào."""


# Chỉ chấp nhận metadata bất biến và cấu hình cô lập của đúng run trước I/O hoặc teardown.
def admitted_container(actual, identity, image_id, name, run_id, session):
    """Input
    Param: actual — metadata chọn lọc từ inspect của container.
    Param: identity — full ID do Docker trả khi create.
    Param: image_id — ID từ image inspect theo digest.
    Param: name — tên cụ thể có dấu / theo Docker inspect.
    Param: run_id — UUID gắn nhãn custody.
    Param: session — nhãn Orchestrator dự kiến, rỗng nếu chạy bên ngoài.
    Output: true khi metadata chứng minh quyền tác động vào container.
    """
    return (
        actual['id'] == identity and actual['image'] == image_id and actual['imageRef'] == IMAGE
        and actual['name'] == name and actual['runLabel'] == run_id and actual['purpose'] == PURPOSE
        and (actual['session'] or '') == session and actual['network'] == 'none'
        and not actual['bindings'] and all(value is None for value in (actual['ports'] or {}).values())
        and actual['tmpfs'] == {DATA: DATA_OPTIONS}
        and all(mount['Type'] == 'tmpfs' and mount['Destination'] == DATA for mount in actual['mounts'] or [])
        and actual['user'] == 'postgres' and actual['privileged'] is False and actual['logDriver'] == 'none'
        and actual['autoRemove'] is False and actual['publishAll'] is False
        and set(actual['networks'] or ()) <= {'none'} and actual['restart'] == 'no'
    )


class Docker:
    """Client Windows chỉ kết nối named pipe local, luôn dùng config rỗng do run quản lý."""

    # Chốt executable, daemon và config trước khi thực hiện thao tác có thể tạo tài nguyên.
    def __init__(self, executable, directory, environment):
        """Input
        Param: executable — đường dẫn Docker CLI hệ thống.
        Param: directory — config CLI rỗng của run.
        Param: environment — allowlist biến hệ thống và toolchain.
        Errors: dừng nếu pipe local không trả Linux daemon cùng ID.
        """
        self.command = [str(executable), '--config', str(directory), '--host', 'npipe:////./pipe/docker_engine']
        self.environment = environment
        daemon_id, _, os_type = self.run('DOCKER_PREFLIGHT', 'info', '--format', '{{.ID}}|{{.OSType}}').partition('|')
        if not re.fullmatch(r'[0-9A-Za-z:-]{10,100}', daemon_id) or os_type != 'linux':
            raise ProbeError('DOCKER_PREFLIGHT')
        self.daemon_id = daemon_id

    # Chỉ trả stdout cho caller nội bộ, stderr và command payload không đi ra receipt.
    def run(self, stage, *arguments, stdin=None, timeout=30):
        """Input
        Param: stage — mã lỗi công khai tương ứng thao tác cố định.
        Param: arguments — argv Docker đã scope tới pipe và container của run.
        Param: stdin — payload riêng cần truyền vào Docker exec, có thể chứa credential tạm.
        Param: timeout — số giây tối đa trước khi đánh dấu kết quả không chắc chắn.
        Output: stdout chỉ dùng đọc lại metadata hoặc kết quả SQL đã định sẵn.
        """
        try:
            result = subprocess.run(self.command + list(arguments), input=stdin,
                                    stdin=subprocess.DEVNULL if stdin is None else None,
                                    capture_output=True, env=self.environment, timeout=timeout)
            if result.returncode == 0:
                return result.stdout.decode('utf-8').strip()
            # Chỉ giữ SQLSTATE do psql xuất ở chế độ sqlstate, không giữ query hay message.
            state = re.search(rb'ERROR:\s+([0-9A-Z]{5})\s*$', result.stderr, re.MULTILINE)
            if state:
                raise ProbeError(f'{stage}_{state[1].decode("ascii")}')
        except (OSError, UnicodeError, subprocess.SubprocessError):
            pass
        raise ProbeError(stage)

    # Kiểm daemon cùng ID để kết quả absent từ một engine khác không thể đóng custody.
    def prove_daemon(self):
        if self.run('DOCKER_DAEMON_PROOF', 'info', '--format', '{{.ID}}') != self.daemon_id:
            raise ProbeError('DOCKER_DAEMON_PROOF')


class DatabaseContainer:
    """Quản lý đúng container theo full ID và ghi marker trước mỗi thao tác có thể mơ hồ."""

    # Cố định identity dự kiến trước khi Docker nhận create.
    def __init__(self, docker, receipt, run_id, session):
        """Input
        Param: docker — client đã khóa daemon local.
        Param: receipt — custody chỉ chứa metadata không bí mật.
        Param: run_id — UUID riêng của run.
        Param: session — nhãn Orchestrator ràng buộc cleanup.
        """
        self.docker = docker
        self.receipt = receipt
        self.run_id = run_id
        self.session = session
        self.name = f'iot-template-probe-{run_id}'
        self.identity = None
        self.image_id = None

    # Chỉ dùng image immutable đã có local, giữ state unknown nếu Docker không trả full ID.
    async def create(self):
        image = self.docker.run('PINNED_IMAGE_UNAVAILABLE', 'image', 'inspect', '--format', '{{.Id}}', IMAGE)
        if not image.startswith('sha256:') or not HEX_ID.fullmatch(image[7:]):
            raise ProbeError('PINNED_IMAGE_ID')
        self.image_id = image
        self.docker.prove_daemon()
        # Nhận yêu cầu hủy từ preflight trước khi gửi create; giữ create và ghi full ID liền nhau.
        await asyncio.sleep(0)
        self.receipt.record(container='createPending', containerName=self.name, imageId=image)
        labels = ['--label', f'{RUN_LABEL}={self.run_id}', '--label', f'{PURPOSE_LABEL}={PURPOSE}']
        if self.session:
            labels += ['--label', 'ao.session=' + self.session]
        identity = self.docker.run(
            'CONTAINER_CREATE_UNCONFIRMED', 'create', '--pull=never', '--name', self.name,
            '--network=none', '--user=postgres', '--log-driver=none', '--restart=no',
            '--tmpfs', DATA + ':' + DATA_OPTIONS, *labels, '--entrypoint', '/bin/sleep', IMAGE, 'infinity',
        )
        if not HEX_ID.fullmatch(identity):
            raise ProbeError('CONTAINER_CREATE_UNCONFIRMED')
        self.identity = identity
        self.receipt.record(container='created', containerId=identity)

    # Chỉ khởi động sau khi đã chứng minh quyền sở hữu full ID, tách khỏi bước tạo đã ghi custody.
    async def start(self):
        self.prove()
        await asyncio.sleep(0)
        if self.docker.run('CONTAINER_START', 'start', self.identity) != self.identity:
            raise ProbeError('CONTAINER_START_UNCONFIRMED')
        self.prove(running=True)
        self.receipt.record(container='verified', dockerNetwork='none', dockerPublishedPorts=0)

    # Khóa daemon, full ID, nhãn và cấu hình trước thao tác tới đúng container.
    def prove(self, *, running=False):
        """Input
        Param: running — yêu cầu container đang chạy trước I/O SQL.
        Errors: metadata không đủ hoặc sai thì không được thao tác.
        """
        if self.identity is None:
            raise ProbeError('CONTAINER_ID_UNPROVEN')
        self.docker.prove_daemon()
        projection = '{' + ','.join(f'"{key}":{{{{json {field}}}}}' for key, field in INSPECT_FIELDS.items()) + '}'
        output = self.docker.run('CONTAINER_INSPECT', 'container', 'inspect', '--format', projection, self.identity)
        try:
            actual = json.loads(output)
            if admitted_container(actual, self.identity, self.image_id, '/' + self.name, self.run_id, self.session):
                if not running or (actual['running'] is True and set(actual['networks'] or ()) == {'none'}):
                    return
        except (ValueError, KeyError, TypeError):
            pass
        raise ProbeError('CONTAINER_OWNERSHIP_UNPROVEN')

    # Reap CLI local không đủ chứng minh Docker exec remote đã thoát; đọc lại exact full ID.
    def prove_no_execs(self):
        self.prove(running=True)
        output = self.docker.run('CONTAINER_EXEC_ABSENCE', 'container', 'inspect',
                                 '--format', '{{json .ExecIDs}}', self.identity)
        if output not in ('null', '[]'):
            raise ProbeError('CONTAINER_EXEC_ABSENCE')
        self.receipt.record(activeDockerExecs=0)

    # Xóa theo ID đã chứng minh và yêu cầu ba readback độc lập trên cùng daemon.
    def remove(self):
        self.prove()
        if self.docker.run('CONTAINER_REMOVE', 'container', 'rm', '--force', self.identity) != self.identity:
            raise ProbeError('CONTAINER_REMOVE_UNCONFIRMED')
        self.docker.prove_daemon()
        for selector in (f'id={self.identity}', f'name=^/{self.name}$', f'label={RUN_LABEL}={self.run_id}'):
            if self.docker.run('CONTAINER_ABSENCE', 'container', 'ls', '-a', '--no-trunc',
                               '--filter', selector, '--format', '{{.ID}}'):
                raise ProbeError('CONTAINER_ABSENCE')
        self.docker.prove_daemon()
        self.receipt.record(container='absentByIdNameLabel')


# Sở hữu socket IPv4 loopback từ lúc chọn cổng; Windows cấm listener thứ hai dùng chung endpoint.
def bind_loopback(port=0):
    """Input
    Param: port — 0 để OS chọn cổng, hoặc cổng nguyên gốc để đọc lại sau teardown.
    Output: socket đã bind để caller giữ nguyên handle đến lúc close.
    """
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        if hasattr(socket, 'SO_EXCLUSIVEADDRUSE'):
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        listener.bind((LOOPBACK, port))
        return listener
    except BaseException:
        listener.close()
        raise


# Đọc lại đúng cổng đã dùng, phân biệt connection refused với lỗi không xác định.
def prove_port_closed(port):
    """Input
    Param: port — cổng gốc của bridge, phải từ chối TCP và cho bind độc quyền.
    Errors: giữ custody nếu có listener khác hoặc OS không xác nhận độc quyền.
    """
    try:
        with bind_loopback(port), socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
            # Windows mất khoảng hai giây để trả WSAECONNREFUSED cho TCP loopback đã đóng.
            client.settimeout(5)
            if client.connect_ex((LOOPBACK, port)) in {errno.ECONNREFUSED, 10061}:
                return
    except OSError:
        pass
    raise ProbeError('PORT_RELEASE_UNPROVEN')


# Luôn reap bằng handle; cancellation trong lúc spawn phải đợi handle hoặc để journal ở trạng thái pending.
async def start_owned(command, environment):
    """Input
    Param: command — argv executable hoặc relay đã được scope.
    Param: environment — biến tối thiểu không chứa cấu hình probe.
    Output: process handle, cả hai pipe thuộc event loop hiện tại.
    """
    spawn = asyncio.create_task(asyncio.create_subprocess_exec(
        *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, env=environment,
    ))
    try:
        return await asyncio.shield(spawn)
    except asyncio.CancelledError:
        await stop_owned(await spawn)
        raise


# Đóng pipe và reap handle cụ thể, không tra hoặc kill lại theo PID.
async def stop_owned(process):
    """Input
    Param: process — child handle vẫn thuộc runner.
    Errors: timeout hoặc lỗi hệ điều hành khiến cleanup không được chứng nhận.
    """
    if process.stdin is not None:
        process.stdin.close()
    if process.returncode is None:
        try:
            process.kill()
        except ProcessLookupError:
            # Child có thể vừa exit, returncode chỉ có giá trị sau khi reap.
            pass
    await asyncio.wait_for(process.communicate(), timeout=10)
    if process.returncode is None:
        raise ProbeError('PROCESS_EXIT_UNPROVEN')


# Reap Docker CLI theo handle; tiến trình remote được xác minh riêng bằng Docker inspect.
async def finish_relay(process):
    """Input
    Param: process — Docker exec có stdin/stdout riêng của accepted socket.
    Errors: nếu không reap được handle, không được chứng nhận cleanup.
    """
    process.stdin.close()
    try:
        await asyncio.wait_for(process.communicate(), timeout=5)
    except TimeoutError:
        await stop_owned(process)


# Chuyển byte PostgreSQL mà không decode startup, query hoặc SCRAM payload.
async def pipe_bytes(reader, writer):
    """Input
    Param: reader — nguồn byte socket hoặc stdout relay.
    Param: writer — đích byte tương ứng, có backpressure qua drain.
    """
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()


class Bridge:
    """Giữ một listener và toàn bộ relay task trong cùng vòng đời event loop."""

    # Relay argv luôn dùng full ID, Unix socket và UID không có quyền peer bootstrap.
    def __init__(self, container, receipt):
        """Input
        Param: container — container disposable đã có full ID.
        Param: receipt — receipt dùng ghi port và trạng thái teardown.
        """
        self.command = container.docker.command + ['exec', '-i', '--user', 'nobody', container.identity, 'perl', '-e', RELAY]
        self.environment = container.docker.environment
        self.receipt = receipt
        self.clients = {}
        self.failed = False
        self.cleanup_failed = False
        self.closing = False
        self.server = None
        self.port = None

    # Chuyển handle đã bind cho server, không nhả cổng giữa lúc chọn và listen.
    async def start(self):
        listener = bind_loopback()
        self.port = listener.getsockname()[1]
        try:
            self.receipt.record(port=self.port, bridge='boundLoopback')
            self.server = await asyncio.start_server(self.accept, sock=listener)
        except BaseException:
            listener.close()
            raise

    # Đăng ký mỗi callback ngay khi accept để cleanup không bỏ sót task giữa hai await.
    def accept(self, reader, writer):
        """Input
        Param: reader — stream PostgreSQL client đã được accept trên loopback.
        Param: writer — handle kết nối phải đóng ngay cả khi đang teardown.
        """
        # Socket loopback đang teardown không cần giữ TIME_WAIT sau khi bị đóng chủ động.
        connection = writer.get_extra_info('socket')
        try:
            connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                                  struct.pack('HH' if hasattr(socket, 'SO_EXCLUSIVEADDRUSE') else 'ii', 1, 0))
        except OSError:
            self.failed = True
        task = asyncio.create_task(self.relay(reader, writer))
        self.clients[task] = writer

    # Chỉ giữ relay hoạt động khi cả hai chiều còn mở, bảo toàn handle trong mọi nhánh lỗi.
    async def relay(self, reader, writer):
        """Input
        Param: reader — nguồn byte từ client local.
        Param: writer — đích byte của client local.
        """
        process = None
        pumps = []
        try:
            if not self.closing:
                process = await start_owned(self.command, self.environment)
                pumps = [asyncio.create_task(pipe_bytes(reader, process.stdin)),
                         asyncio.create_task(pipe_bytes(process.stdout, writer))]
                done, _ = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
        except (BrokenPipeError, ConnectionResetError):
            # Client đóng trong lúc socket còn byte đệm là kết thúc hợp lệ.
            pass
        except (OSError, ProbeError, TimeoutError):
            self.failed = True
        finally:
            try:
                for task in pumps:
                    task.cancel()
                await asyncio.gather(*pumps, return_exceptions=True)
                if process is not None:
                    await finish_relay(process)
                writer.transport.abort()
                try:
                    await asyncio.wait_for(writer.wait_closed(), timeout=10)
                except (BrokenPipeError, ConnectionResetError):
                    # Windows có thể trả reset khi socket đã abort; listener/port còn được kiểm riêng.
                    pass
            except (OSError, ProbeError, TimeoutError):
                writer.transport.abort()
                self.cleanup_failed = True
            finally:
                self.clients.pop(asyncio.current_task(), None)

    # Ngừng accept và đóng hết relay trước khi chứng minh cổng được trả lại.
    async def close(self):
        self.closing = True
        if self.server is not None:
            self.server.close()
            # Ngắt socket để pump EOF rồi tự reap relay, kể cả callback vừa accept chưa chạy.
            for writer in tuple(self.clients.values()):
                writer.transport.abort()
            await asyncio.wait_for(self.server.wait_closed(), timeout=15)
            if self.clients:
                _, pending = await asyncio.wait(tuple(self.clients), timeout=15)
                if pending:
                    self.cleanup_failed = True
        if self.cleanup_failed:
            raise ProbeError('RELAY_EXIT_UNPROVEN')
        if self.port is not None:
            prove_port_closed(self.port)
            self.receipt.record(bridge='relaysReapedPortClosed')
