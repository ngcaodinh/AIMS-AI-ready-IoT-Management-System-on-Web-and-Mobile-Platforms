"""Chạy phép kiểm FEAT-TN-067 với Auth Lab và PostgreSQL dùng một lần."""

from contextlib import ExitStack
import json
import os
import secrets
import socket
import subprocess
import sys
import threading
from pathlib import Path
from uuid import UUID, uuid4

import run_local as launcher
from run_integrated_lab import disposable_database, ensure_denial_port_closed
from run_member_m2_test import close_bridge
from test_member_list_live import MemberCheckFailed, require
from test_member_patch_live import fixture_sql, seed_member
from test_workspace_authority_live import verify_authority


# Dùng cùng target GNU với linker đã khai báo trong backend/.cargo/config.toml.
CARGO_TARGET = 'x86_64-pc-windows-gnu'


# Cấp đúng đường ghi của PATCH và projection độc lập cho oracle sau logout.
# Input: database — container cô lập đã migrate và đã cấp role Auth Lab.
# Side effects: thêm ACL chỉ tồn tại trong container của lượt chạy.
def provision_oracle(database):
    """Giới hạn phần ACL bổ sung cho đường đổi quyền và đối soát không có credential."""
    database.sql("""
        GRANT SELECT (workspace_id, email_digest, admission_generation, updated_at),
            INSERT (workspace_id, email_digest, admission_generation, updated_at),
            UPDATE (admission_generation, updated_at) ON membership_admission_fences TO iot_repository_probe;
        GRANT SELECT (workspace_id, issued_by_user_id, email_digest, used_at, revoked_at, expired_at),
            UPDATE (revoked_at) ON workspace_invitations TO iot_repository_probe;
        GRANT SELECT (workspace_id, api_key_id, owner_user_id) ON api_keys TO iot_repository_probe;
        GRANT SELECT (workspace_id, command_id, actor_user_id, api_key_id, action_execution_id,
            state, dispatch_intent_at, outcome, revision),
            UPDATE (state, outcome, terminal_at, revision) ON commands TO iot_repository_probe;
        GRANT SELECT (workspace_id, rule_execution_id, owner_user_id_snapshot, state),
            UPDATE (state, ended_at, failure_reason) ON rule_executions TO iot_repository_probe;
        GRANT SELECT (workspace_id, rule_execution_id, action_execution_id, action_position, command_id, state),
            UPDATE (state, ended_at, reason_code) ON action_executions TO iot_repository_probe;
        GRANT SELECT (workspace_id, rule_execution_id, action_position, state, lease_generation),
            UPDATE (state, lease_until, lease_generation) ON action_jobs TO iot_repository_probe;
        GRANT SELECT (workspace_id, recipient_user_id, state, lease_generation),
            UPDATE (state, terminal_at, next_attempt_at, lease_until, lease_generation)
            ON push_deliveries TO iot_repository_probe;
        GRANT SELECT (workspace_id, webhook_subscription_id, state, lease_generation),
            UPDATE (state, terminal_at, next_attempt_at, lease_until, lease_generation)
            ON webhook_deliveries TO iot_repository_probe;
        GRANT SELECT (workspace_id, webhook_subscription_id, owner_user_id, lifecycle_status, revision),
            UPDATE (lifecycle_status, revision, updated_at) ON webhook_subscriptions TO iot_repository_probe;

        CREATE ROLE tn067_observer NOLOGIN;
        GRANT USAGE ON SCHEMA public TO tn067_observer;
        GRANT SELECT (workspace_id, authorization_version) ON workspaces TO tn067_observer;
        GRANT SELECT (workspace_id, user_id, role, status, revision, authorization_version,
            current_grant_generation) ON memberships TO tn067_observer;
        GRANT SELECT (workspace_id, user_id, grant_generation, revoked_at)
            ON membership_grants TO tn067_observer;
        GRANT SELECT (session_id, user_id, client_type, issued_at, revoked_at)
            ON sessions TO tn067_observer;
        GRANT SELECT (workspace_id, user_id, session_id, grant_generation,
            workspace_authorization_version, membership_authorization_version,
            issued_at, expires_at, consumed_at, revoked_at) ON websocket_tickets TO tn067_observer;
        GRANT SELECT (workspace_id, actor_user_id, resource_id, event_type, outcome)
            ON audit_events TO tn067_observer;
        GRANT SELECT (workspace_id, event_type, payload, created_at)
            ON outbox_events TO tn067_observer;
        GRANT tn067_observer TO iot_migrator WITH INHERIT FALSE, SET TRUE;
    """, database=launcher.DATABASE, role=database.ADMIN)
    # Kiểm quyền hiệu lực sau cấp quyền, kể cả quyền PUBLIC có thể bị kế thừa.
    result = database.sql("""
        SELECT has_column_privilege('tn067_observer', 'websocket_tickets', 'consumed_at', 'SELECT')
           AND NOT has_column_privilege('tn067_observer', 'websocket_tickets', 'ticket_digest', 'SELECT')
           AND NOT has_column_privilege('tn067_observer', 'sessions', 'token_digest', 'SELECT')
           AND NOT has_any_column_privilege('tn067_observer', 'websocket_tickets', 'UPDATE')
           AND NOT has_any_column_privilege('tn067_observer', 'memberships', 'UPDATE')
           AND NOT has_function_privilege('tn067_observer', 'consume_websocket_ticket(bytea)', 'EXECUTE')
           AND NOT has_any_column_privilege('iot_repository_probe', 'device_credentials', 'SELECT')
           AND NOT has_schema_privilege('iot_repository_probe', 'public', 'CREATE');
    """, database=launcher.DATABASE, role=database.ADMIN)
    require(result.stdout.strip() == 't', 'AUTHORITY_FIXTURE_ACL')


# Bổ sung dữ liệu tối thiểu để A có cursor và D là đối chứng cùng quyền Admin.
# Input: database — container riêng; run_id và user_ids — provenance của seed Auth Lab.
# Output: UUID A, B, D theo thứ tự, chỉ giữ trong bộ nhớ.
def seed_scope(database, run_id, user_ids):
    """Gắn đối chứng với hai workspace do chính lượt Auth Lab tạo."""
    # Run UUID đã được chuẩn hóa; user/workspace UUID được bind qua fixture_sql.
    lookup = f"""SELECT workspace_id FROM workspaces
        WHERE created_by_user_id=:'actor'::uuid AND description='AUTH_HTTP_LAB:{run_id}';"""
    workspace_a, workspace_b = (
        str(UUID(fixture_sql(database, lookup, actor=user_ids[index]))) for index in (0, 4)
    )
    seed_member(database, workspace_a, user_ids[3], 'USER')
    workspace_d = str(uuid4())
    # FK grant deferred yêu cầu workspace, membership và grant cùng commit.
    fixture_sql(database, """BEGIN;
        INSERT INTO workspaces(workspace_id,name,created_by_user_id)
            VALUES (:'workspace'::uuid,'Authority control D',:'actor'::uuid);
        INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
            VALUES (:'workspace'::uuid,:'actor'::uuid,'ADMIN',1);
        INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
            VALUES (:'workspace'::uuid,:'actor'::uuid,1);
        COMMIT;""", workspace=workspace_d, actor=user_ids[0])
    return workspace_a, workspace_b, workspace_d


# Đọc trạng thái đã commit bằng role observer, tách khỏi quyền của HTTP provider.
# Input: database — container riêng; scope — UUID A/B/D; user_ids — identity subject và Admin B.
# Output: assertion theo từng nhóm; chỉ trả cờ, không chọn digest hoặc nội dung credential.
def observe_authority(database, scope, user_ids):
    """Đối soát binding, thứ tự consume/thu hồi và delta membership/audit/intent."""
    workspace_a, workspace_b, workspace_d = (str(UUID(value)) for value in scope)
    # UUID D được chuẩn hóa trước khi đưa vào psql stdin. Các UUID khác bind qua helper.
    result = fixture_sql(database, rf"""\set peer {workspace_d}
        SET ROLE tn067_observer;
        BEGIN READ ONLY;
        WITH tickets AS (
            SELECT t.workspace_id, t.user_id, t.session_id, t.grant_generation,
                   t.workspace_authorization_version, t.membership_authorization_version,
                   t.issued_at, t.expires_at, t.consumed_at, t.revoked_at,
                   s.issued_at AS session_start, s.revoked_at AS logout_at
              FROM websocket_tickets t JOIN sessions s USING (session_id, user_id)
             WHERE t.user_id=:'target'::uuid AND s.client_type='ANDROID'
        )
        SELECT (
            (SELECT count(*)=2 FROM tickets)
            AND EXISTS (
                SELECT 1 FROM tickets a JOIN tickets b USING (user_id, session_id)
                JOIN workspaces wa ON wa.workspace_id=a.workspace_id
                JOIN workspaces wb ON wb.workspace_id=b.workspace_id
                WHERE a.workspace_id=:'workspace'::uuid AND b.workspace_id=:'session'::uuid
                  AND a.grant_generation=1 AND b.grant_generation=1
                  AND a.membership_authorization_version=1 AND b.membership_authorization_version=1
                  AND a.workspace_authorization_version=wa.authorization_version
                  AND b.workspace_authorization_version=wb.authorization_version
                  AND a.session_start <= b.issued_at AND b.issued_at <= a.issued_at
                  AND a.issued_at <= b.revoked_at AND b.revoked_at < b.expires_at
                  AND b.consumed_at IS NULL
                  AND b.revoked_at <= a.consumed_at AND a.consumed_at < a.expires_at
                  AND a.consumed_at <= a.logout_at AND a.revoked_at=a.logout_at
                  AND b.revoked_at < b.logout_at)),
            (SELECT count(*)=3 AND count(*) FILTER (WHERE m.current_grant_generation=1
                AND g.revoked_at IS NULL AND (
                    (m.workspace_id IN (:'workspace'::uuid, :'peer'::uuid)
                     AND m.role='ADMIN' AND m.status='ACTIVE'
                     AND m.revision=1 AND m.authorization_version=1)
                    OR (m.workspace_id=:'session'::uuid AND m.role='USER' AND m.status='SUSPENDED'
                        AND m.revision=2 AND m.authorization_version=2)))=3
             FROM memberships m JOIN membership_grants g
               ON (g.workspace_id,g.user_id,g.grant_generation)=
                  (m.workspace_id,m.user_id,m.current_grant_generation)
             WHERE m.user_id=:'target'::uuid),
            (SELECT count(*)=1 AND count(*) FILTER (
                WHERE workspace_id=:'session'::uuid AND actor_user_id=:'actor'::uuid AND outcome='SUCCESS')=1
             FROM audit_events WHERE event_type='MEMBERSHIP_CHANGED' AND resource_id=:'target'),
            (SELECT count(*)=1 AND count(*) FILTER (
                WHERE o.workspace_id=:'session'::uuid AND o.payload->>'workspaceId'=:'session'
                  AND o.payload->>'membershipAuthorizationVersion'='2'
                  AND o.created_at=(SELECT revoked_at FROM tickets WHERE workspace_id=:'session'::uuid))=1
             FROM outbox_events o WHERE o.event_type='MEMBERSHIP_AUTHORITY_CHANGED'
               AND o.payload->>'userId'=:'target');
        COMMIT;""", workspace=workspace_a, session=workspace_b, target=user_ids[0], actor=user_ids[4])
    require(result == 't|t|t|t', 'AUTHORITY_PG_TICKET_MEMBERSHIP_AUDIT_INTENT')


# Bao vòng đời backend, bridge và DB bằng các owner hiện có của Auth Lab.
# Input: binary — Auth Lab build mới từ checkout; run_id — UUID ownership của lượt thử.
# Side effects: mở hai listener loopback, chạy HTTP/WS/SQL thật rồi đóng trước khi report.
def run(binary, run_id):
    """Chạy provider trên PostgreSQL riêng và chỉ thành công khi kiểm xong teardown."""
    custody = {}
    with disposable_database(run_id, custody) as database, ExitStack() as owners:
        password = secrets.token_hex(32)
        launcher.provision(password, run_id)
        provision_oracle(database)
        bridge = launcher.bridge.InspectionServer(('127.0.0.1', 0), launcher.bridge.InspectionHandler)
        bridge.allowed_user, bridge.read_only = launcher.ROLE, False
        owners.callback(ensure_denial_port_closed, bridge.server_address[1])
        owners.callback(close_bridge, bridge)
        threading.Thread(target=bridge.serve_forever, daemon=True).start()
        # Auth Lab chỉ nhận config qua stdin; READY xác nhận bind đúng listener.
        with socket.socket() as allocation:
            allocation.bind(('127.0.0.1', 0))
            port = allocation.getsockname()[1]
        user_ids = [str(uuid4()) for _ in range(5)]
        fixture_password = 'Aa1' + secrets.token_hex(16)
        settings = {
            'databasePort': bridge.server_address[1], 'databasePassword': password,
            'signingKey': list(secrets.token_bytes(32)), 'httpPort': port, 'runId': str(run_id),
            'userIds': user_ids, 'emails': [f'probe-{run_id}-{index}@example.invalid' for index in range(5)],
            'fixturePassword': fixture_password,
        }
        backend = launcher.start_lab(settings, binary_path=binary)
        owners.callback(ensure_denial_port_closed, port)
        owners.callback(launcher.stop_lab, backend)
        scope = seed_scope(database, run_id, user_ids)
        verify_authority(port, run_id, scope[2], fixture_password)
        observe_authority(database, scope, user_ids)


# Xác nhận đúng executable của lượt Cargo hiện tại trước khi dùng cache chung.
def require_built_binary(build_output, binary):
    """Kiểm đường dẫn executable mà Cargo báo cho auth-lab và từ chối file cache đứng riêng.

    Input
    Param: build_output — stdout JSON của lệnh build đã thành công.
    Param: binary — đường dẫn tuyệt đối mà runner sẽ khởi chạy.

    Errors
    Dừng nếu Cargo không xác nhận đúng executable hoặc file không tồn tại.
    """
    artifacts = []
    for line in build_output.splitlines():
        message = json.loads(line)
        if (message.get('reason') == 'compiler-artifact'
                and message['target']['name'] == 'auth-lab'
                and message['executable']):
            artifacts.append(Path(message['executable']).resolve())
    require(artifacts == [binary.resolve()] and binary.is_file(), 'AUTHORITY_BACKEND_ARTIFACT')


# Build đúng checkout vào cache do caller cấu hình trong lúc giữ khóa Cargo/Docker.
# Output: exit 0 sau teardown; lỗi chỉ xuất giai đoạn hoặc mã assertion cố định.
def main():
    """Build Auth Lab offline, chạy kiểm thử và gắn kết quả với UUID của fixture."""
    if sys.argv[1:] != ['--run']:
        print('Usage: run_workspace_authority_test.py --run', file=sys.stderr)
        return 2
    run_id = uuid4()
    stage = 'BUILD'
    try:
        target = Path(os.environ.get('CARGO_TARGET_DIR') or launcher.ROOT / 'backend/target').resolve()
        binary = target / CARGO_TARGET / 'debug/auth-lab.exe'
        # Ghim CLI để CARGO_BUILD_TARGET không thể chuyển build sang đường dẫn khác.
        result = subprocess.run(
            ['cargo', 'build', '--bin', 'auth-lab', '--features', 'http-server', '--locked', '--offline',
             '--jobs', '1', '--target', CARGO_TARGET, '--target-dir', str(target),
             '--message-format', 'json-render-diagnostics'],
            cwd=launcher.ROOT / 'backend', timeout=600, stdout=subprocess.PIPE, encoding='utf-8',
        )
        require(result.returncode == 0, 'AUTHORITY_BACKEND_BUILD')
        require_built_binary(result.stdout, binary)
        stage = 'DISPOSABLE_PROVIDER'
        print(f'TN067 RUN {run_id}', flush=True)
        run(binary, run_id)
    except MemberCheckFailed as error:
        print('FAIL TN067', error)
        return 1
    except Exception:
        # Lỗi psql/runtime có thể chứa dữ liệu fixture; chỉ để lộ tên giai đoạn.
        print('FAIL TN067', stage)
        return 1
    print('PASS TN067 HTTP_CURSOR_CURRENT_AUTHORITY WS_TICKET_REVOCATION PG_ORACLE CLEANUP')
    return 0


if __name__ == '__main__':
    sys.exit(main())
