"""Kiểm broker TLS và appender v1 bằng PostgreSQL disposable và chứng thư tổng hợp."""

import hashlib
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import struct
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
import uuid

root = Path(__file__).resolve().parents[2]
image = 'postgres@sha256:858bb5e98eed02eb8cafbcdc007f9a65d1b613972028944a8ec2133ccaf80d27'
container = 'ao-batch1-472-' + uuid.uuid4().hex[:12]
db = 'iot_platform_lab'
session_label = 'ao.session=' + (os.getenv('AO_SESSION_ID') or 'ingress-journal-local')

# Param: args, data, stage — lệnh fixture và chẩn đoán giới hạn; không log bí mật.
def run(args, data=None, stage='fixture', **kwargs):
    result = subprocess.run(args, input=data, capture_output=True, timeout=90, **kwargs)
    if result.returncode:
        # Filter out SQL statements, literals and credentials.
        codes = [line for line in result.stderr.decode(errors='replace').splitlines() if 'ERROR:' in line and ('constraint' in line or 'permission denied for' in line)]
        if stage == 'ready telemetry acceptance': print(result.stderr.decode(errors='replace'))
        raise RuntimeError(f'{stage} failed (exit {result.returncode}) ' + str(codes[:1]))
    return result.stdout.decode().strip()

# Param: text, stage, database — SQL owner chỉ chạy trong database disposable.
def sql(text, stage, database=db):
    return run(['docker','exec','-i','--user','postgres',container,'psql','-XqAt','-v','ON_ERROR_STOP=1','-U','postgres','-d',database],text.encode(), stage)

# Param: text — mã hóa length prefix của template fixture để xác minh pin thật.
def length(text):
    return f'{len(text)}:{text}'.encode()

# Tính digest template synthetic gồm hai stream theo canonical bytes hiện hành.
def digest(command=False):
    bounds = b'\x00\x01' + struct.pack('>d',-20.0) + b'\x01' + struct.pack('>d',100.0)
    tail = bounds + b'\x00' + length('0') + b'\x00'
    streams = [('pressure','Pressure'),('temperature','Temperature')]
    fan = b''.join(map(length,['fan','Fan','STATE','READ_WRITE','BOOLEAN'])) + b'\0'*4 + length('0') + b'\x01\x01\0'
    return hashlib.sha256(b'TEMPLATE_SNAPSHOT_V1:' + b''.join(map(length,['Fixture Sensor','ESP32','3' if command else '2']))
        + (fan if command else b'')
        + b''.join(b''.join(map(length,[key,name,'TELEMETRY','READ','NUMBER'])) + tail for key,name in streams)).hexdigest()

# Tạo DB riêng, áp bundle canonical, seed registry và luôn dọn container sở hữu.
def main(iid_file, reject_append, lose_commit, stored, command=False):
    secret_env = os.environ.copy()
    secret_env['POSTGRES_PASSWORD'] = secrets.token_hex(32)
    child = run(['docker','run','--detach','--name',container,'--pull','never',
          '--label',session_label,*(['--publish','127.0.0.1::5432'] if stored else []),
          '--env','POSTGRES_PASSWORD','--env','POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256',
          '--tmpfs','/var/lib/postgresql/data','--tmpfs','/var/run/postgresql',image],stage='owned postgres',env=secret_env)
    try:
        for attempt in range(45):
            status=subprocess.run(['docker','exec',child,'pg_isready','-h','127.0.0.1','-U','postgres'],capture_output=True,timeout=5)
            if status.returncode == 0: break
            time.sleep(1)
        else: raise RuntimeError('Owned postgres did not start')
        sql(f"CREATE ROLE iot_ingress_consumer_fixture LOGIN NOINHERIT; CREATE ROLE iot_ingress_producer_fixture LOGIN NOINHERIT; CREATE ROLE iot_ingress_control_fixture LOGIN NOINHERIT;",'fixture roles','postgres')
        if stored:
            sql("CREATE ROLE fixture_receipt_publisher LOGIN NOINHERIT;",'stored publisher login','postgres')
        if command:
            sql("""
                CREATE ROLE iot_command_lab_owner NOLOGIN NOINHERIT;
                CREATE ROLE iot_command_lab_issuer LOGIN NOINHERIT;
                CREATE ROLE iot_command_lab_claim LOGIN NOINHERIT;
                CREATE ROLE iot_command_lab_publisher LOGIN NOINHERIT;
            """, 'owned command roles', 'postgres')
        sql(f"CREATE ROLE iot_migrator NOLOGIN; CREATE ROLE iot_runtime LOGIN NOINHERIT; CREATE DATABASE {db} OWNER iot_migrator;",'bootstrap','postgres')
        migrations=root/'backend/migrations'
        sql((migrations/'lab/template_guard_role.sql').read_text(encoding='utf-8'),'template guard')
        sql((migrations/'lab/rule_projection_owner.sql').read_text(encoding='utf-8'),'rule projection owner')
        sql('SET ROLE iot_migrator;\n'+(migrations/'platform.sql').read_text(encoding='utf-8'),'platform bundle')
        assert sql(
            "SELECT count(*) FROM migration_control.applied_migrations WHERE version IN "
            "('platform-0032-authenticated-ingress','platform-0033-ingress-connection-lifecycle',"
            "'platform-0034-ingress-presence-activity');",
            'required ingress migrations',
        ) == '3'
        user, workspace, template, version, device, boot = [str(uuid.uuid4()) for _ in range(6)]
        credential=str(uuid.uuid4())
        command_stream = f"""
INSERT INTO public.datastream_definitions
    (workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind)
VALUES ('{workspace}','{version}','fan','Fan','BOOLEAN','READ_WRITE','STATE');
INSERT INTO public.datastream_capabilities
    (workspace_id,template_version_id,stream_key,command_type,safe_value)
VALUES ('{workspace}','{version}','fan','SET_VALUE','false'::jsonb);
""" if command else ''
        sql(f"""
BEGIN;
SET LOCAL ROLE iot_migrator;
INSERT INTO users(user_id,email_normalized,password_hash,account_status,activated_at,activation_provenance)
VALUES ('{user}','batch-fixture@example.invalid','fixture-disabled','ACTIVE',now(),'BATCH_FIXTURE');
INSERT INTO workspaces(workspace_id,name,created_by_user_id) VALUES ('{workspace}','Batch Fixture','{user}');
INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation) VALUES ('{workspace}','{user}','ADMIN',1);
INSERT INTO membership_grants(workspace_id,user_id,grant_generation) VALUES ('{workspace}','{user}',1);
INSERT INTO templates(workspace_id,template_id,name,model,created_by_user_id)
VALUES ('{workspace}','{template}','Fixture Sensor','ESP32','{user}');
INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
VALUES ('{workspace}','{version}','{template}',1,'Fixture Sensor','ESP32','{user}',decode('{digest(command)}','hex'));
INSERT INTO datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,min_value,max_value)
VALUES ('{workspace}','{version}','temperature','Temperature','NUMBER','READ','TELEMETRY',-20,100), ('{workspace}','{version}','pressure','Pressure','NUMBER','READ','TELEMETRY',-20,100);
{command_stream}
INSERT INTO devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,lifecycle_status)
VALUES ('{device}','{workspace}','BATCH-FIXTURE','{version}','{user}','Batch Sensor','ESP32','ACTIVE');

INSERT INTO device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES ('{workspace}','{device}',1,'{credential}',decode(repeat('02',32),'hex'),'ACTIVE');
INSERT INTO device_boot_sessions(workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
VALUES ('{workspace}','{device}','{boot}',1,1,now());
INSERT INTO device_runtime(workspace_id,device_id,presence_state,current_boot_id,connection_generation)
VALUES ('{workspace}','{device}','ONLINE','{boot}',1);
COMMIT;
""",'fixture seed')
        incarnation, consumer = [str(uuid.uuid4()) for _ in range(2)]
        alias = ''.join(secrets.choice('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789') for _ in range(22))
        native_smoke(child, workspace, device, credential, boot, version, alias, incarnation, consumer,
                     iid_file, reject_append, lose_commit, stored, command)
    finally:
        run(['docker','rm','-f',child],stage='exact owned cleanup')
        assert not run(['docker','ps','-aq','--filter',f'id={child}'],stage='cleanup assertion')
        print('Verified cleanup for owned PostgreSQL container')

# Các tham số chỉ định DB sở hữu, binding synthetic và boot đã pin trước khi chạy MQTT thật.
def native_smoke(pg, workspace, device, credential, boot, version, alias, incarnation, consumer,
                 iid_file, reject_append, lose_commit, stored, command=False, integrated=None):
    """Dùng chung broker native; integrated giữ PostgreSQL launcher trong network namespace cô lập."""
    sys.path.insert(0, str(root / 'ops' / 'messaging'))
    from run_device_acl_tls import DeviceTlsAclLab, generate_certificates
    from device_acl import DEFAULT_ACCESS

    instance = uuid.uuid4().hex[:12]
    image = iid_file.read_text(encoding='ascii').strip()
    if not re.fullmatch(r'sha256:[0-9a-f]{64}', image):
        raise RuntimeError('invalid fixture image digest')
    owner_sql = integrated.sql if integrated else sql
    server = 'localhost' if integrated else 'journal-pg'
    roles = integrated.ingress_roles if integrated else (
        'iot_ingress_control_fixture','iot_ingress_producer_fixture','iot_ingress_consumer_fixture',
    )
    slot = integrated.slot if integrated else 'fixture-slot'
    # HTTP fixture cần thời gian cho round trip qua bridge; lease vẫn hữu hạn và được kiểm ở mọi writer.
    lease_seconds = 12 if integrated else 5
    if stored:
        roles += ('fixture_receipt_publisher',)
    if command:
        roles += ('iot_command_lab_publisher',)
    dock = ['docker']
    with tempfile.TemporaryDirectory(prefix='ao-472-native-') as folder:
        stage = Path(folder)
        mqtt_tls = generate_certificates(stage)
        keys = stage/'postgres'
        keys.mkdir()
        openssl = shutil.which('openssl')
        # Param: args — tham số OpenSSL cố định cho CA/SAN và client fixture.
        def certificate(*args):
            run([openssl, *args], stage='native synthetic certificate')
        certificate('req','-new','-x509','-newkey','rsa:2048','-nodes','-days','1',
            '-subj','/CN=AIMS PostgreSQL fixture CA','-addext','basicConstraints=critical,CA:TRUE',
            '-out',str(keys/'ca.crt'),'-keyout',str(stage/'pg-ca.key'))
        for n, name in enumerate((server,*roles),1):
            pem, req, ext = keys/(name+'.crt'), stage/(name+'.csr'), stage/(name+'.ext')
            certificate('req','-new','-newkey','rsa:2048','-nodes','-subj','/CN='+name,
                '-out',str(req),'-keyout',str(keys/(name+'.key')))
            ext.write_text('extendedKeyUsage=serverAuth\nsubjectAltName=DNS:journal-pg,DNS:localhost\n'
                if name==server else 'extendedKeyUsage=clientAuth\n',encoding='ascii')
            certificate('x509','-req','-in',str(req),'-CA',str(keys/'ca.crt'),
                '-CAkey',str(stage/'pg-ca.key'),'-set_serial',str(n),'-days','1',
                '-extfile',str(ext),'-out',str(pem))
        bundle=stage/'broker-pg'
        bundle.mkdir()
        shutil.copyfile(keys/'ca.crt',bundle/'ca.crt')
        for role in roles:
            if role == roles[2]:
                continue
            for ext in ('crt','key'):
                shutil.copyfile(keys/(role+'.'+ext),bundle/(role+'.'+ext))
        service=''
        service_names = ('control','producer','consumer')
        if stored or command:
            service_names += ('command' if command else 'publisher',)
        for nick,role in zip(service_names,roles,strict=True):
            loopback = nick == 'producer' and lose_commit
            port = 15432 if loopback else 5432
            service+=f'[ingress-fixture-{nick}]\nhost={server}\nport={port}\ndbname={db}\nuser={role}\nsslmode=verify-full\nsslrootcert=/run/ingress/ca.crt\nsslcert=/run/ingress/{role}.crt\nsslkey=/run/ingress/{role}.key\n'
            if loopback:
                service += 'hostaddr=127.0.0.1\n'
            if nick in ('publisher','command'):
                service += 'options=-c statement_timeout=500\n'
        (bundle/'services').write_text(service,encoding='ascii')
        hba=stage/'pg_hba.conf'
        local_hba = integrated.local_hba if integrated else 'local all postgres trust\n'
        hba.write_text(local_hba+''.join(f'hostssl {db} {role} all cert\n' for role in roles)+'host all all all reject\n',encoding='ascii')
        pending=[keys/'ca.crt',keys/(server+'.crt'),keys/(server+'.key'),hba]
        for f in pending:
            run(dock+['cp',str(f),pg+':/tmp/'+f.name],stage='owned PostgreSQL fixture file')
        run(dock+['exec','--user','root',pg,'chown','postgres:postgres',
            *('/tmp/'+f.name for f in pending)],stage='owned PostgreSQL fixture ACL')
        run(dock+['exec','--user','root',pg,'chmod','600','/tmp/'+server+'.key'],stage='owned PostgreSQL TLS key mode')
        for setting,value in [('ssl','on'),('ssl_ca_file','/tmp/ca.crt'),('ssl_cert_file','/tmp/'+server+'.crt'),
            ('ssl_key_file','/tmp/'+server+'.key')]:
            owner_sql(f"ALTER SYSTEM SET {setting} = '{value}';", 'owned TLS setting')
        hba_target = integrated.hba_path if integrated else '/var/lib/postgresql/data/pg_hba.conf'
        run(dock+['exec','--user','postgres',pg,'cp','/tmp/pg_hba.conf',hba_target],stage='owned HBA replacement')
        assert owner_sql("SELECT pg_reload_conf();",'owned reload')=='t'
        net='container:'+pg if integrated else run(
            dock+['network','create','--internal','--label',session_label,'ao-472-native-'+instance],
            stage='owned internal broker DB network')
        broker_id=None
        attached=False
        try:
            if not integrated:
                run(dock+['network','connect','--alias',server,net,pg],stage='attach owned PG')
                attached=True
            lab=DeviceTlsAclLab(mqtt_tls)
            broker='ao-472-native-'+instance
            lab.name=broker
            profile=stage/'native.conf'
            orig=(root/'ops/messaging/device_acl_tls.conf').read_text(encoding='utf-8')
            profile.write_text(orig+'\nplugin /usr/local/lib/ingress_journal_fixture.so\n',encoding='utf-8')
            init=('set -eu; cp /broker-pg/* /run/ingress/; chmod 600 /run/ingress/*.key; '
                'IFS= read -r password; mosquitto_ctrl dynsec init /mosquitto/data/dynsec.json lifecycle-admin "$password" >/dev/null 2>&1; '
                'unset password; exec mosquitto -c /presence.conf')
            from run_presence_lifecycle import ADMIN
            init=init.replace('lifecycle-admin',ADMIN)
            if lose_commit:
                init=init.replace('exec mosquitto', 'ingress_commit_relay_fixture & '
                    'while [ ! -f /run/ingress/relay-ready ]; do sleep 0.02; done; exec mosquitto')
            options={'SLOT':slot,'TERM':'1','INCARNATION':incarnation,'WORKSPACE':workspace,
                'DEVICE':device,'PRINCIPAL':credential,'ALIAS':alias,'GENERATION':'1'}
            args=dock+['create','-i','--pull','never','--name',broker,'--network',net,
                '--label',session_label,'--user','1883:1883','--cap-drop','ALL','--read-only']
            for path in ('/run/ingress','/mosquitto/data','/mosquitto/log'):
                args+=['--tmpfs',path+':rw,noexec,nosuid,nodev,uid=1883,gid=1883,mode=0700']
            for source,dest in ((mqtt_tls,'/fixture-tls'),(bundle,'/broker-pg'),(profile,'/presence.conf')):
                args+=['--mount',f'type=bind,src={source},dst={dest},readonly']
            args+=['--env','PGSERVICEFILE=/run/ingress/services']
            if stored:
                args+=['--env','AIMS_FIXTURE_STORED=1']
            if command:
                args+=['--env','AIMS_FIXTURE_COMMAND=1']
            if lose_commit:
                args+=['--env','AIMS_FIXTURE_LOSE_COMMIT=1']
            for k,v in options.items():
                args+=['--env','AIMS_FIXTURE_'+k+'='+v]
            args+=['--entrypoint','/bin/sh',image,'-c',init]
            broker_id=run(args,stage='native broker container')
            lab.container_id=broker_id
            lab.broker=subprocess.Popen(dock+['start','-ai',broker_id],stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
            Thread(target=lab.read_events, daemon=True).start()
            lab.broker.stdin.write((lab.admin_password+'\n').encode())
            lab.broker.stdin.close()
            lab.expect_event('native broker ready',r'.*mosquitto version 2\.1\.4 running')
            tls_sql="SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid) WHERE a.usename IN ('"+roles[0]+"','"+roles[1]+"') AND s.ssl AND s.client_dn IS NOT NULL;"
            assert owner_sql(tls_sql,'native mTLS independent monitor')=='2'
            if command:
                assert owner_sql("""
                    SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid)
                    WHERE a.usename='iot_command_lab_publisher' AND s.ssl AND s.client_dn IS NOT NULL;
                """, 'command publisher independent mTLS login') == '1'
            lab.control({'command':'setDefaultACLAccess','acls':[{'acltype':k,'allow':v} for k,v in DEFAULT_ACCESS.items()]})
            password=secrets.token_hex(24)
            lab.create_device(uuid.UUID(device),credential,alias,password)
            if integrated:
                integrated.activate_binding()
            control_role, producer_role, consumer_role = roles[:3]
            owner_sql(f"""
UPDATE public.devices SET firmware_version='1.0',firmware_digest=decode(repeat('aa',32),'hex') WHERE device_id='{device}';
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO {producer_role};
GRANT EXECUTE ON FUNCTION public.append_ingress_lifecycle_v1(text,bigint,uuid,uuid,text,bigint,jsonb) TO {control_role};
INSERT INTO public.ingress_slots (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('{slot}','{producer_role}','{consumer_role}','{control_role}','{consumer}',1,'{incarnation}',clock_timestamp()+interval '{lease_seconds} seconds',10,16000);
INSERT INTO public.ingress_issuer_bindings VALUES ('{workspace}','{device}',1,'{credential}','{slot}','{credential}','{alias}');
""",'owned authoritative issuer seed after actual DynSec readback')
            hello=dict(bootId=boot,model=integrated.model if integrated else 'ESP32',firmwareVersion='1.0',firmwareDigest='aa'*32,
                       templateVersion=version,clockStatus='UNSYNCED')
            if integrated:
                integrated.verify_wire(broker_id, password, hello, incarnation)
                return
            if lose_commit:
                verify_lost_commit(lab, broker_id, pg, keys, credential, alias, device, password,
                                   hello, incarnation)
                return
            if command:
                verify_command_wire(broker_id, workspace, device, credential, alias, boot,
                                    password, hello, incarnation)
                return
            if stored:
                stop_renew = Event()
                renew = Thread(target=renew_fixture_slot, args=(stop_renew, incarnation), daemon=True)
                renew.start()
                try:
                    verify_stored_wire(stored, lab, broker_id, pg, keys, workspace, credential,
                        alias, device, boot, password, hello, incarnation)
                finally:
                    stop_renew.set()
                    renew.join(timeout=5)
                return
            result=lab.client_result('mosquitto_pub',credential,password,'-i',alias,'-t',
                f'iot/v1/devices/{device}/hello','-m',json.dumps(hello),'-d')
            assert result.returncode==0 and b'received PUBACK' in result.stdout
            for _ in range(12):
                actual=sql("SELECT string_agg(record->>'type',',' ORDER BY sequence) FROM public.ingress_journal WHERE broker_slot='fixture-slot';",'durable native journal sequence')
                if actual=='OPEN,INGRESS,CLOSE': break
                time.sleep(.1)
            assert actual=='OPEN,INGRESS,CLOSE',actual
            print('NATIVE_FIXTURE_MTLS_OPEN_HELLO_CLOSE_PUBACK_PASS')
            if reject_append:
                # Chỉ chặn row INGRESS mới để OPEN/CLOSE vẫn đi qua routine thật.
                # NOT VALID giữ HELLO đã commit làm đối chứng, không nới phép ghi mới.
                sql("""
ALTER TABLE public.ingress_journal ADD CONSTRAINT fixture_reject_ingress
CHECK (record->>'type' <> 'INGRESS') NOT VALID;
UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds'
WHERE broker_slot='fixture-slot';
""", 'inject owned append constraint')
                refused = lab.client_result('mosquitto_pub', credential, password, '-i', alias, '-t',
                    f'iot/v1/devices/{device}/hello', '-m', json.dumps(hello), '-d')
                assert refused.returncode != 0 and b'sending PUBLISH' in refused.stdout
                assert b'received PUBACK' not in refused.stdout
                for _ in range(12):
                    actual = sql("SELECT string_agg(record->>'type',',' ORDER BY sequence) "
                        "FROM public.ingress_journal WHERE broker_slot='fixture-slot';",
                        'append failure effects')
                    if actual == 'OPEN,INGRESS,CLOSE,OPEN,CLOSE':
                        break
                    time.sleep(.1)
                assert actual == 'OPEN,INGRESS,CLOSE,OPEN,CLOSE', actual
                print('NATIVE_APPEND_REJECTED_AFTER_OPEN_NO_PUBACK_PASS')
                return
            sql("UPDATE public.ingress_slots SET lease_until=clock_timestamp()-interval '1 second' WHERE broker_slot='fixture-slot';",
                'expire owned broker slot')
            denied = lab.client_result('mosquitto_pub', credential, password, '-i', alias, '-t',
                f'iot/v1/devices/{device}/hello', '-m', json.dumps(hello), '-d')
            assert denied.returncode != 0 and b'received PUBACK' not in denied.stdout
            assert sql("SELECT count(*) FROM public.ingress_journal WHERE broker_slot='fixture-slot';",
                       'expired-slot no write') == '3'
            print('NATIVE_EXPIRED_OPEN_NO_PUBACK_NO_JOURNAL_PASS')
        finally:
            if broker_id:
                run(dock+['rm','-f',broker_id],stage='owned broker cleanup')
                assert not run(dock+['ps','-aq','--filter',f'id={broker_id}'],stage='owned broker absent')
            if attached:
                run(dock+['network','disconnect',net,pg],stage='detach owned PG')
            if not integrated:
                run(dock+['network','rm',net],stage='owned internal network cleanup')
def verify_lost_commit(lab, broker, pg, keys, credential, alias, device, password, hello, incarnation):
    """Giữ phản hồi TLS của COMMIT sau khi owner observer thấy producer vào deferred trigger."""
    producer = 'iot_ingress_producer_fixture'
    for extension in ('key', 'crt'):
        name = producer + '.' + extension
        run(['docker','cp',str(keys/name),pg+':/tmp/'+name],stage='owned replay certificate')
        run(['docker','exec','--user','root',pg,'chown','postgres:postgres','/tmp/'+name],
            stage='owned replay certificate owner')
        run(['docker','exec','--user','root',pg,'chmod','600','/tmp/'+name],
            stage='owned replay certificate mode')
    sql("""
CREATE FUNCTION public.fixture_pause_commit() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog AS $body$
BEGIN PERFORM pg_advisory_xact_lock(62117, 5); RETURN NULL; END
$body$;
CREATE CONSTRAINT TRIGGER fixture_pause_commit AFTER INSERT ON public.ingress_journal
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.lifecycle_applied IS NULL)
EXECUTE FUNCTION public.fixture_pause_commit();
""", 'sole fixture deferred COMMIT barrier')
    command = lab.mqtt_command('mosquitto_pub',credential,'-i',alias,'-t',
        f'iot/v1/devices/{device}/hello','-m',json.dumps(hello),'-d')
    gate = subprocess.Popen(['docker','exec','-i','--user','postgres',pg,'psql','-XqAt',
        '-v','ON_ERROR_STOP=1','-U','postgres','-d',db],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
    client = None
    stop_renew = Event()
    renew = Thread(target=renew_fixture_slot, args=(stop_renew, incarnation), daemon=True)
    try:
        gate.stdin.write(b"SELECT pg_advisory_lock(62117,5);\nSELECT 'FIXTURE_GATE_HELD';\n")
        gate.stdin.flush()
        for _ in range(25):
            held = sql("SELECT EXISTS(SELECT FROM pg_locks WHERE locktype='advisory' "
                       "AND classid=62117 AND objid=5 AND granted);", 'owned advisory gate held')
            if held == 't':
                break
        assert held == 't'
        sql("UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds' "
            "WHERE broker_slot='fixture-slot' AND lease_until>clock_timestamp();", 'live fault slot window')
        renew.start()
        client = subprocess.Popen(command,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        client.stdin.write((password+'\n').encode())
        client.stdin.close()
        client.stdin = None
        for _ in range(25):
            waiting = sql("SELECT EXISTS (SELECT FROM pg_stat_activity a JOIN pg_locks l USING(pid) "
                          "WHERE a.usename='iot_ingress_producer_fixture' AND a.query='COMMIT' "
                          "AND l.locktype='advisory' AND l.classid=62117 AND l.objid=5 AND NOT l.granted);",
                          'observer confirms producer COMMIT barrier')
            if waiting == 't':
                break
        assert waiting == 't'
        run(['docker','exec',broker,'touch','/run/ingress/relay-arm'],stage='arm producer relay')
        gate.stdin.write(b"SELECT pg_advisory_unlock(62117,5);\n")
        gate.stdin.flush()
        committed_query = ("SELECT sequence::text||'|'||encode(attempt,'hex')||'|'||(record->>'receivedAt') "
                           "FROM public.ingress_journal WHERE broker_slot='fixture-slot' "
                           "AND record->>'type'='INGRESS';")
        for _ in range(20):
            committed = sql(committed_query, 'independent durable observation')
            if committed:
                break
        expected_sequence, body, received_at = committed.split('|')
        assert received_at
        assert client.poll() is None, 'MQTT connection ended before durable observation'
        for _ in range(12):
            marker = subprocess.run(['docker','exec',broker,'test','-f','/run/ingress/relay-withheld'],
                                    capture_output=True, timeout=3)
            if marker.returncode == 0:
                break
            time.sleep(.02)
        assert marker.returncode == 0, 'relay did not observe and withhold PostgreSQL TLS response'
        stdout, _ = client.communicate(timeout=5)
        assert client.returncode != 0 and b'sending PUBLISH' in stdout and b'received PUBACK' not in stdout
        assert re.fullmatch(r'[0-9a-f]+', body)
        conn = (f'host=journal-pg hostaddr=127.0.0.1 dbname={db} user={producer} '
            f'sslmode=verify-full sslrootcert=/tmp/ca.crt sslcert=/tmp/{producer}.crt sslkey=/tmp/{producer}.key')
        replay = run(['docker','exec','-i','--user','postgres',pg,'psql','-XqAt','-v','ON_ERROR_STOP=1',conn],
            f"SELECT public.append_ingress_v1('fixture-slot',1,'{incarnation}',decode('{body}','hex'));".encode(),
            stage='same immutable attempt over direct producer mTLS')
        assert replay == expected_sequence
        assert sql(committed_query, 'original sequence, bytes and receivedAt remain unique') == committed
        print('NATIVE_DURABLE_LOST_COMMIT_NO_PUBACK_EXACT_REPLAY_PASS')
    finally:
        stop_renew.set()
        if renew.ident is not None:
            renew.join(timeout=5)
        if gate.poll() is None:
            gate.stdin.close()
            gate.wait(timeout=5)
        if client is not None and client.poll() is None:
            client.kill()
            client.communicate(timeout=5)


def verify_stored_wire(binary, lab, broker, pg, keys, workspace, credential, alias, device,
                       boot, password, hello, incarnation):
    """Chạy consumer Rust thật, giao metadata riêng và kiểm MQTT trên hai connection cùng client ID."""
    consumer = 'iot_ingress_consumer_fixture'
    sql(f"ALTER TABLE public.outbox_events ADD CONSTRAINT fixture_deny_one_event "
        f"CHECK (payload->>'messageId' <> '{uuid.uuid4()}');", 'fixture validator guard')
    role_sql = (root/'backend/tests/database/platform/telemetry_ingest_fixture_acl.sql').read_text(encoding='utf-8')
    sql(role_sql.replace('iot_runtime',consumer), 'fixture validator grant')
    sql((root/'backend/tests/database/ingress_stored_delivery_fixture.sql').read_text(encoding='utf-8')+"""
INSERT INTO ingress_delivery_fixture.publisher_slots VALUES ('fixture_receipt_publisher','fixture-slot');
GRANT USAGE ON SCHEMA ingress_delivery_fixture TO fixture_receipt_publisher;
GRANT EXECUTE ON FUNCTION ingress_delivery_fixture.can_deliver_stored(text,bigint,uuid,bigint,uuid,uuid,uuid,uuid)
TO fixture_receipt_publisher;
GRANT EXECUTE ON FUNCTION public.lock_next_ingress_v1(text,bigint,uuid),
 public.stage_ingress_presence_v1(text,bigint,uuid,bigint),public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint),
 public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO iot_ingress_consumer_fixture;
GRANT SELECT ON workspaces,devices,device_runtime,device_credentials,device_boot_sessions,template_versions,
 datastream_definitions,datastream_enum_values,datastream_capabilities,telemetry_receipts,telemetry_envelopes,
 telemetry_points,device_latest_values TO iot_ingress_consumer_fixture;
GRANT UPDATE (workspace_id) ON workspaces,devices,device_credentials TO iot_ingress_consumer_fixture;
GRANT UPDATE (ingestion_sequence,last_seen_at) ON device_runtime TO iot_ingress_consumer_fixture;
GRANT SELECT (workspace_id,device_id,broker_slot,term,incarnation,connection_generation)
 ON public.ingress_device_authority TO iot_ingress_consumer_fixture;
GRANT UPDATE (last_source_sequence) ON device_boot_sessions TO iot_ingress_consumer_fixture;
GRANT INSERT ON telemetry_receipts,telemetry_envelopes,telemetry_points,device_latest_values,outbox_events
 TO iot_ingress_consumer_fixture;
GRANT UPDATE (latest_marker_sequence,latest_received_at,latest_value,rule_eligible_marker_sequence,rule_value,eligibility_reason)
 ON device_latest_values TO iot_ingress_consumer_fixture;
UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds' WHERE broker_slot='fixture-slot';
""", 'owned scoped consumer and publisher grants')
    assert sql("""SELECT NOT has_column_privilege('fixture_receipt_publisher','public.ingress_journal','record','SELECT')
        AND NOT has_column_privilege('fixture_receipt_publisher','public.ingress_device_authority','binding','SELECT')
        AND NOT has_table_privilege('fixture_receipt_publisher','public.telemetry_receipts','SELECT')
        AND NOT has_column_privilege('fixture_receipt_publisher','public.outbox_events','payload','SELECT');""",
        'publisher raw projections denied') == 't'
    port = int(run(['docker','port',pg,'5432/tcp'],stage='owned postgres loopback').split(':')[-1])
    message = str(uuid.uuid4())
    packet = dict(bootId=boot,messageId=message,seq=1,
        observedAt=datetime.now(timezone.utc).isoformat(timespec='milliseconds').replace('+00:00','Z'),
        values=[dict(key='temperature',value=0)])
    script_input = ('\n'.join((password,json.dumps(hello),json.dumps(packet)))+'\n').encode()
    old_frame = None
    for replacement, sequence in ((False,3),(True,7)):
        sql("UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds' "
            "WHERE broker_slot='fixture-slot';", 'new owned connection lease')
        client = subprocess.Popen(['docker','exec','-i',broker,'ingress_receipt_client_fixture',
            credential,alias,device],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            client.stdin.write(script_input)
            client.stdin.close()
            client.stdin = None
            for _ in range(30):
                connection = sql(f"SELECT record->'binding'->>'connectionId' FROM public.ingress_journal "
                    f"WHERE broker_slot='fixture-slot' AND sequence={sequence} "
                    "AND record->>'topic' LIKE '%/telemetry';", 'owned telemetry committed on the wire')
                if connection:
                    break
            assert connection and client.poll() is None
            fixture = dict(databasePort=port,consumerPassword='',incarnation=incarnation,message=message,
                invalidMessage=str(uuid.uuid4()),workspace=workspace,device=device,credential=credential,
                connection=connection,boot=boot,resumed=False,replacement=replacement,
                wireTls=dict(ca=str(keys/'ca.crt'), certificate=str(keys/(consumer+'.crt')),
                             key=str(keys/(consumer+'.key'))))
            try:
                output = run([str(binary),'--ignored','--exact','resolves_ready_generation_and_settles_telemetry',
                    '--nocapture'],(json.dumps(fixture)+'\n').encode(), 'ready telemetry acceptance')
            except RuntimeError:
                errors = subprocess.run(['docker','logs','--tail','30',pg],capture_output=True, timeout=8)
                detail = [line.split('ERROR:',1)[1].strip() for line in errors.stderr.decode().splitlines()
                          if 'ERROR:' in line and ('permission denied' in line or 'consumer fenced' in line)]
                print('Owned PostgreSQL receipt diagnostics:', detail)
                raise
            matches = re.findall(r'^FIXTURE_LINEAGE ([0-9a-f -]+)$',output,re.MULTILINE)
            assert len(matches) == 1
            frame = matches[0]
            if replacement:
                assert old_frame and frame != old_frame
                stage_frame(broker, old_frame)
                lab.expect_event('old lineage denied on replacement',r'.*fixture STORED outgoing binding denied')
                assert client.poll() is None
            stage_frame(broker, frame)
            stdout, _ = client.communicate(timeout=10)
            events = stdout.decode().splitlines()
            assert client.returncode == 0 and events.count('FIXTURE_TELEMETRY_PUBACK') == 1, (client.returncode, events)
            payloads = [json.loads(item.removeprefix('FIXTURE_STORED ')) for item in events
                        if item.startswith('FIXTURE_STORED ')]
            assert payloads == [dict(status='STORED',messageId=message)], events
            old_frame = frame
        finally:
            if client.poll() is None:
                client.kill()
                client.communicate(timeout=5)
        # Log format khác nhau theo broker; CLOSE durable mới là điều kiện reconnect.
        for _ in range(20):
            closed = sql(f"SELECT EXISTS(SELECT FROM public.ingress_journal WHERE broker_slot='fixture-slot' "
                         f"AND sequence={sequence+1} AND record->>'type'='CLOSE' AND lifecycle_applied);",
                         'durable close before reconnect')
            if closed == 't':
                break
        assert closed == 't'
    assert sql("SELECT count(*) FROM public.telemetry_receipts;",'one durable receipt after wire replay')=='1'
    print('LIVE_TLS_STORED_REPLAY_CURRENT_AND_OLD_CONNECTION_DENIAL_PASS')


def verify_command_wire(broker, workspace, device, credential, alias, boot, password, hello, incarnation):
    """Claim, deliver and refuse reuse of the same immutable Command on an owned TLS broker."""
    fixtures = root / 'backend/tests/database'
    for source in ('command_dispatch_authority_fixture.sql', 'command_mqtt_egress_fixture.sql'):
        sql((fixtures / source).read_text(encoding='utf-8'), source)
    command, correlation, event, session, issuer = (str(uuid.uuid4()) for _ in range(5))
    sql(f"""
        INSERT INTO command_lab.profile
            (workspace_id,device_id,broker_slot,issuer_login,claimant_login,issuer_id,
             max_age_ms,max_uncertainty_ms,publisher_login)
        VALUES ('{workspace}','{device}','fixture-slot','iot_command_lab_issuer','iot_command_lab_claim',
            '{issuer}',4500,100,'iot_command_lab_publisher');
        INSERT INTO public.actuator_states(workspace_id,device_id,stream_key,pinned_template_version_id,
            manual_epoch,last_admission_order)
        SELECT workspace_id,device_id,'fan',template_version_id,1,1 FROM public.devices WHERE device_id='{device}';
        INSERT INTO public.sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
        SELECT '{session}',owner_user_id,sha256(convert_to('{session}','UTF8')),gen_random_uuid(),false,'ANDROID',
            now(),now()+interval '24 hours' FROM public.devices WHERE device_id='{device}';
        GRANT EXECUTE ON FUNCTION public.stage_ingress_same_boot_hello_v1(text,bigint,uuid,bigint)
            TO iot_ingress_consumer_fixture;
        GRANT EXECUTE ON FUNCTION public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint)
            TO iot_ingress_consumer_fixture;
        UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds'
        WHERE broker_slot='fixture-slot';
    """, 'owned command fixture capability and roles')
    packet = dict(bootId=boot, messageId=str(uuid.uuid4()), seq=1, values=[dict(key='temperature', value=0)])
    payload = ('\n'.join((password,json.dumps(hello),json.dumps(packet)))+'\n').encode()

    def start_client():
        client = subprocess.Popen(['docker','exec','-i',broker,'ingress_receipt_client_fixture',
            credential,alias,device,'--commands'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        client.stdin.write(payload)
        client.stdin.close()
        client.stdin=None
        return client

    def await_connection(sequence):
        for _ in range(30):
            connection = sql(f"""SELECT record->'binding'->>'connectionId' FROM public.ingress_journal
                WHERE broker_slot='fixture-slot' AND sequence={sequence} AND record->>'type'='INGRESS'
                AND record->>'topic'='iot/v1/devices/{device}/hello';""",'owned command HELLO')
            if connection:
                return connection
        raise RuntimeError('No journaled HELLO for Command connection')

    def stage_attempt(attempt):
        run(['docker','exec','-i',broker,'/bin/sh','-c',
             'umask 077; cat >/run/ingress/command-attempt.next && '
             'mv /run/ingress/command-attempt.next /run/ingress/command-attempt'],
            (attempt+'\n').encode(),'owned command attempt frame')

    client = start_client()
    try:
        connection = await_connection(2)
        values = sql(f"""
            SET SESSION AUTHORIZATION iot_ingress_consumer_fixture;
            SELECT public.settle_ingress_lifecycle_v1('fixture-slot',1,'{incarnation}',1)->>'decision';
            SELECT public.stage_ingress_same_boot_hello_v1('fixture-slot',1,'{incarnation}',2)->>'decision';
            RESET SESSION AUTHORIZATION;
            INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
                value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
            SELECT workspace_id,'{command}',device_id,'fan','MANUAL',owner_user_id,'BOOLEAN',true,
                date_trunc('milliseconds',now()),date_trunc('milliseconds',now())+interval '10 seconds',1,1
            FROM public.devices WHERE device_id='{device}';
            INSERT INTO public.audit_events(audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,
                resource_type,resource_id,correlation_id,client_type)
            SELECT gen_random_uuid(),workspace_id,owner_user_id,'{session}','COMMAND_ADMITTED','SUCCESS',
                'COMMAND','{command}','{correlation}','ANDROID' FROM public.devices WHERE device_id='{device}';
            INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
            VALUES ('{event}','{workspace}','COMMAND_DISPATCH_REQUESTED:{command}','COMMAND_DISPATCH_REQUESTED',1,
                jsonb_build_object('commandId','{command}','correlationId','{correlation}'));
            INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
            VALUES ('{event}','COMMAND_DISPATCH',clock_timestamp());
            SET SESSION AUTHORIZATION iot_command_lab_issuer;
            SELECT command_lab.observe('{boot}','{connection}',
                floor(extract(epoch FROM clock_timestamp())*1000)::bigint,10000,75);
            RESET SESSION AUTHORIZATION;
            SET SESSION AUTHORIZATION iot_command_lab_claim;
            SELECT attempt FROM command_lab.claim_final('{event}');
            RESET SESSION AUTHORIZATION;
        """, 'owned command scoped final claim').splitlines()
        if len(values) != 4 or values[:3] != ['ADMITTED','ADMITTED','t']:
            raise RuntimeError('Command fixture did not commit HELLO, clock and final claim')
        attempt = str(uuid.UUID(values[3]))
        stage_attempt(attempt)
        output, _ = client.communicate(timeout=8)
        packets = [json.loads(line.removeprefix('FIXTURE_COMMAND ')) for line in output.decode().splitlines()
                   if line.startswith('FIXTURE_COMMAND ')]
        if client.returncode != 0 or len(packets) != 1:
            raise RuntimeError('Expected one live TLS QoS1 Command')
        sent = packets[0]
        if (sent['commandId'],sent['type'],sent['params'],sent['correlationId']) != (
            command,'SET_VALUE',{'key':'fan','value':True},correlation,
        ) or (datetime.fromisoformat(sent['expiresAt'])-datetime.fromisoformat(sent['issuedAt'])).total_seconds() != 10:
            raise RuntimeError('Command wire projection differs from the stored intent')
    finally:
        if client.poll() is None:
            client.kill()
            client.communicate(timeout=5)

    for _ in range(30):
        if sql("SELECT last_sequence FROM public.ingress_slots WHERE broker_slot='fixture-slot'",'owned CLOSE') == '4':
            break
    else:
        raise RuntimeError('Original Command connection did not close')
    sql("UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds' WHERE broker_slot='fixture-slot'",
        'owned replacement lease')
    replacement = start_client()
    try:
        if await_connection(6) == connection:
            raise RuntimeError('Replacement connection unexpectedly reused its UUID')
        stage_attempt(attempt)
        output, _ = replacement.communicate(timeout=15)
        if b'FIXTURE_COMMAND ' in output or replacement.returncode != 3:
            raise RuntimeError('Replacement inherited an already consumed Command')
    finally:
        if replacement.poll() is None:
            replacement.kill()
            replacement.communicate(timeout=5)
    print('LIVE_TLS_COMMAND_QOS1_CURRENT_AND_NO_REPUBLISH_PASS')


def renew_fixture_slot(stop, incarnation):
    """Chủ fixture gia hạn đúng slot đang live; không mở lại lease cũ hoặc dùng quyền sản phẩm."""
    while not stop.wait(0.8):
        updated = sql(f"""UPDATE public.ingress_slots SET lease_until=clock_timestamp()+interval '5 seconds'
            WHERE broker_slot='fixture-slot' AND term=1 AND incarnation='{incarnation}'
              AND lease_until>clock_timestamp() RETURNING 1;""", 'owned active slot renewal')
        if updated != '1':
            return


def stage_frame(broker, frame):
    """Chuyển output đã commit của process Rust qua stdin Docker vào tmpfs riêng, atomic rename."""
    run(['docker','exec','-i',broker,'/bin/sh','-c',
        'umask 077; cat > /run/ingress/stored-receipt.next && '
        'mv /run/ingress/stored-receipt.next /run/ingress/stored-receipt'],
        (frame+'\n').encode(), 'private publisher frame')



if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('iid_file', type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--reject-append', action='store_true')
    mode.add_argument('--lose-commit', action='store_true')
    mode.add_argument('--stored', type=Path)
    mode.add_argument('--command', action='store_true')
    args = parser.parse_args()
    main(args.iid_file, args.reject_append, args.lose_commit, args.stored, args.command)
