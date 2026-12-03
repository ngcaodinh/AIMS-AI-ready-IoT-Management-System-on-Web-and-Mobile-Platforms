"""Chạy kiểm thử ACL core trên đúng Mosquitto candidate, bằng identity giả."""

from pathlib import Path
import re
import secrets
import subprocess
from uuid import uuid4

from device_acl import DEFAULT_ACCESS, device_grants, install_device_role
from run_presence_lifecycle import LifecycleLab, TIMEOUT
from run_presence_provenance import IMAGE, require, verify_runtime_image


class DeviceAclLab(LifecycleLab):
    image = IMAGE
    profile = Path(__file__).with_name("device_acl.conf").resolve()
    broker_version = "2.1.4"

    # Param: device_id — UUID fixture. Param: username — principal thử nghiệm.
    # Param: client_id — client ID cố định. Param: password — giá trị giả riêng lượt chạy.
    # Side effects: tạo role, đọc lại ACL rồi mới tạo client gắn role này.
    def create_device(self, device_id, username, client_id, password):
        install_device_role(self.control, device_id, username)
        self.control({"command": "createClient", "username": username, "clientid": client_id,
                      "password": password, "roles": [{"rolename": username}]})
        self.check_client_binding(username, client_id, disabled=False)

    # Param: username/client_id — tuple đã yêu cầu; disabled — trạng thái broker cần đọc lại.
    # Output: chỉ chấp nhận đúng một role, không group và cờ disable của broker 2.1.4.
    def check_client_binding(self, username, client_id, *, disabled):
        (reply,) = self.control({"command": "getClient", "username": username})
        client = reply["data"]["client"]
        require(client["username"] == username and client["clientid"] == client_id
                and [role["rolename"] for role in client["roles"]] == [username]
                and client.get("groups") == []
                and client.get("disabled", False) is disabled, "Unexpected device credential binding")

    # Param: tool — client CLI. Param: username/password — credential giả.
    # Param: options — tham số MQTT của ca test. Output: exit code, không in dữ liệu client.
    def run_client(self, tool, username, password, *options):
        return self.client_result(tool, username, password, *options).returncode

    # Param: tool, username, password, options — CLI và dữ liệu fixture của probe.
    # Output: phản hồi bị giữ trong bộ nhớ để đọc SUBACK, không đưa ra log.
    def client_result(self, tool, username, password, *options):
        return subprocess.run(
            self.mqtt_command(tool, username, *options),
            input=(password + "\n").encode(), capture_output=True, timeout=TIMEOUT,
        )

    # Param: username/client_id/password — phiên giả hiện hành.
    # Param: topic — topic cần đo. Param: allowed — dấu hiệu broker phải quan sát.
    # Side effects: gửi gói QoS1 và kiểm tra quyết định từ broker thay vì suy từ PUBACK.
    def check_publish(self, username, client_id, password, topic, allowed):
        require(self.run_client("mosquitto_pub", username, password, "-i", client_id, "-t", topic, "-n") == 0,
                "Publish probe did not complete")
        verb = "Received" if allowed else "Denied"
        self.expect_event("publish ACL", rf"{verb} PUBLISH from {client_id} .*'{re.escape(topic)}'.*")

    # Param: username/client_id/password — kết nối thử nghiệm. Param: topic — subscription cần thử.
    # Param: expected — return code trong SUBACK (1 hoặc 128), độc lập với exit code của CLI.
    def check_subscribe(self, username, client_id, password, topic, expected):
        result = self.client_result("mosquitto_sub", username, password, "-i", client_id,
                                    "-t", topic, "-E", "-W", "3", "-d")
        acknowledgements = re.findall(rb"Subscribed \(mid: \d+\): (\d+)", result.stdout)
        require(acknowledgements == [str(expected).encode()], "Unexpected MQTT SUBACK code")

    # Param: username/client_id/password — credential thiết bị thử nghiệm.
    # Param: own_topic/foreign_topic — hai topic exact để kiểm tra nhận và cô lập.
    # Side effects: gửi foreign trước own; thiết bị chỉ được nhận bản tin own.
    def check_delivery(self, username, client_id, password, own_topic, foreign_topic):
        publisher, publisher_password = "acl-fixture-publisher", secrets.token_hex(24)
        self.control({"command": "createRole", "rolename": publisher}, *(
            {"command": "addRoleACL", "rolename": publisher, "acltype": "publishClientSend",
             "topic": topic, "allow": True} for topic in (own_topic, foreign_topic)
        ), {"command": "createClient", "username": publisher, "clientid": publisher,
            "password": publisher_password, "roles": [{"rolename": publisher}]})
        subscriber = subprocess.Popen(
            self.mqtt_command("mosquitto_sub", username, "-i", client_id,
                              "-t", own_topic, "-t", foreign_topic, "-v", "-C", "1", "-W", "8"),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        self.clients.append(subscriber)
        subscriber.stdin.write((password + "\n").encode())
        subscriber.stdin.close()
        self.expect_event("subscriber ready", rf"Sending SUBACK to {client_id}.*")
        for topic in (foreign_topic, own_topic):
            require(self.run_client("mosquitto_pub", publisher, publisher_password, "-i",
                                    publisher, "-t", topic, "-m", "fixture-command") == 0,
                    "Fixture publisher failed")
        require(subscriber.wait(timeout=TIMEOUT) == 0, "Expected an own-device delivery")
        with subscriber.stdout as output:
            require(output.read().splitlines() == [f"{own_topic} fixture-command".encode()],
                    "Expected only own-device command delivery")

    # Param: username/client_id/password — principal thử có quyền publish đúng topic.
    # Param: topic — topic hợp lệ dùng để xác minh broker vẫn chặn cờ RETAIN.
    def check_retained_denied(self, username, client_id, password, topic):
        require(self.run_client("mosquitto_pub", username, password, "-i", client_id,
                                "-t", topic, "-r", "-m", "fixture-retained") != 0,
                "Unexpected retained publish success")


# Param: lab — broker fixture tùy chọn. Param: extra_checks — kiểm riêng trên cùng broker sau khi ACL đã xác minh.
# Side effects: kiểm quyền thuận/ngược, wildcard và revoke rồi dọn container do lượt chạy sở hữu.
def verify(lab=None, extra_checks=None):
    verify_runtime_image()
    if lab is None:
        lab = DeviceAclLab()
    try:
        lab.start()
        defaults = [
            {"acltype": access, "allow": allow} for access, allow in DEFAULT_ACCESS.items()
        ]
        lab.control({"command": "setDefaultACLAccess", "acls": [
            {**entry, "allow": True} if entry["acltype"] == "publishClientReceive" else entry
            for entry in defaults
        ]})
        device_a, device_b = uuid4(), uuid4()
        username, client_id, password = "acl-a", "acl-client-a", secrets.token_hex(24)
        password_b = secrets.token_hex(24)
        # Dùng lại cùng tên role sau khi sửa mặc định để chứng minh lần từ chối chưa tạo role.
        try:
            install_device_role(lab.control, device_a, username)
        except RuntimeError as error:
            require(str(error) == "Unexpected Dynamic Security ACL defaults",
                    "Expected unsafe broker defaults to block role creation")
        else:
            raise RuntimeError("Unsafe broker defaults allowed role creation")
        lab.control({"command": "setDefaultACLAccess", "acls": defaults})
        lab.create_device(device_a, username, client_id, password)
        lab.create_device(device_b, "acl-b", "acl-client-b", password_b)
        for access, topic in device_grants(device_a):
            if access == "publishClientSend":
                lab.check_publish(username, client_id, password, topic, True)
            if access == "subscribeLiteral":
                lab.check_subscribe(username, client_id, password, topic, 1)
                lab.check_publish(username, client_id, password, topic, False)

        foreign = f"iot/v1/devices/{device_b}"
        lab.check_publish(username, client_id, password, f"{foreign}/hello", False)
        own = f"iot/v1/devices/{device_a}"
        for topic in (f"{foreign}/commands", f"{own}/hello", f"{own}/#", "$SYS/#", "$CONTROL/#"):
            lab.check_subscribe(username, client_id, password, topic, 128)

        hello = f"{own}/hello"
        lab.check_retained_denied(username, client_id, password, hello)
        require(lab.run_client("mosquitto_pub", username, password,
                               "-i", "acl-wrong-id", "-t", hello, "-n") == 5,
                "Expected mismatched client ID to be rejected")
        active = subprocess.Popen(
            lab.mqtt_command("mosquitto_pub", username, "-i", client_id, "-t", hello, "-l"),
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        lab.clients.append(active)
        active.stdin.write((password + "\n").encode())
        active.stdin.flush()
        lab.expect_event("active credential", rf"New client connected .* as {client_id} .*")
        lab.control({"command": "disableClient", "username": username})
        lab.expect_event("revoked credential disconnect", rf"Client {client_id} .*disconnected.*")
        active.stdin.close()
        active.wait(timeout=TIMEOUT)
        require(lab.run_client("mosquitto_pub", username, password,
                               "-i", client_id, "-t", hello, "-n") == 5,
                "Expected revoked credential to be rejected")
        # Chỉ trong fixture: cho B SUBACK foreign nhưng giữ mặc định deny receive.
        # Barrier là bản tin own gửi sau foreign; tách kiểm tra receive khỏi subscribe.
        lab.control({"command": "addRoleACL", "rolename": "acl-b", "acltype": "subscribeLiteral",
                     "topic": f"{own}/commands", "allow": True})
        lab.check_subscribe("acl-b", "acl-client-b", password_b, f"{own}/commands", 1)
        lab.check_delivery("acl-b", "acl-client-b", password_b, f"{foreign}/commands", f"{own}/commands")
        print("PASS core ACL, default deny, client ID binding and revocation")
        if extra_checks is not None:
            extra_checks(lab)
    finally:
        lab.close()
        print(f"PASS owned broker cleanup: {lab.container_id}")


if __name__ == "__main__":
    verify()
