"""Chính sách Dynamic Security cho sáu topic MQTT thiết bị trong BA §34."""

from uuid import UUID


# Mặc định chặn cả nhận dữ liệu; unsubscribe chỉ xóa quyền nhận hiện tại.
DEFAULT_ACCESS = {
    "publishClientSend": False,
    "publishClientReceive": False,
    "subscribe": False,
    "unsubscribe": True,
}
DEVICE_PUBLISH = ("telemetry", "hello", "heartbeat", "results")
DEVICE_RECEIVE = ("commands", "receipts")


# Param: control — kênh provisioning đã xác thực, ghép và kiểm tra ACK từng lệnh.
# Param: device_id/role — UUID registry và role mới riêng của credential generation.
# Side effects: chỉ tạo role chưa gán client khi broker xác nhận default deny.
# Errors: dừng khi readback mặc định hoặc ACL sai; role còn lại phải được reconcile.
def install_device_role(control, device_id: UUID, role: str) -> None:
    (defaults,) = control({"command": "getDefaultACLAccess"})
    if not defaults_match(defaults["data"]["acls"]):
        raise RuntimeError("Unexpected Dynamic Security ACL defaults")
    control(*create_device_role(device_id, role))
    (reply,) = control({"command": "getRole", "rolename": role})
    if not role_matches(device_id, role, reply["data"]["role"]):
        raise RuntimeError("Unexpected Dynamic Security device role")


# Param: device_id — UUID đã tra từ registry, không lấy từ payload của board.
# Param: role — tên role riêng của credential generation do issuer cấp.
# Output: lệnh tạo role mới và ACL chính xác, chưa gán role cho client.
def create_device_role(device_id: UUID, role: str) -> tuple[dict, ...]:
    return (
        {"command": "createRole", "rolename": role},
        *(
            {
                "command": "addRoleACL",
                "rolename": role,
                "acltype": access,
                "topic": topic,
                "allow": True,
            }
            for access, topic in device_grants(device_id)
        ),
    )


# Param: device_id — UUID đã xác thực từ registry để dựng namespace cố định.
# Output: cặp loại ACL và topic chính xác, dùng chung cho create và readback.
def device_grants(device_id: UUID) -> tuple[tuple[str, str], ...]:
    if not isinstance(device_id, UUID):
        raise TypeError("device_id must be a UUID")
    base = f"iot/v1/devices/{device_id}"
    return (
        *(("publishClientSend", f"{base}/{leaf}") for leaf in DEVICE_PUBLISH),
        *(
            (access, f"{base}/{leaf}")
            for leaf in DEVICE_RECEIVE
            for access in ("subscribeLiteral", "publishClientReceive")
        ),
    )


# Param: response — danh sách ACL từ getDefaultACLAccess qua kênh đã xác thực.
# Output: chỉ chấp nhận readback đủ và đúng bốn mặc định của profile.
def defaults_match(response: list) -> bool:
    if not isinstance(response, list) or len(response) != len(DEFAULT_ACCESS):
        return False
    expected = DEFAULT_ACCESS.copy()
    for acl in response:
        if not isinstance(acl, dict):
            return False
        access = acl.get("acltype")
        if not isinstance(access, str) or access not in expected:
            return False
        if acl.get("allow") is not expected.pop(access):
            return False
    return not expected


# Param: device_id — UUID đã tra từ registry.
# Param: role — tên role được yêu cầu trong getRole.
# Param: response — dữ liệu role đọc lại từ broker đã xác thực.
# Output: từ chối ACL thiếu, dư, trùng hoặc có hướng đích sai.
def role_matches(device_id: UUID, role: str, response: dict) -> bool:
    if response.get("rolename") != role:
        return False
    acls = response.get("acls")
    if not isinstance(acls, list) or len(acls) != len(device_grants(device_id)):
        return False
    expected = set(device_grants(device_id))
    for acl in acls:
        if not isinstance(acl, dict) or acl.get("allow") is not True:
            return False
        access, topic = acl.get("acltype"), acl.get("topic")
        if not isinstance(access, str) or not isinstance(topic, str):
            return False
        grant = (access, topic)
        if grant not in expected:
            return False
        expected.remove(grant)
    return not expected
