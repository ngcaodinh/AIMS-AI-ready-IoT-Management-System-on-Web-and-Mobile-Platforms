"""Kiểm chứng nguồn gốc ingress từ callback broker trong lab cô lập PRESENCE-1."""

from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile

from run_presence_lifecycle import CLIENT_A, CLIENT_B, TIMEOUT, LifecycleLab, hello_topic


ASSETS = Path(__file__).resolve().parent
IMAGE = "eclipse-mosquitto@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4"
RECORD = r"presence-provenance (connect|ingress|disconnect) (presence-[ab]) ([1-9][0-9]*) ([0-9])"


@dataclass(frozen=True)
class BrokerSession:
    device: str
    epoch: int


@dataclass(frozen=True)
class BrokerIngress:
    session: BrokerSession
    marker: int


# Xác minh digest của image trong Docker daemon trước khi lab cấp tài nguyên.
def verify_runtime_image():
    # BuildKit export file không chứng minh image đã có trong runtime store.
    try:
        result = subprocess.run(
            ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", IMAGE],
            capture_output=True, check=True, timeout=TIMEOUT,
        )
        digests = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        digests = None

    if isinstance(digests, list) and (IMAGE in digests or f"docker.io/library/{IMAGE}" in digests):
        return
    raise SystemExit(
        "Pinned broker image unavailable or unverified in Docker runtime store.\n"
        f"Pre-pull it explicitly: docker pull {IMAGE}"
    )


# Build với đúng hai file nguồn công khai và trả đường dẫn plugin đã export.
def build_plugin(directory):
    context = Path(directory) / "build"
    context.mkdir()
    shutil.copyfile(ASSETS / "presence_provenance.Dockerfile", context / "Dockerfile")
    shutil.copyfile(ASSETS / "presence_provenance.c", context / "presence_provenance.c")
    output = Path(directory) / "plugin"
    subprocess.run(
        ["docker", "build", "--output", f"type=local,dest={output}", str(context)],
        check=True, timeout=180,
    )
    plugin = output / "presence_provenance.so"
    if not plugin.is_file():
        raise RuntimeError("Build did not export the provenance plugin")
    return plugin


# Báo lỗi kể cả khi Python tối ưu hóa và tắt assert.
def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class ProvenanceLab(LifecycleLab):
    image = IMAGE
    profile = ASSETS / "presence_provenance.conf"
    broker_version = "2.1.4"

    # Giữ state admission riêng cho đúng một process broker và plugin đã xuất.
    def __init__(self, plugin):
        super().__init__()
        self.plugin = plugin
        self.current = {}
        self.paused = set()
        self.last_epoch = 0

    # Đọc bản ghi callback kế tiếp. Sai thứ tự hoặc khác identity thì dừng probe.
    def record(self, expected_kind, expected_device, marker=0):
        event = self.expect_event(f"{expected_device} {expected_kind}", RECORD)
        kind, device, epoch, observed_marker = event.groups()
        require((kind, device, int(observed_marker)) == (expected_kind, expected_device, marker),
                f"Unexpected broker record while waiting for {expected_device} {expected_kind}")
        return BrokerSession(device, int(epoch))

    # Chỉ cập nhật phiên hiện hành khi CONNECT có bản ghi trực tiếp từ broker.
    def connect(self, client, password):
        process = self.open_client(client, password)
        session = self.record("connect", client)
        require(client not in self.current and session.epoch > self.last_epoch,
                "CONNECT did not establish a distinct current session")
        self.last_epoch = session.epoch
        self.current[client] = session
        return process

    # Đối soát DISCONNECT của đúng phiên, không suy từ lệnh admin hoặc từ client ID.
    def disconnected(self, client):
        session = self.record("disconnect", client)
        require(self.current.get(client) == session, "DISCONNECT did not reference the current session")
        del self.current[client]

    # Gửi marker cùng boot và trả snapshot bất biến lấy từ callback MESSAGE_IN.
    def publish(self, client, process, sequence):
        marker = json.dumps({"bootId": "synthetic-boot", "seq": sequence}, separators=(",", ":"))
        process.stdin.write((marker + "\n").encode())
        process.stdin.flush()
        snapshot = BrokerIngress(self.record("ingress", client, sequence), sequence)
        require(self.admits(client, snapshot), "Current broker ingress was denied")
        return snapshot

    # Admission yêu cầu identity mong đợi và snapshot phiên hiện hành từ kênh broker.
    def admits(self, device, snapshot):
        return (device not in self.paused and snapshot is not None
                and self.current.get(device) == snapshot.session)


# Giữ snapshot MESSAGE thật trong lab rồi giao sau reconnect, rotate và revoke của A.
def check_lifecycle(lab):
    first_password, rotated_password, password_b = (secrets.token_hex(24) for _ in range(3))
    lab.start()
    lab.provision(first_password, password_b)
    client_a = lab.connect(CLIENT_A, first_password)
    client_b = lab.connect(CLIENT_B, password_b)
    before_reconnect = lab.publish(CLIENT_A, client_a, 1)
    original_b = lab.publish(CLIENT_B, client_b, 1)
    require(not lab.admits(CLIENT_A, None), "Ingress without a broker record was accepted")
    require(not lab.admits(CLIENT_A, original_b), "Ingress from B was accepted for A")
    print("PASS missing binding and cross-device binding denied")

    client_a.stdin.close()
    lab.disconnected(CLIENT_A)
    require(client_a.wait(timeout=TIMEOUT) == 0, "A did not disconnect cleanly")
    client_a = lab.connect(CLIENT_A, first_password)
    before_rotate = lab.publish(CLIENT_A, client_a, 2)
    require(not lab.admits(CLIENT_A, before_reconnect), "Same-boot old session survived reconnect")
    print("PASS broker-owned CONNECT and ingress; same-boot late ingress denied after reconnect")

    # Đóng admission trước lệnh quản trị và chỉ mở sau xác nhận cùng CONNECT mới.
    lab.paused.add(CLIENT_A)
    require(not lab.admits(CLIENT_A, before_rotate), "Ingress was accepted during rotation")
    lab.control({"command": "setClientPassword", "username": CLIENT_A, "password": rotated_password})
    lab.disconnected(CLIENT_A)
    client_a.stdin.close()
    client_a.wait(timeout=TIMEOUT)
    lab.expect_denied(first_password)
    client_a = lab.connect(CLIENT_A, rotated_password)
    lab.paused.remove(CLIENT_A)
    before_revoke = lab.publish(CLIENT_A, client_a, 3)
    require(not lab.admits(CLIENT_A, before_rotate), "Old session survived credential rotation")
    require(lab.publish(CLIENT_B, client_b, 2).session == original_b.session, "Rotation disturbed B")
    print("PASS broker disconnect on rotate; old credential and delayed ingress denied; B unchanged")

    lab.paused.add(CLIENT_A)
    lab.control({"command": "disableClient", "username": CLIENT_A})
    lab.disconnected(CLIENT_A)
    client_a.stdin.close()
    client_a.wait(timeout=TIMEOUT)
    lab.expect_denied(rotated_password)
    # Kiểm tra fence từ DISCONNECT độc lập với cờ pending của thao tác quản trị.
    lab.paused.remove(CLIENT_A)
    require(not lab.admits(CLIENT_A, before_revoke), "Old session survived credential revoke")
    require(lab.publish(CLIENT_B, client_b, 3).session == original_b.session, "Revocation disturbed B")
    print("PASS broker disconnect on revoke; revoked credential and delayed ingress denied; B unchanged")


# Param: lab — broker fixture đã mount callback, với log debug để đợi SUBACK và theo dõi PUBLISH.
# Side effects: giữ một subscriber thật qua cả ba lần gửi, đo callback và nội dung giao nhận.
def check_qos_delivery(lab):
    password_a, password_b = (secrets.token_hex(24) for _ in range(2))
    topic = hello_topic(CLIENT_A)
    lab.start()
    lab.provision(password_a, password_b)
    lab.expect_denied(secrets.token_hex(24))
    # B chỉ được đọc đúng topic thử nghiệm; giữ A là publisher ràng buộc theo client ID.
    lab.control(*(
        {"command": "addRoleACL", "rolename": CLIENT_B, "acltype": access, "topic": topic, "allow": True}
        for access in ("subscribeLiteral", "publishClientReceive")
    ))
    subscriber = subprocess.Popen(
        lab.mqtt_command("mosquitto_sub", CLIENT_B, "-i", CLIENT_B, "-t", topic,
                         "-F", "%q|%r|%p", "-C", "2", "-W", str(TIMEOUT)),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    lab.clients.append(subscriber)
    subscriber.stdin.write((password_b + "\n").encode())
    subscriber.stdin.close()
    lab.expect_event("QoS fixture subscription ready", rf"Sending SUBACK to {CLIENT_B}.*")

    expected_deliveries = []
    with subscriber.stdout as output:
        for sequence, qos in ((1, 1), (2, 0), (3, 1)):
            payload = f'{{"bootId":"synthetic-boot","seq":{sequence}}}'
            command = lab.mqtt_command("mosquitto_pub", CLIENT_A, "-i", CLIENT_A, "-t", topic,
                                       "-m", payload, "-d")
            command[command.index("-q") + 1] = str(qos)
            published = subprocess.run(command, input=(password_a + "\n").encode(),
                                       capture_output=True, timeout=TIMEOUT)
            session = lab.record("connect", CLIENT_A)
            if qos == 0:
                # QoS 0 không có PUBACK. Dùng dấu broker nhận gói và kiểm không có callback ingress marker.
                lab.expect_event("QoS 0 reached broker", rf"Received PUBLISH from {CLIENT_A} "
                                 rf"\(d0, q0, r0, m0, '{re.escape(topic)}', .*\)")
            else:
                require(published.returncode == 0 and b"received PUBACK" in published.stdout,
                        "QoS 1 positive publish did not receive PUBACK")
                require(lab.record("ingress", CLIENT_A, sequence) == session,
                        "QoS 1 ingress used a different broker session")
                expected_deliveries.append(f"1|0|{payload}".encode())
            # Subscriber có thể đóng trước publisher khi nhận đủ hai gói; chỉ so marker của A.
            close = lab.expect_event("QoS publisher outcome", "presence-provenance "
                                     rf"(ingress|disconnect) {CLIENT_A} ([1-9][0-9]*) ([0-9])")
            require(close.groups() == ("disconnect", str(session.epoch), "0"),
                    f"Unexpected {CLIENT_A} {close[1]} before disconnect for QoS {qos}")

        require(subscriber.wait(timeout=TIMEOUT) == 0, "Expected two positive subscriber deliveries")
        require(output.read().splitlines() == expected_deliveries,
                "Subscriber did not receive exactly the two QoS 1 markers")
    print("PASS QoS 0 reached broker without ingress marker or subscriber delivery; QoS 1 delivered twice")


# Xác minh image trước khi build, chỉ export một callback rồi chạy hai container lần lượt.
def run_provenance():
    verify_runtime_image()
    with tempfile.TemporaryDirectory(prefix="presence-provenance-") as directory:
        plugin = build_plugin(directory)
        print(f"Fixture plugin SHA-256: {hashlib.sha256(plugin.read_bytes()).hexdigest()}")
        profile = Path(directory) / "qos-fixture.conf"
        # Giữ nguyên cấu hình đã dùng, chỉ bật dấu broker debug cho fixture QoS.
        profile.write_text(ProvenanceLab.profile.read_text(encoding="utf-8") + "\nlog_type debug\n",
                           encoding="utf-8")
        for check in (check_lifecycle, check_qos_delivery):
            lab = ProvenanceLab(plugin)
            if check is check_qos_delivery:
                lab.profile = profile
            try:
                check(lab)
            finally:
                lab.close()
                print(f"PASS owned container cleanup: {lab.container_id}")


if __name__ == "__main__":
    run_provenance()
