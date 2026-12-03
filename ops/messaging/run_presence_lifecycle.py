"""Kiểm chứng lifecycle Mosquitto với hai device client trong lab cô lập."""

from collections import Counter
import json
import os
from pathlib import Path
import queue
import re
import secrets
import subprocess
import tempfile
from threading import Thread
import time
import uuid


IMAGE = "eclipse-mosquitto@sha256:c33ca2d1b3d00bd5fd96a168558c489ed8ef1e4c9ae36a06031b77edf8499035"
PROFILE = Path(__file__).with_name("presence_lifecycle.conf").resolve()
TIMEOUT = 15  # Giây cho mỗi bước có IO, kể cả cleanup.
ADMIN = "presence-admin"
CLIENT_A = "presence-a"
CLIENT_B = "presence-b"
CONTROL = "$CONTROL/dynamic-security/v1"
# Đọc thông tin qua stdin để tránh đưa mật khẩu vào tham số Docker trên host.
READ_PASSWORD = 'IFS= read -r password && exec "$0" -P "$password" "$@"'
CONTROL_WITH_PASSWORD = (
    'IFS= read -r password && IFS= read -r request && '
    'exec "$0" -P "$password" "$@" -m "$request"'
)


# Trả topic hello riêng cho client giả được truyền vào để giới hạn quyền publish.
def hello_topic(client):
    return f"presence-lab/{client}/hello"


class LifecycleLab:
    image = IMAGE
    profile = PROFILE
    broker_version = "2.0.23"
    plugin = None
    fixture_mounts = ()
    host = "127.0.0.1"
    connection_options = ()

    # Tạo định danh container và mật khẩu quản trị ngẫu nhiên cho riêng lượt chạy.
    def __init__(self):
        self.name = f"presence-lifecycle-{uuid.uuid4().hex[:12]}"
        self.admin_password = secrets.token_hex(24)
        self.events = queue.Queue()
        self.connect_counts = Counter()
        self.run_label = f"aims.presence.run={self.name}"
        self.receipt = None
        self.container_id = None
        self.broker = None
        self.clients = []

    # Đưa log broker vào hàng đợi để test chờ sự kiện với deadline, kèm EOF khi broker dừng.
    def read_events(self):
        try:
            with self.broker.stdout as output:
                for line in output:
                    self.events.put(line.decode("utf-8", errors="replace").rstrip())
        finally:
            self.events.put(None)

    # Ghi nhận ownership trước create, rồi chờ broker trong container đã có ID.
    def start(self):
        # Truyền mật khẩu qua stdin. Shell chỉ mở rộng biến bên trong container.
        bootstrap = (
            'IFS= read -r password && '
            f'mosquitto_ctrl dynsec init /mosquitto/data/dynsec.json {ADMIN} '
            '"$password" >/dev/null 2>&1 && unset password && '
            'exec mosquitto -c /presence.conf'
        )
        label = os.environ.get("AO_SESSION_ID") or "presence-lifecycle-local"
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", prefix="presence-lifecycle-",
                                         suffix=".json", delete=False) as receipt:
            json.dump({"containerName": self.name, "sessionLabel": f"ao.session={label}",
                       "runLabel": self.run_label}, receipt)
        self.receipt = Path(receipt.name)

        plugin_mount = []
        if self.plugin is not None:
            plugin_mount = ["--mount", f"type=bind,src={self.plugin},dst=/presence_provenance.so,readonly"]
        # Create là thao tác duy nhất có thể sinh container. Start chỉ nhận ID đã tồn tại.
        created = subprocess.run(
            ["docker", "create", "--rm", "-i", "--name", self.name,
             "--pull", "never", "--network", "none", "--label", f"ao.session={label}",
             "--label", self.run_label,
             "--read-only", "--cap-drop", "ALL", "--user", "1883:1883",
             "--tmpfs", "/mosquitto/data:rw,noexec,nosuid,nodev,uid=1883,gid=1883,mode=0700",
             "--tmpfs", "/mosquitto/log:rw,noexec,nosuid,nodev,uid=1883,gid=1883,mode=0700",
             "--mount", f"type=bind,src={self.profile},dst=/presence.conf,readonly",
             *plugin_mount, *self.fixture_mounts,
             "--entrypoint", "/bin/sh", self.image, "-c", bootstrap],
            capture_output=True, check=True, text=True, timeout=TIMEOUT,
        )
        container_id = created.stdout.strip()
        if not re.fullmatch(r"[0-9a-f]{64}", container_id):
            raise RuntimeError("Docker create did not return a full container ID")
        self.container_id = container_id
        self.broker = subprocess.Popen(
            ["docker", "start", "-ai", self.container_id],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        Thread(target=self.read_events, daemon=True).start()
        self.broker.stdin.write((self.admin_password + "\n").encode())
        self.broker.stdin.close()
        self.expect_event("broker ready", rf"mosquitto version {re.escape(self.broker_version)} running")

    # Trả match của mẫu log pattern cho bước step và đếm mọi CONNECT thiết bị đã quan sát.
    def expect_event(self, step, pattern):
        deadline = time.monotonic() + TIMEOUT
        while True:
            try:
                line = self.events.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise RuntimeError(f"{step}: broker event timed out") from None
            if line is None:
                raise RuntimeError(f"{step}: broker output closed")
            connected = re.match(r"New client connected from 127\.0\.0\.1:\d+ as (presence-[ab]) ", line)
            if connected:
                self.connect_counts[connected[1]] += 1
            match = re.fullmatch(pattern, line)
            if match:
                return match

    # Trả lệnh CLI MQTT 3.1.1 cho tool/identity và cách đọc stdin của lệnh.
    def mqtt_command(self, tool, identity, *options, read_input=READ_PASSWORD):
        return ["docker", "exec", "-i", self.name, "/bin/sh", "-c", read_input,
                tool, "-h", self.host, *self.connection_options, "-V", "mqttv311", "-q", "1",
                "-u", identity, *options]

    # Gửi commands qua kênh quản trị; trả phản hồi đã ghép đúng thứ tự để kiểm tra readback.
    def control(self, *commands):
        result = subprocess.run(
            self.mqtt_command("mosquitto_rr", ADMIN, "-W", "5", "-t", CONTROL,
                              "-e", f"{CONTROL}/response", read_input=CONTROL_WITH_PASSWORD),
            input=(self.admin_password + "\n" + json.dumps({"commands": commands}) + "\n").encode(),
            capture_output=True, timeout=TIMEOUT,
        )
        expected = [command["command"] for command in commands]
        if result.returncode:
            raise RuntimeError(f"Dynamic Security request failed: {expected}")
        try:
            responses = json.loads(result.stdout)["responses"]
            if [response["command"] for response in responses] == expected and all(
                "error" not in response for response in responses
            ):
                return responses
        except (KeyError, TypeError, ValueError):
            pass  # Báo lỗi đã lược dữ liệu vì phản hồi quản trị có thể chứa dữ liệu nhạy cảm.
        raise RuntimeError(f"Dynamic Security response rejected: {expected}")

    # Cấp đúng client ID và quyền publish duy nhất cho từng identity giả cùng password đã tạo.
    def provision(self, password_a, password_b):
        commands = [{"command": "setDefaultACLAccess", "acls": [
            {"acltype": access, "allow": False}
            for access in ("publishClientSend", "publishClientReceive", "subscribe", "unsubscribe")
        ]}]
        for client, password in ((CLIENT_A, password_a), (CLIENT_B, password_b)):
            commands.extend([
                {"command": "createRole", "rolename": client},
                {"command": "addRoleACL", "rolename": client, "acltype": "publishClientSend",
                 "topic": hello_topic(client), "allow": True},
                {"command": "createClient", "username": client, "clientid": client,
                 "password": password, "roles": [{"rolename": client}]},
            ])
        self.control(*commands)

    # Mở phiên sạch cho client với password và trả tiến trình giữ kết nối để gửi hello.
    def connect(self, client, password):
        process = self.open_client(client, password)
        self.expect_event(f"{client} connect", rf"New client connected from 127\.0\.0\.1:\d+ "
                          rf"as {client} \(p2, c1, k60, u'{client}'\)\.")
        return process

    # Khởi chạy client MQTT và chuyển mật khẩu qua stdin trong container cô lập.
    def open_client(self, client, password):
        process = subprocess.Popen(
            self.mqtt_command("mosquitto_pub", client, "-i", client, "-t", hello_topic(client), "-l"),
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.clients.append(process)
        process.stdin.write((password + "\n").encode())
        process.stdin.flush()
        return process

    # Gửi hello giả của client và chờ broker xác nhận đúng topic và packet ID QoS 1.
    def publish(self, client, process, sequence):
        process.stdin.write((json.dumps({"bootId": "synthetic-boot", "seq": sequence}) + "\n").encode())
        process.stdin.flush()
        topic = re.escape(hello_topic(client))
        published = self.expect_event(f"{client} hello {sequence}",
                                      rf"Received PUBLISH from {client} \(d0, q1, r0, m(\d+), '{topic}', .*\)")
        self.expect_event(f"{client} PUBACK {sequence}", rf"Sending PUBACK to {client} \(m{published[1]}, rc0\)")

    # Thử CONNECT bằng password bị thu hồi và yêu cầu đúng mã từ chối MQTT 3.1.1.
    def expect_denied(self, password):
        result = subprocess.run(
            self.mqtt_command("mosquitto_pub", CLIENT_A, "-i", CLIENT_A,
                              "-t", hello_topic(CLIENT_A), "-n"),
            input=(password + "\n").encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=TIMEOUT,
        )
        if result.returncode != 5:
            raise RuntimeError(f"{CLIENT_A}: expected CONNACK 5, client exited {result.returncode}")

    # Đọc ID đầy đủ của container (kể cả đã dừng) khớp toàn bộ filters của Docker.
    def container_ids(self, *filters):
        command = ["docker", "ps", "-aq", "--no-trunc"]
        for condition in filters:
            command.extend(["--filter", condition])
        result = subprocess.run(command, capture_output=True, check=True, text=True, timeout=TIMEOUT)
        return result.stdout.split()

    # Đóng stdin và thu hồi các tiến trình client/attach trong thời hạn hữu hạn.
    def reap_processes(self):
        for process in [*self.clients, self.broker]:
            if process is None:
                continue
            try:
                if not process.stdin.closed:
                    process.stdin.close()
            finally:
                try:
                    process.wait(timeout=TIMEOUT)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=TIMEOUT)

    # Xóa theo ID thuộc lượt chạy. Chỉ xóa receipt khi đã xác nhận container vắng mặt.
    def close(self):
        if self.receipt is None:
            return
        try:
            try:
                if self.container_id is None:
                    # Mất phản hồi create: chỉ nhận đúng một ID khớp tên và nhãn riêng.
                    # Danh sách rỗng chưa chứng minh daemon đã ngừng xử lý create.
                    candidates = self.container_ids(f"name=^/{self.name}$", f"label={self.run_label}")
                    if len(candidates) != 1 or not re.fullmatch(r"[0-9a-f]{64}", candidates[0]):
                        raise RuntimeError("Docker create outcome is unknown")
                    self.container_id = candidates[0]
                subprocess.run(["docker", "rm", "-fv", self.container_id], capture_output=True, timeout=TIMEOUT)
            finally:
                self.reap_processes()

            # Sau khi thu hồi attach, start trễ cũng không thể tạo lại ID đã xóa.
            if self.container_ids(f"id={self.container_id}"):
                raise RuntimeError("Lifecycle container still exists")
            self.receipt.unlink()
            self.receipt = None
        except (Exception, KeyboardInterrupt) as error:
            raise RuntimeError(f"Lifecycle container cleanup unverified; receipt retained: {self.receipt}") from error


# Chạy reconnect, rotate và revoke của A trong khi B giữ nguyên kết nối để đối chứng.
def run_lifecycle():
    lab = LifecycleLab()
    first_password, rotated_password, password_b = (secrets.token_hex(24) for _ in range(3))
    try:
        lab.start()
        lab.provision(first_password, password_b)
        client_a = lab.connect(CLIENT_A, first_password)
        client_b = lab.connect(CLIENT_B, password_b)
        lab.publish(CLIENT_A, client_a, 1)
        lab.publish(CLIENT_B, client_b, 1)

        client_a.stdin.close()
        lab.expect_event("A graceful disconnect", rf"Received DISCONNECT from {CLIENT_A}")
        if client_a.wait(timeout=TIMEOUT) != 0:
            raise RuntimeError("A did not terminate cleanly before reconnect")
        client_a = lab.connect(CLIENT_A, first_password)
        lab.publish(CLIENT_A, client_a, 2)
        print("PASS A clean connect, hello, disconnect and reconnect")

        lab.control({"command": "setClientPassword", "username": CLIENT_A, "password": rotated_password})
        lab.expect_event("A rotate disconnect", rf"Client {CLIENT_A} been disconnected by administrative action\.")
        client_a.stdin.close()
        client_a.wait(timeout=TIMEOUT)
        lab.expect_denied(first_password)
        client_a = lab.connect(CLIENT_A, rotated_password)
        lab.publish(CLIENT_A, client_a, 3)
        lab.publish(CLIENT_B, client_b, 2)
        print("PASS rotate disconnects A, rejects old password and permits new password")

        lab.control({"command": "disableClient", "username": CLIENT_A})
        lab.expect_event("A revoke disconnect", rf"Client {CLIENT_A} been disconnected by administrative action\.")
        client_a.stdin.close()
        client_a.wait(timeout=TIMEOUT)
        lab.expect_denied(rotated_password)
        lab.publish(CLIENT_B, client_b, 3)
        if lab.connect_counts != {CLIENT_A: 3, CLIENT_B: 1}:
            raise RuntimeError("Unexpected A/B connection counts during lifecycle")
        print("PASS revoke disconnects A and rejects reconnect while B stays connected")
    finally:
        lab.close()
        print("PASS isolated container cleanup")


if __name__ == "__main__":
    run_lifecycle()
