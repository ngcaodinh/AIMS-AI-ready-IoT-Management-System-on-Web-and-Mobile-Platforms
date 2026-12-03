"""Kiểm TLS và hướng giao nhận MQTT với CA giả trong container sở hữu riêng."""

from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile
from uuid import uuid4

from device_acl import DEVICE_PUBLISH, DEVICE_RECEIVE
from run_device_acl import DeviceAclLab, verify
from run_presence_lifecycle import TIMEOUT
from run_presence_provenance import require


class DeviceTlsAclLab(DeviceAclLab):
    # Param: certificates — thư mục chứa duy nhất các file TLS cần gắn chỉ đọc trong container.
    def __init__(self, certificates):
        super().__init__()
        configure_tls(self, certificates)


# Param: lab — fixture dùng broker và CLI chung. Param: certificates — mount tạm chỉ đọc.
# Side effects: mọi client dùng hostname có SAN và CA của lượt chạy, giữ xác minh TLS mặc định.
def configure_tls(lab, certificates):
    lab.profile = Path(__file__).with_name("device_acl_tls.conf").resolve()
    lab.host = "localhost"
    lab.connection_options = ("-p", "18883", "--cafile", "/fixture-tls/ca.crt")
    lab.fixture_mounts = ("--mount", f"type=bind,src={certificates},dst=/fixture-tls,readonly")


# Param: directory — thư mục tạm do lượt chạy sở hữu.
# Output: thư mục mount chứa hai CA công khai và cặp server, khóa CA luôn ở ngoài mount.
def generate_certificates(directory):
    openssl = shutil.which("openssl")
    require(openssl is not None, "OpenSSL unavailable for synthetic certificates")
    mounted = directory / "broker"
    mounted.mkdir()

    # Param: options — tham số OpenSSL cố định và tên file tạm, không có credential thật.
    def generate(*options):
        result = subprocess.run([openssl, *options], cwd=directory, capture_output=True, timeout=TIMEOUT)
        require(result.returncode == 0, "Synthetic TLS certificate generation failed")

    for name in ("ca", "wrong-ca"):
        generate("req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                 "-subj", f"/CN=AIMS synthetic {name}", "-addext", "basicConstraints=critical,CA:TRUE",
                 "-keyout", f"{name}.key", "-out", f"broker/{name}.crt")
    generate("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
             "-keyout", "broker/server.key", "-out", "server.csr")
    (directory / "server.ext").write_text(
        "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n", encoding="ascii",
    )
    generate("x509", "-req", "-in", "server.csr", "-CA", "broker/ca.crt", "-CAkey", "ca.key",
             "-set_serial", "1", "-days", "1", "-extfile", "server.ext", "-out", "broker/server.crt")
    return mounted


# Param: lab, username, client_id, password — broker fixture và principal giả đã cấp.
# Param: topic — topic hợp lệ để lỗi chỉ xuất phát từ TLS hoặc QoS.
# Side effects: chạy client với CA/SAN, danh tính và QoS khác nhau để đo giới hạn thực tế của listener.
def check_transport(lab, username, client_id, password, topic):
    command = lab.mqtt_command("mosquitto_pub", username, "-i", client_id, "-t", topic, "-m", "tls-probe")
    correct = subprocess.run(command, input=(password + "\n").encode(), capture_output=True, timeout=TIMEOUT)
    require(correct.returncode == 0, "Expected TLS with trusted CA and localhost SAN")
    lab.expect_event("TLS MQTT session", rf"Received PUBLISH from {client_id} \(d0, q1, r0, m\d+, '{re.escape(topic)}', .*\)")

    wrong_ca = [arg if arg != "/fixture-tls/ca.crt" else "/fixture-tls/wrong-ca.crt" for arg in command]
    wrong_san = [arg if arg != "localhost" else "127.0.0.1" for arg in command]
    cafile = command.index("--cafile")
    cleartext = command[:cafile] + command[cafile + 2:]
    for case, attempted, expected in (
        ("wrong CA", wrong_ca, rb"certificate verify failed"),
        ("wrong SAN", wrong_san, rb"(host|certificate).*verif|IP address mismatch"),
        ("cleartext", cleartext, rb"(connection|protocol).*(lost|error|reset)"),
    ):
        result = subprocess.run([*attempted, "-d"], input=(password + "\n").encode(),
                                capture_output=True, timeout=TIMEOUT)
        require(result.returncode != 0 and re.search(expected, result.stderr + result.stdout, re.IGNORECASE),
                f"Expected TLS rejection for {case}, client exit {result.returncode}")

    qos_two = command.copy()
    qos_two[qos_two.index("-q") + 1] = "2"
    result = subprocess.run(qos_two, input=(password + "\n").encode(),
                            capture_output=True, timeout=TIMEOUT)
    require(result.returncode != 0, "Expected QoS 2 rejection at the fixture listener")
    require(lab.run_client("mosquitto_pub", username, secrets.token_hex(24),
                           "-i", client_id, "-t", topic, "-n") == 5,
            "Expected wrong credential rejection after verified TLS")
    anonymous = subprocess.run(
        ["docker", "exec", lab.name, "mosquitto_pub", "-h", lab.host, *lab.connection_options,
         "-V", "mqttv311", "-q", "1", "-t", topic, "-n"],
        capture_output=True, timeout=TIMEOUT,
    )
    require(anonymous.returncode == 5, "Expected anonymous MQTT rejection after verified TLS")
    print("PASS TLS CA/SAN; wrong CA, hostname, cleartext, QoS 2, anonymous and wrong password rejected")

    # max_qos chỉ đặt trần; đo QoS 0 trên đúng topic của thiết bị giả để ghi lại gate ingress còn thiếu.
    qos_zero = command.copy()
    qos_zero[qos_zero.index("-q") + 1] = "0"
    result = subprocess.run(qos_zero, input=(password + "\n").encode(),
                            capture_output=True, timeout=TIMEOUT)
    require(result.returncode == 0, "Expected stock listener QoS 0 observation")
    lab.expect_event("QoS 0 limitation",
                     rf"Received PUBLISH from {client_id} \(d0, q0, r0, m0, '{re.escape(topic)}', .*\)")
    print("OBSERVED stock listener accepts QoS 0; product QoS 1 ingress gate remains open")


# Param: lab — broker TLS đang chạy. Param: publisher/subscriber — bộ username, client ID và password giả.
# Param: topics — hướng gửi cần đối chiếu. Side effects: kiểm PUBACK và nội dung giao QoS 1, không retain.
def check_direction(lab, publisher, subscriber, topics):
    name, identity, password = subscriber
    subscriptions = [part for topic in topics for part in ("-t", topic)]
    client = subprocess.Popen(
        lab.mqtt_command("mosquitto_sub", name, "-i", identity, *subscriptions,
                         "-F", "%q|%r|%t|%p", "-C", str(len(topics)), "-W", "10"),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    lab.clients.append(client)
    client.stdin.write((password + "\n").encode())
    client.stdin.close()
    lab.expect_event("TLS subscriber ready", rf"Sending SUBACK to {identity}.*")
    name, identity, password = publisher
    expected_deliveries = []
    for topic in topics:
        result = lab.client_result("mosquitto_pub", name, password, "-i", identity,
                                   "-t", topic, "-m", "tls-fixture", "-d")
        require(result.returncode == 0 and b"received PUBACK" in result.stdout,
                "Expected MQTT QoS 1 PUBACK")
        expected_deliveries.append(f"1|0|{topic}|tls-fixture".encode())
    require(client.wait(timeout=TIMEOUT) == 0, "Expected all TLS fixture deliveries")
    with client.stdout as output:
        require(output.read().splitlines() == expected_deliveries, "Unexpected QoS, retain, topic or payload")


# Param: lab — broker fixture có default deny đã kiểm. Side effects: cấp đúng hướng cho app/device giả.
def check_tls_and_delivery(lab):
    device_id = uuid4()
    device = ("tls-device", "tls-device-client", secrets.token_hex(24))
    app = ("tls-app", "tls-app-client", secrets.token_hex(24))
    lab.create_device(device_id, *device)
    root = f"iot/v1/devices/{device_id}"
    incoming = [f"{root}/{leaf}" for leaf in DEVICE_PUBLISH]
    outgoing = [f"{root}/{leaf}" for leaf in DEVICE_RECEIVE]
    role = app[0]
    grants = [(action, topic) for topic in incoming for action in ("subscribeLiteral", "publishClientReceive")]
    grants.extend(("publishClientSend", topic) for topic in outgoing)
    lab.control(
        {"command": "createRole", "rolename": role},
        *({"command": "addRoleACL", "rolename": role, "acltype": action, "topic": topic, "allow": True}
          for action, topic in grants),
        {"command": "createClient", "username": app[0], "clientid": app[1],
         "password": app[2], "roles": [{"rolename": role}]},
    )
    check_transport(lab, *device, incoming[1])
    check_direction(lab, device, app, incoming)
    check_direction(lab, app, device, outgoing)
    print("PASS actual QoS 1/non-retained delivery and PUBACK on all six core topic directions")


# Tạo CA tạm, chạy ACL cũ qua TLS và kiểm cleanup trước khi dọn file chứng thư.
def run_tls_acl():
    with tempfile.TemporaryDirectory(prefix="aims-device-tls-") as directory:
        verify(DeviceTlsAclLab(generate_certificates(Path(directory))), check_tls_and_delivery)


if __name__ == "__main__":
    run_tls_acl()
