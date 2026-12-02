"""Kiểm quyền FEAT-TN-067 trên Auth Lab disposable do bên giữ fixture khởi chạy."""

import argparse
import base64
from contextlib import ExitStack
from datetime import datetime, timezone
import hashlib
import http.client
import re
import secrets
import socket
import sys
from time import monotonic
from urllib.parse import quote
from uuid import UUID

from test_member_list_live import MemberCheckFailed, fixture_actor, require
from test_member_patch_live import denied
from verify_provider import (
    build_masked_websocket_frame,
    close_websocket_probe,
    has_workspace_page,
    header,
    open_authenticated_websocket,
    receive_websocket_bytes,
    receive_websocket_frame,
    request,
)


# So sánh đúng mã công khai và hình dạng lỗi, tránh coi 403/400 bất kỳ là bằng chứng cách ly.
def require_denial(reply, expected_status, expected_code, check):
    """Kiểm response lỗi không kèm dữ liệu protected; chỉ chuyển tên phép kiểm cố định khi sai."""
    status, headers, body = reply
    try:
        denied((status, body), expected_status, expected_code)
    except (MemberCheckFailed, ValueError):
        raise MemberCheckFailed(check) from None
    require(header(headers, 'cache-control') == 'no-store'
            and body['error']['message'] == 'Không thể hoàn tất yêu cầu. Vui lòng kiểm tra trạng thái và thử lại.',
            check)


# Lấy đúng capability do HTTP cấp cho workspace của actor, giữ nguyên giá trị trong RAM.
def issue_ticket(port, credentials, workspace):
    """Trả ticket một lần và hạn dùng từ POST scoped để kiểm thời điểm từ chối replay."""
    status, headers, result = request(port, 'POST', '/realtime/tickets',
                                      headers={**credentials, 'X-Workspace-Id': workspace})
    require(status == 201 and header(headers, 'cache-control') == 'no-store'
            and isinstance(result, dict) and set(result) == {'ticket', 'expiresAt'}
            and isinstance(result['ticket'], str) and re.fullmatch('[0-9a-f]{64}', result['ticket'])
            and isinstance(result['expiresAt'], str), 'AUTHORITY_TICKET_ISSUE')
    try:
        expiry = datetime.fromisoformat(result['expiresAt'].replace('Z', '+00:00'))
    except ValueError:
        raise MemberCheckFailed('AUTHORITY_TICKET_EXPIRY') from None
    require(expiry.utcoffset() is not None, 'AUTHORITY_TICKET_EXPIRY')
    return result['ticket'], expiry


# Helper provider chỉ trả kết quả handshake thành công. Case âm cần phân biệt 1008 với lỗi mạng.
def require_ticket_policy_close(port, ticket):
    """Nâng cấp WebSocket thật, gửi ticket ở frame đầu rồi kiểm frame close 1008, không ghi payload."""
    nonce = base64.b64encode(secrets.token_bytes(16)).decode('ascii')
    accept = base64.b64encode(hashlib.sha1(
        (nonce + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode('ascii')).digest())
    upgrade = (
        'GET /api/v1/realtime HTTP/1.1\r\n'
        f'Host: 127.0.0.1:{port}\r\n'
        'Upgrade: websocket\r\nConnection: Upgrade\r\n'
        f'Sec-WebSocket-Key: {nonce}\r\nSec-WebSocket-Version: 13\r\n'
        'Origin: http://localhost:5173\r\n\r\n'
    )
    with socket.create_connection(('127.0.0.1', port), timeout=5) as connection:
        connection.sendall(upgrade.encode('ascii'))
        response = bytearray()
        while not response.endswith(b'\r\n\r\n'):
            require(len(response) < 16384, 'AUTHORITY_WS_HEADER_BUDGET')
            response.extend(receive_websocket_bytes(connection, 1))
        status, *lines = bytes(response).split(b'\r\n')
        headers = dict((name.lower(), value.strip()) for name, _, value in
                       (line.partition(b':') for line in lines if b':' in line))
        require(status == b'HTTP/1.1 101 Switching Protocols'
                and headers.get(b'sec-websocket-accept') == accept, 'AUTHORITY_WS_UPGRADE')
        connection.sendall(build_masked_websocket_frame(1, ticket.encode('ascii')))
        opcode, payload = receive_websocket_frame(connection)
        require(opcode == 8 and payload == b'\x03\xf0Authentication required.',
                'AUTHORITY_WS_REVOKED_CLOSE_1008')
        connection.sendall(build_masked_websocket_frame(8, payload))


# Đọc snapshot được public API cho phép để gắn role và revision với từng workspace thực.
def read_workspace(port, credentials, workspace, role):
    """Trả workspace detail đúng ID và role fixture; giá trị response chỉ được giữ trong RAM."""
    status, headers, body = request(port, 'GET', f'/workspaces/{workspace}', headers=credentials)
    require(status == 200 and header(headers, 'cache-control') == 'no-store'
            and isinstance(body, dict) and body.get('id') == workspace
            and body.get('role') == role and body.get('membershipStatus') == 'ACTIVE'
            and type(body.get('membershipRevision')) is int and body['membershipRevision'] > 0
            and type(body.get('membershipAuthzVersion')) is int and body['membershipAuthzVersion'] > 0,
            'AUTHORITY_WORKSPACE_DETAIL')
    return body


# Tách lỗi cursor bound với lỗi thiếu Admin, vì handler kiểm binding trước quyết định role.
def verify_cursor(port, credentials, workspace_a, workspace_b, workspace_d):
    """Đọc cursor A hợp lệ và kiểm từ chối trên B/USER và D/ADMIN qua API thật."""
    path_a = f'/workspaces/{workspace_a}/members?limit=1'
    status, headers, page = request(port, 'GET', path_a, headers=credentials)
    require(status == 200 and header(headers, 'cache-control') == 'no-store'
            and isinstance(page, dict) and isinstance(page.get('items'), list)
            and len(page['items']) == 1 and isinstance(page['items'][0], dict)
            and page['items'][0].get('workspaceId') == workspace_a
            and isinstance(page.get('nextCursor'), str) and page['nextCursor'], 'AUTHORITY_CURSOR_A')
    cursor_query = '&cursor=' + quote(page['nextCursor'], safe='')
    status, _, continuation = request(port, 'GET', path_a + cursor_query, headers=credentials)
    require(status == 200 and isinstance(continuation, dict) and isinstance(continuation.get('items'), list)
            and len(continuation['items']) == 1 and isinstance(continuation['items'][0], dict)
            and continuation['items'][0].get('workspaceId') == workspace_a
            and continuation['items'][0].get('userId') != page['items'][0].get('userId'),
            'AUTHORITY_CURSOR_A_CONTROL')
    visit_b = f'/workspaces/{workspace_b}/members?limit=1'
    require_denial(request(port, 'GET', visit_b, headers=credentials), 403, 'FORBIDDEN', 'AUTHORITY_B_ROLE')
    require_denial(request(port, 'GET', visit_b + cursor_query, headers=credentials),
                   400, 'CURSOR_INVALID', 'AUTHORITY_CURSOR_B_REPLAY')
    visit_d = f'/workspaces/{workspace_d}/members?limit=1'
    status, _, page_d = request(port, 'GET', visit_d, headers=credentials)
    require(status == 200 and isinstance(page_d, dict) and isinstance(page_d.get('items'), list)
            and len(page_d['items']) == 1 and isinstance(page_d['items'][0], dict)
            and page_d['items'][0].get('workspaceId') == workspace_d, 'AUTHORITY_D_ADMIN_CONTROL')
    require_denial(request(port, 'GET', visit_d + cursor_query, headers=credentials),
                   400, 'CURSOR_INVALID', 'AUTHORITY_CURSOR_D_REPLAY')


# Đổi USER ở B bằng API của Admin B; giữ A và D làm scope control của chính subject.
def suspend_then_check_tickets(port, user_id, subject, admin, workspace_a, workspace_b, workspace_d):
    """Kiểm B mất quyền sau CAS và A xác thực đúng một lần trong hạn dùng của ticket."""
    before_a = read_workspace(port, subject, workspace_a, 'ADMIN')
    before_b = read_workspace(port, subject, workspace_b, 'USER')
    before_d = read_workspace(port, subject, workspace_d, 'ADMIN')
    # Cursor picker global ph?i m?t hi?u l?c n?u t?p quy?n c?a ch?nh phi?n thay ??i.
    picker_path = '/workspaces?limit=1'
    status, headers, page = request(port, 'GET', picker_path, headers=subject)
    require(status == 200 and header(headers, 'cache-control') == 'no-store'
            and has_workspace_page(page) and isinstance(page['nextCursor'], str)
            and page['nextCursor'], 'AUTHORITY_PICKER_CURSOR')
    picker_continuation = picker_path + '&cursor=' + quote(page['nextCursor'], safe='')
    status, _, next_page = request(port, 'GET', picker_continuation, headers=subject)
    require(status == 200 and has_workspace_page(next_page)
            and len(page['items']) == len(next_page['items']) == 1
            and page['items'][0]['id'] != next_page['items'][0]['id'],
            'AUTHORITY_PICKER_CURSOR_CONTROL')
    issued_at = monotonic()
    ticket_b, _ = issue_ticket(port, subject, workspace_b)
    ticket_a, expiry_a = issue_ticket(port, subject, workspace_a)
    expected_revision = before_b['membershipRevision']
    status, headers, changed = request(port, 'PATCH', f'/workspaces/{workspace_b}/members/{user_id}',
                                        {'status': 'SUSPENDED'}, {**admin, 'If-Match': f'"{expected_revision}"'})
    require(status == 200 and header(headers, 'cache-control') == 'no-store'
            and isinstance(changed, dict) and changed.get('workspaceId') == workspace_b
            and changed.get('userId') == user_id and changed.get('status') == 'SUSPENDED'
            and changed.get('role') == 'USER' and changed.get('revision') == expected_revision + 1
            and changed.get('authzVersion') == before_b['membershipAuthzVersion'] + 1,
            'AUTHORITY_B_SUSPEND_COMMIT')
    # Budget ngắn hơn TTL để kết quả âm không thể chỉ do ticket hết hạn.
    require(monotonic() - issued_at < 20, 'AUTHORITY_TICKET_TTL_BUDGET')
    require_ticket_policy_close(port, ticket_b)
    require(monotonic() - issued_at < 25, 'AUTHORITY_TICKET_TTL_BUDGET')
    close_websocket_probe(open_authenticated_websocket(port, ticket_a))
    require_ticket_policy_close(port, ticket_a)
    # Kiểm sau close để mã 1008 do hết hạn không thể được tính là từ chối replay.
    require(datetime.now(timezone.utc) < expiry_a and monotonic() - issued_at < 30,
            'AUTHORITY_A_REPLAY_WITHIN_TICKET_LIFETIME')
    require_denial(request(port, 'GET', picker_continuation, headers=subject),
                   400, 'CURSOR_INVALID', 'AUTHORITY_PICKER_CURSOR_REVOKED')
    require_denial(request(port, 'GET', f'/workspaces/{workspace_b}', headers=subject),
                   404, 'RESOURCE_NOT_FOUND', 'AUTHORITY_B_DETAIL_REVOKED')
    require(read_workspace(port, subject, workspace_a, 'ADMIN') == before_a
            and read_workspace(port, subject, workspace_d, 'ADMIN') == before_d, 'AUTHORITY_OTHER_SCOPE_UNCHANGED')


# Run ID tạo namespace email fixture. Workspace D do custodian seed riêng, không cấp dữ liệu từ input.
def verify_authority(port, run_id, workspace_d, password):
    """Chạy hai ma trận trên Auth Lab đã attestation, đóng các phiên qua ExitStack."""
    with ExitStack() as sessions:
        user_id, subject = sessions.enter_context(fixture_actor(port, f'probe-{run_id}-0@example.invalid', password))
        _, admin = sessions.enter_context(fixture_actor(port, f'probe-{run_id}-4@example.invalid', password))
        status, _, picker = request(port, 'GET', '/workspaces', headers=subject)
        require(status == 200 and has_workspace_page(picker) and picker['nextCursor'] is None,
                'AUTHORITY_PICKER')
        by_id = {row['id']: row['role'] for row in picker['items']}
        primary = [identity for identity, role in by_id.items() if role == 'ADMIN' and identity != workspace_d]
        secondary = [identity for identity, role in by_id.items() if role == 'USER']
        require(len(picker['items']) == len(by_id) == 3 and by_id.get(workspace_d) == 'ADMIN'
                and len(primary) == len(secondary) == 1, 'AUTHORITY_FIXTURE_ROLES')
        workspace_a, workspace_b = primary[0], secondary[0]
        read_workspace(port, admin, workspace_b, 'ADMIN')
        verify_cursor(port, subject, workspace_a, workspace_b, workspace_d)
        suspend_then_check_tickets(port, user_id, subject, admin, workspace_a, workspace_b, workspace_d)


# Không nhận credential qua argv hoặc environment; caller cung cấp stdin riêng một dòng.
def main():
    """Đọc thông tin fixture hữu hạn và chỉ in mã kiểm cố định; teardown DB thuộc custodian."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--run-id', type=UUID, required=True)
    parser.add_argument('--peer-admin-workspace', type=UUID, required=True)
    args = parser.parse_args()
    if not 1024 <= args.port <= 65535 or sys.stdin.isatty():
        print('BLOCKED TN067_OWNED_FIXTURE_REQUIRED')
        return 2
    try:
        line = sys.stdin.readline(512)
        if not line.endswith('\n') or not line.strip():
            print('BLOCKED TN067_PRIVATE_FIXTURE_INPUT_REQUIRED')
            return 2
        verify_authority(args.port, args.run_id, str(args.peer_admin_workspace), line.rstrip('\r\n'))
    except MemberCheckFailed as error:
        print('FAIL TN067', error)
        return 1
    except (OSError, EOFError, KeyError, TypeError, ValueError, RuntimeError, http.client.HTTPException):
        print('FAIL TN067_TRANSPORT_OR_RESPONSE')
        return 1
    print('PASS TN067_HTTP_AND_WS_ASSERTIONS')
    return 0


if __name__ == '__main__':
    sys.exit(main())
