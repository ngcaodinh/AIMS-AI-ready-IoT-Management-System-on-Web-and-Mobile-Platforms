"""Chạy luồng Command qua HTTP thường và broker native trên PostgreSQL disposable."""

from datetime import datetime, timedelta, timezone
import csv
import json
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, Request, build_opener
from uuid import UUID, uuid4

from run_integrated_lab import DATABASE, ROOT, _LoopbackRedirectBlocker, verify_batch_one_projection

sys.path.insert(0, str(ROOT / 'ops/messaging'))
import run_ingress_journal_fixture as native


class CommandSimulator:
    """Một device Boolean do fixture sở hữu; mọi writer PostgreSQL chạy dưới login riêng."""

    model = 'G1_TEST_MODEL'
    slot = 'command-lab'
    issuer = 'iot_command_lab_issuer'
    claimant = 'iot_command_lab_claim'
    publisher = 'iot_command_lab_publisher'
    ingress_roles = ('iot_ingress_control_fixture', 'command_producer', 'command_consumer')

    def __init__(self, database, iid_file, port, password, database_password):
        """Nhận DB disposable đang chạy, ID image, port API loopback và password fixture trong RAM."""
        self.database = database
        self.iid_file = Path(iid_file)
        self.url = f'http://127.0.0.1:{port}'
        self.password = password
        self.database_password = database_password
        self.client = build_opener(ProxyHandler({}), _LoopbackRedirectBlocker())
        self.headers = {}
        self.hba_path = database.DATA_DIRECTORY + '/pg_hba.conf'
        # Hai login worker chỉ có Unix socket trong container; app bridge vẫn yêu cầu SCRAM.
        self.local_hba = (
            f'local {DATABASE} iot_repository_probe scram-sha-256\n'
            f'local {DATABASE} {self.issuer},{self.claimant},command_consumer trust\n'
            f'local all {database.ADMIN} trust\nlocal all all reject\n'
        )

    def sql(self, text, stage):
        """Chạy SQL owner nội bộ, chỉ báo nhãn stage và SQLSTATE khi lỗi."""
        result = self.database.sql(
            text, role=self.database.ADMIN, database=DATABASE, check=False,
        )
        if result.returncode:
            raise RuntimeError(stage)
        return result.stdout.strip()

    def install_authority(self):
        """Cài lại các routine sở hữu từ fixture hiện tại, giữ writer thô ngoài app role."""
        roles = (self.issuer, self.claimant, self.publisher, *self.ingress_roles)
        self.sql('CREATE ROLE iot_command_lab_owner NOLOGIN NOINHERIT;\n' + '\n'.join(
            f'CREATE ROLE {role} LOGIN NOINHERIT;' for role in roles
        ) + '\nCREATE ROLE iot_command_lab_ack NOLOGIN NOINHERIT;'
            f'\nGRANT CONNECT ON DATABASE {DATABASE} TO {",".join(roles)};\n'
            f'GRANT USAGE ON SCHEMA public TO {",".join(self.ingress_roles)};',
            'COMMAND_SIMULATOR_ROLE_SETUP')
        fixtures = ROOT / 'backend/tests/database'
        for name in ('command_dispatch_authority_fixture.sql', 'command_http_clock_fixture.sql',
                     'command_mqtt_egress_fixture.sql', 'command_result_authority_fixture.sql',
                     'command_timeout_fixture.sql', 'command_manual_ack_fixture.sql',
                     'command_result_projection_fixture.sql', 'command_http_ack_fixture.sql'):
            self.sql((fixtures / name).read_text(encoding='utf-8'), name)
        self.sql("""
            GRANT EXECUTE ON FUNCTION public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint),
                public.stage_ingress_presence_v1(text,bigint,uuid,bigint) TO command_consumer;
        """, 'COMMAND_SIMULATOR_CONSUMER_SETUP')

    def role_sql(self, role, text):
        """Mở kết nối Unix thực với login worker, giới hạn SQL nội bộ và không trả dữ liệu secret."""
        if role not in (self.issuer, self.claimant, self.ingress_roles[2]):
            raise ValueError('COMMAND_SIMULATOR_ROLE')
        result = subprocess.run([
            'docker', 'exec', '-i', '--user', 'postgres', self.database.CONTAINER,
            'psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose',
            '-h', '/tmp', '-U', role, '-d', DATABASE,
        ], input=text.encode(), capture_output=True, timeout=10)
        if result.returncode:
            match = re.search(rb'ERROR:\s+([A-Z0-9]{5}):', result.stderr)
            code = match[1].decode('ascii') if match else 'UNKNOWN'
            raise RuntimeError(f'COMMAND_SIMULATOR_{role}_SQLSTATE_{code}')
        return result.stdout.decode().strip()

    def request(self, path, expected, body=None, headers=None, method=None):
        """Gọi HTTP loopback qua session bình thường và chỉ ghi status/mã lỗi khi thất bại."""
        payload = json.dumps(body).encode() if body is not None else None
        request = Request(self.url + path, data=payload, headers={
            **self.headers, 'Content-Type': 'application/json', **(headers or {}),
        }, method=method)
        try:
            result = self.client.open(request, timeout=8)
        except HTTPError as error:
            result = error
        with result:
            value = json.load(result)
            if result.code != expected:
                raise RuntimeError(f"COMMAND_SIMULATOR_HTTP_{result.code}:"
                                   f"{value.get('error', {}).get('code', 'UNEXPECTED')}")
            if path.endswith('/presence') and result.headers.get('Cache-Control') != 'private, no-store':
                raise RuntimeError('COMMAND_SIMULATOR_PRESENCE_CACHE')
            return value

    def run(self, fixture):
        """Đăng nhập và đăng ký bằng HTTP rồi chạy TLS trên pin template đã lưu của lượt này."""
        login = self.request('/api/v1/auth/login', 200, {
            'email': fixture['adminEmail'], 'password': self.password, 'clientType': 'ANDROID',
        })
        self.workspace = str(UUID(fixture['workspaceId']))
        self.other_workspace = str(UUID(fixture['userWorkspaceId']))
        self.headers = {
            'Authorization': 'Bearer ' + login['token'], 'X-Workspace-Id': self.workspace,
        }
        template = self.request('/api/v1/templates', 201, {
            'name': 'Batch 1 simulator schema', 'model': self.model,
            'streams': [
                {'key': 'fan', 'type': 'BOOLEAN', 'channelKind': 'STATE', 'direction': 'READ_WRITE'},
                {'key': 'temperature', 'type': 'NUMBER', 'channelKind': 'TELEMETRY',
                 'direction': 'READ', 'unit': 'C', 'min': -20, 'max': 100},
            ],
            'commands': [{'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': False}],
        })
        template_id = UUID(template['id'])
        publication = self.request(f'/api/v1/templates/{template_id}/publish', 200, headers={
            'If-Match': f'"{int(template["revision"])}"',
        }, method='POST')
        version = str(UUID(publication['version']['id']))
        registered = self.request('/api/v1/devices', 201, {
            'serial': 'SIM-TN-' + uuid4().hex[:16], 'name': 'Batch 1 TLS simulator',
            'model': self.model, 'templateVersionId': version, 'ownerId': login['me']['id'],
        })
        self.device = str(UUID(registered['id']))
        self.credential, self.boot = str(uuid4()), str(uuid4())
        self.alias = secrets.token_hex(11)
        self.sql(f"""
            INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,
                credential_identifier,verifier_digest,credential_state)
            VALUES ('{self.workspace}','{self.device}',1,'{self.credential}',
                    decode(repeat('02',32),'hex'),'PROVISIONING');
        """, 'COMMAND_SIMULATOR_CREDENTIAL_INTENT')
        snapshot = self.request(f'/api/v1/devices/{self.device}/presence', 200)
        if (snapshot['lifecycle'], snapshot['clockStatus'], snapshot['presenceVersion']) != (
            'REGISTERED', None, 0,
        ):
            raise RuntimeError('COMMAND_SIMULATOR_REGISTERED_STATE')
        self.request(f'/api/v1/devices/{self.device}/presence', 404, headers={
            'X-Workspace-Id': str(UUID(fixture['userWorkspaceId'])),
        })
        self.sql(f"""
            INSERT INTO command_lab.profile(workspace_id,device_id,broker_slot,issuer_login,
                claimant_login,issuer_id,max_age_ms,max_uncertainty_ms,publisher_login)
            VALUES ('{self.workspace}','{self.device}','{self.slot}','{self.issuer}',
                    '{self.claimant}','{uuid4()}',4500,100,'{self.publisher}');
        """, 'COMMAND_SIMULATOR_BIND_PROFILE')
        native.native_smoke(
            self.database.CONTAINER, self.workspace, self.device, self.credential, self.boot,
            version, self.alias, str(uuid4()), str(uuid4()),
            self.iid_file, False, False, None, command=True, integrated=self,
        )
        self.verify_dashboard(fixture['userWorkspaceId'])
        self.verify_history_and_csv(fixture['userWorkspaceId'])

    def verify_dashboard(self, other_workspace):
        """Kiểm CAS và binding qua HTTP bình thường trên cùng device đã chạy Command."""
        created = self.request('/api/v1/dashboards', 201, {
            'name': 'Batch 1 simulator dashboard', 'schemaVersion': 1, 'widgets': [],
        })
        path = f"/api/v1/dashboards/{UUID(created['id'])}"
        examples = json.loads((ROOT / 'contracts/fixtures/api/dashboard.v1.json').read_text(encoding='utf-8'))
        widgets = next(example['payload']['widgets'] for example in examples['examples']
                       if example['name'] == 'six-widgets-sparse-mobile-order')
        for widget in widgets:
            widget['binding']['deviceId'] = self.device
        candidate = {'widgets': widgets}
        patched = self.request(path, 200, candidate, {'If-Match': '"1"'}, method='PATCH')
        if patched['revision'] != 2 or patched['widgets'] != widgets:
            raise RuntimeError('COMMAND_SIMULATOR_DASHBOARD_REVISION')
        stale = self.request(path, 412, candidate, {'If-Match': '"1"'}, method='PATCH')
        if stale.get('error', {}).get('code') != 'VERSION_CONFLICT':
            raise RuntimeError('COMMAND_SIMULATOR_DASHBOARD_STALE_REVISION')
        switch = next(widget for widget in widgets if widget['type'] == 'SWITCH')
        for binding in ({'deviceId': str(uuid4()), 'stream': 'fan'},
                        {'deviceId': self.device, 'stream': 'temperature'}):
            forged = {**switch, 'binding': binding}
            invalid = [widget if widget is not switch else forged for widget in widgets]
            self.request(path, 422, {'widgets': invalid}, {'If-Match': '"2"'}, method='PATCH')
        if self.request(path, 200) != patched:
            raise RuntimeError('COMMAND_SIMULATOR_DASHBOARD_REJECTED_WRITE')
        self.request(path, 404, headers={'X-Workspace-Id': str(UUID(other_workspace))})
        print('COMMAND_SIMULATOR_DASHBOARD_CAS_AND_BINDING_PASS', flush=True)

    def verify_history_and_csv(self, other_workspace):
        """Kiểm history, CSV và scope cùng dataset; receipt native có phép kiểm riêng."""
        # Tạo hai phút có dữ liệu và một phút trống bằng SQL owner chỉ trong DB fixture.
        start = datetime.now(timezone.utc).replace(second=0, microsecond=0) - timedelta(minutes=4)
        rows = []
        for index, (value, quality) in enumerate((('0', 'SERVER_TIME'), ('NULL', 'NULL')), 1):
            instant = (start + timedelta(minutes=index - 1, seconds=10)).isoformat()
            message, envelope = uuid4(), uuid4()
            rows.append(f"""
                INSERT INTO public.telemetry_receipts(workspace_id,device_id,boot_id,message_id,
                    source_sequence,payload_digest,first_received_at,ingestion_sequence)
                VALUES ('{self.workspace}','{self.device}','{self.boot}','{message}',
                    {index},sha256(convert_to('{message}','UTF8')),'{instant}',{index});
                INSERT INTO public.telemetry_envelopes(workspace_id,envelope_id,device_id,boot_id,message_id,
                    received_at,effective_at,time_basis,ingestion_sequence,point_count)
                VALUES ('{self.workspace}','{envelope}','{self.device}','{self.boot}','{message}',
                    '{instant}','{instant}','SERVER',{index},1);
                INSERT INTO public.telemetry_points(workspace_id,envelope_id,point_index,device_id,stream_key,
                    event_at,quality,value_type,numeric_value)
                VALUES ('{self.workspace}','{envelope}',0,'{self.device}','temperature',
                    '{instant}','{quality}','NUMBER',{value});
            """)
        self.sql('BEGIN;\n' + '\n'.join(rows) + f"""
            UPDATE public.device_runtime SET ingestion_sequence=2
            WHERE (workspace_id,device_id)=('{self.workspace}','{self.device}');
            COMMIT;
        """, 'BATCH_ONE_HISTORY_DATASET')
        path = f'/api/v1/devices/{self.device}/telemetry'
        scope = {'from': start.isoformat().replace('+00:00', 'Z'),
                 'to': (start + timedelta(minutes=3)).isoformat().replace('+00:00', 'Z'),
                 'stream': 'temperature'}
        query = urlencode(scope)
        raw = self.request(f'{path}?{query}&limit=1', 200)
        cursor = urlencode({'cursor': raw['nextCursor']})
        next_page = self.request(f'{path}?{query}&limit=1&{cursor}', 200)
        buckets = self.request(f'{path}?{query}&resolution=MINUTE', 200)['items']
        if (raw['items'][0]['value'], next_page['items'][0]['value'],
            next_page['items'][0]['quality'], buckets[2]['gap']) != (0, None, 'NULL', True):
            raise RuntimeError('BATCH_ONE_HISTORY_ZERO_NULL_GAP')
        self.request(f'{path}?{query}&limit=1&{cursor}', 404, headers={
            'X-Workspace-Id': str(UUID(other_workspace)),
        })
        with self.client.open(Request(f'{self.url}{path}/export?{query}', headers=self.headers),
                              timeout=8) as response:
            body = response.read()
            csv_rows = list(csv.DictReader(body.decode('utf-8-sig').splitlines()))
            if (response.headers.get('Cache-Control') != 'private, no-store'
                or response.headers.get('X-Export-Row-Count') != '2'
                or not body.startswith(b'\xef\xbb\xbf')
                or [row['value'] for row in csv_rows] != ['0', '']):
                raise RuntimeError('BATCH_ONE_HISTORY_AUDITED_CSV')
        self.request(f'{path}/export?{query}', 404, headers={
            'X-Workspace-Id': str(UUID(other_workspace)),
        })
        print('BATCH_ONE_HTTP_HISTORY_RAW_BUCKETS_CSV_SCOPE_PASS', flush=True)

    def activate_binding(self):
        """Hoàn tất credential synthetic chỉ sau khi native runner đã xác nhận DynSec thực."""
        result = self.sql(f"""
            WITH activated AS (
                UPDATE public.device_credentials SET credential_state='ACTIVE'
                WHERE (workspace_id,device_id,credential_generation)=('{self.workspace}','{self.device}',1)
                  AND credential_state='PROVISIONING' AND credential_identifier='{self.credential}'
                RETURNING workspace_id,device_id
            )
            UPDATE public.devices d SET lifecycle_status='ACTIVE' FROM activated a
            WHERE (d.workspace_id,d.device_id)=(a.workspace_id,a.device_id)
              AND d.lifecycle_status='REGISTERED' RETURNING true;
        """, 'COMMAND_SIMULATOR_ACTIVATE_CREDENTIAL')
        if result != 't':
            raise RuntimeError('COMMAND_SIMULATOR_CREDENTIAL_NOT_ACTIVATED')

    def verify_wire(self, broker, password, hello, incarnation):
        """Dùng HELLO, issuer, HTTP và final claim để theo dõi đúng một Command đến terminal."""
        proc = self.connect(broker, password, hello, 1)
        try:
            assert proc.stdin is not None
            prefix = f"'{self.slot}',1,'{incarnation}'"
            connection = self.admit_connection(prefix, 1)
            self.observe_clock(connection)
            presence = self.request(f'/api/v1/devices/{self.device}/presence', 200)
            if (presence['lifecycle'], presence['connectivity'], presence['clockStatus']) != (
                'ACTIVE', 'ONLINE', 'SYNCED',
            ):
                raise RuntimeError('COMMAND_SIMULATOR_CLOCK_MISSING')
            target = f'/api/v1/devices/{self.device}/commands'
            body = {'type': 'SET_VALUE', 'params': {'key': 'fan', 'value': True}}
            headers = {'Idempotency-Key': 'batch-one-tls-' + uuid4().hex}
            accepted = self.request(target, 202, body, headers)
            command = str(UUID(accepted['id']))
            event, attempt = self.dispatch(broker, command)
            line = self.read_command(proc)
            if (line['commandId'], line['type'], line['params']) != (command, body['type'], body['params']):
                raise RuntimeError('COMMAND_SIMULATOR_COMMAND_MISMATCH')
            # Chỉ trả kết quả Boolean synthetic cho đúng command vừa nhận qua TLS.
            result = {'commandId': command, 'state': 'SUCCEEDED', 'resultCode': 'APPLIED',
                      'reported': {'fan': True},
                      'appliedAt': datetime.now(timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z')}
            proc.stdin.write((json.dumps(result) + '\n').encode())
            proc.stdin.flush()
            if proc.stdout.readline().strip() != b'FIXTURE_RESULT_PUBACK':
                raise RuntimeError('COMMAND_SIMULATOR_RESULT_PUBACK_MISSING')
            if self.role_sql(self.ingress_roles[2],
                             "SELECT command_lab.accept_result(4)->>'decision';") != 'ADMITTED':
                raise RuntimeError('COMMAND_SIMULATOR_RESULT_DENIED')
            proc.stdin.write(b'SETTLED\n')
            proc.stdin.flush()
            proc.wait(timeout=6)
            if proc.returncode != 0:
                raise RuntimeError('COMMAND_SIMULATOR_CLIENT_DID_NOT_SETTLE')
            if self.role_sql(self.claimant, f"SELECT attempt FROM command_lab.claim_final('{event}');"):
                raise RuntimeError('COMMAND_SIMULATOR_DUPLICATE_FINAL_CLAIM')
            if self.request(target, 202, body, headers) != accepted:
                raise RuntimeError('COMMAND_SIMULATOR_REPLAY_MISMATCH')
            terminal = self.request(f'/api/v1/commands/{command}', 200)
            if (terminal['id'], terminal['state'], terminal['outcome'], terminal['resultCode'],
                terminal['reported'], terminal['provenance']) != (
                command, 'SUCCEEDED', 'SUCCEEDED', 'APPLIED', {'fan': True}, 'DEVICE_RESULT',
            ):
                raise RuntimeError('COMMAND_SIMULATOR_TERMINAL_GET_MISMATCH')
            if self.request(target + '/lookup', 200, headers=headers) != terminal:
                raise RuntimeError('COMMAND_SIMULATOR_LOOKUP_MISMATCH')
            self.request(target + '/lookup', 404, headers={'Idempotency-Key': 'missing-command-intent'})
            projection_event = str(UUID(self.sql(f"""
                SELECT outbox_event_id FROM public.outbox_events
                WHERE workspace_id='{self.workspace}' AND event_type='command.updated'
                  AND event_key='command.updated:{command}:{int(terminal['revision'])}';
            """, 'COMMAND_SIMULATOR_RESULT_EVENT')))
            verify_batch_one_projection(self.database, self.database_password, (
                self.workspace, projection_event, command, self.device,
            ))
            self.verify_replacement(broker, password, hello, prefix, connection, target, body)
            print('COMMAND_SIMULATOR_HTTP_TLS_FINAL_CLAIM_TERMINAL_PROJECTION_PASS', flush=True)
        finally:
            self.stop_client(proc)

    def connect(self, broker, password, hello, heartbeat_sequence):
        """Tạo client TLS mới, gửi HELLO và heartbeat của boot hiện tại qua cùng kết nối."""
        process = subprocess.Popen(
            ['docker', 'exec', '-i', broker, 'ingress_receipt_client_fixture',
             self.credential, self.alias, self.device, '--command-result'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            heartbeat = {'bootId': self.boot, 'clockStatus': 'UNSYNCED', 'seq': heartbeat_sequence}
            process.stdin.write(('\n'.join((password, json.dumps(hello), json.dumps(heartbeat))) + '\n').encode())
            process.stdin.flush()
            return process
        except BaseException:
            self.stop_client(process)
            raise

    def admit_connection(self, prefix, open_sequence):
        """Consume OPEN, HELLO và heartbeat theo prefix sau journal commit."""
        for _ in range(25):
            connection = self.sql(f"""
                SELECT record->'binding'->>'connectionId' FROM public.ingress_journal
                WHERE broker_slot='{self.slot}' AND sequence={open_sequence + 2}
                  AND record->>'topic'='iot/v1/devices/{self.device}/heartbeat';
            """, 'COMMAND_SIMULATOR_HEARTBEAT')
            if connection:
                break
            time.sleep(.05)
        else:
            raise RuntimeError('COMMAND_SIMULATOR_HEARTBEAT_MISSING')
        admission = self.role_sql(self.ingress_roles[2], f"""
            SELECT public.settle_ingress_lifecycle_v1({prefix},{open_sequence})->>'decision';
            SELECT public.stage_ingress_presence_v1({prefix},{open_sequence + 1})->>'decision';
            SELECT public.stage_ingress_presence_v1({prefix},{open_sequence + 2})->>'decision';
        """)
        if admission.splitlines() != ['ADMITTED', 'ADMITTED', 'ADMITTED']:
            raise RuntimeError('COMMAND_SIMULATOR_PRESENCE_NOT_ADMITTED')
        return str(UUID(connection))

    def observe_clock(self, connection):
        """Ghi clock từ login issuer riêng cho boot và connection vừa được consumer xác nhận."""
        stamp = time.monotonic_ns() // 1_000_000
        if self.role_sql(self.issuer, f"""
            SELECT command_lab.observe('{self.boot}','{connection}',
                floor(extract(epoch FROM clock_timestamp())*1000)::bigint,{stamp},75);
        """) != 't':
            raise RuntimeError('COMMAND_SIMULATOR_ISSUER_DENIED')

    def verify_replacement(self, broker, password, hello, prefix, previous, target, body):
        """Chứng minh clock cũ không dùng được trên connection mới và không tạo lệnh bị từ chối."""
        # Gia hạn lease của broker fixture đang sống; giữ thứ tự CLOSE trước OPEN thay thế.
        self.sql(f"UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '12 seconds' "
                 f"WHERE broker_slot='{self.slot}';", 'COMMAND_SIMULATOR_RENEW_SLOT')
        if self.role_sql(self.ingress_roles[2],
                         f"SELECT public.settle_ingress_lifecycle_v1({prefix},5)->>'decision';") != 'ADMITTED':
            raise RuntimeError('COMMAND_SIMULATOR_CLOSE_NOT_ADMITTED')
        replacement = self.connect(broker, password, hello, 2)
        try:
            connection = self.admit_connection(prefix, 6)
            path = f'/api/v1/devices/{self.device}/presence'
            snapshot = self.request(path, 200)
            if connection == previous or snapshot['clockStatus'] is not None:
                raise RuntimeError('COMMAND_SIMULATOR_STALE_CONNECTION_CLOCK')
            rejected = self.request(target, 409, body, {'Idempotency-Key': 'replacement-clock-unsynced'})
            if rejected.get('error', {}).get('code') != 'CLOCK_UNSYNCED':
                raise RuntimeError('COMMAND_SIMULATOR_CLOCK_DENIAL')
            self.observe_clock(connection)
            restored = self.request(path, 200)
            if restored['clockStatus'] != 'SYNCED' or restored['presenceVersion'] != snapshot['presenceVersion']:
                raise RuntimeError('COMMAND_SIMULATOR_CLOCK_NOT_RESTORED')
            # Chờ vượt max_age 4500 ms của issuer, trong khi lifecycle/lease vẫn còn hiệu lực.
            time.sleep(4.6)
            expired = self.request(path, 200)
            if expired['clockStatus'] is not None or expired['presenceVersion'] != restored['presenceVersion']:
                raise RuntimeError('COMMAND_SIMULATOR_CLOCK_EXPIRY')
            expired_post = self.request(target, 409, body, {'Idempotency-Key': 'expired-clock-evidence'})
            if expired_post.get('error', {}).get('code') != 'CLOCK_UNSYNCED':
                raise RuntimeError('COMMAND_SIMULATOR_EXPIRED_CLOCK_DENIAL')
            count = self.sql(f"""
                SELECT count(*) FROM public.commands
                WHERE (workspace_id,device_id)=('{self.workspace}','{self.device}');
            """, 'COMMAND_SIMULATOR_NO_UNQUALIFIED_WRITES')
            if count != '1':
                raise RuntimeError('COMMAND_SIMULATOR_UNQUALIFIED_WRITE')
            self.verify_unknown_ack(broker, replacement, target, connection)
        finally:
            self.stop_client(replacement)

    def dispatch(self, broker, command):
        """Claim đúng outbox của Command rồi bàn giao duy nhất attempt UUID cho native publisher."""
        event = str(UUID(self.sql(f"""
            SELECT outbox_event_id FROM public.outbox_events
            WHERE workspace_id='{self.workspace}' AND event_key='COMMAND_DISPATCH_REQUESTED:{command}';
        """, 'COMMAND_SIMULATOR_DISPATCH_EVENT')))
        attempt = str(UUID(self.role_sql(
            self.claimant, f"SELECT attempt FROM command_lab.claim_final('{event}');",
        )))
        native.run(['docker', 'exec', '-i', broker, '/bin/sh', '-c',
                    'umask 077; cat >/run/ingress/command-attempt.next && '
                    'mv /run/ingress/command-attempt.next /run/ingress/command-attempt'],
                   (attempt + '\n').encode(), 'COMMAND_SIMULATOR_EGRESS_FRAME')
        return event, attempt

    def verify_unknown_ack(self, broker, process, target, connection):
        """Bỏ result của Command thứ hai, để timeout thật rồi ACK qua HTTP với replay và denial."""
        self.observe_clock(connection)
        pending = self.request(target, 202, {
            'type': 'SET_VALUE', 'params': {'key': 'fan', 'value': False},
        }, {'Idempotency-Key': 'command-for-unknown-ack'})
        command = str(UUID(pending['id']))
        _, attempt = self.dispatch(broker, command)
        if self.read_command(process)['commandId'] != command:
            raise RuntimeError('COMMAND_SIMULATOR_UNKNOWN_EGRESS_MISMATCH')
        # Đóng stdin khi simulator đang chờ payload result; MQTT không phát result giả để timeout.
        process.stdin.close()
        process.stdin = None
        process.wait(timeout=6)
        expires_at = datetime.fromisoformat(pending['expiresAt'])
        time.sleep(max(0, (expires_at - datetime.now(timezone.utc)).total_seconds()) + .15)
        revision = int(self.role_sql(self.claimant, f"SELECT command_lab.timeout_attempt('{attempt}');"))
        get_path = f'/api/v1/commands/{command}'
        path = get_path + '/acknowledge-unknown'
        body = {'reason': 'Simulator result was intentionally dropped', 'observedValue': False}
        key = 'unknown-ack-' + uuid4().hex
        headers = {'If-Match': f'"{revision}"', 'Idempotency-Key': key}
        before = self.request(get_path, 200)
        if (before['outcome'], before['resolutionStatus']) != ('UNKNOWN', 'UNRESOLVED'):
            raise RuntimeError('COMMAND_SIMULATOR_TIMEOUT_NOT_UNKNOWN')
        self.request(path, 404, body, {**headers, 'X-Workspace-Id': self.other_workspace})
        self.request(path, 401, body, {**headers, 'Authorization': ''})
        conflict = self.request(path, 412, body, {**headers, 'If-Match': '"1"'})
        if conflict['error']['code'] != 'VERSION_CONFLICT' or conflict['error']['details']['currentRevision'] != revision:
            raise RuntimeError('COMMAND_SIMULATOR_ACK_CAS')
        ack = self.request(path, 200, body, headers)
        if (ack['id'], ack['state'], ack['outcome'], ack['revision'], ack['resolutionStatus'],
            ack['manualObservation']['value'], ack['reported']) != (
            command, 'TIMED_OUT', 'UNKNOWN', revision + 1, 'ACKNOWLEDGED_UNKNOWN', False, None,
        ):
            raise RuntimeError('COMMAND_SIMULATOR_ACK_DTO')
        if self.request(path, 200, body, headers) != ack:
            raise RuntimeError('COMMAND_SIMULATOR_ACK_REPLAY')
        changed = self.request(path, 409, {**body, 'reason': 'Different intent'}, headers)
        if changed['error']['code'] != 'IDEMPOTENCY_CONFLICT':
            raise RuntimeError('COMMAND_SIMULATOR_ACK_CHANGED_INTENT')
        if self.request(get_path, 200) != ack:
            raise RuntimeError('COMMAND_SIMULATOR_ACK_CURRENT_GET')
        effects = self.sql(f"""
            SELECT
                (SELECT count(*) FROM public.audit_events
                    WHERE workspace_id='{self.workspace}' AND resource_id='{command}'
                      AND event_type='COMMAND_UNKNOWN_ACKNOWLEDGED')=1
                AND (SELECT count(*) FROM public.workspace_idempotency_records
                    WHERE workspace_id='{self.workspace}' AND command_id='{command}'
                      AND route_key='POST {path}')=1
                AND (SELECT last_reported_value='true'::jsonb FROM public.actuator_states
                    WHERE workspace_id='{self.workspace}' AND device_id='{self.device}'
                      AND stream_key='fan');
        """, 'COMMAND_SIMULATOR_ACK_EFFECTS')
        if effects != 't':
            raise RuntimeError('COMMAND_SIMULATOR_ACK_DUPLICATED_OR_MUTATED_REPORTED_STATE')
        print('COMMAND_SIMULATOR_HTTP_UNKNOWN_ACK_REPLAY_DENIAL_PASS', flush=True)

    @staticmethod
    def stop_client(process):
        """Dừng đúng Docker exec của simulator; container cleanup thuộc native runner."""
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=5)

    @staticmethod
    def read_command(proc):
        """Lấy đúng bản tin Command có marker của native simulator trong thời hạn tiến trình."""
        assert proc.stdout is not None
        for line in proc.stdout:
            if line.startswith(b'FIXTURE_COMMAND '):
                return json.loads(line.removeprefix(b'FIXTURE_COMMAND '))
        raise RuntimeError('COMMAND_SIMULATOR_EGRESS_MISSING')
