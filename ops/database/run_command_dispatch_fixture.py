"""Run Command authority scenarios on an owned PostgreSQL container."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import time
import uuid

from verify_platform import migration_identity, sources

root = Path(__file__).resolve().parents[2]
image = 'postgres@sha256:858bb5e98eed02eb8cafbcdc007f9a65d1b613972028944a8ec2133ccaf80d27'
container = 'ao-command-dispatch-' + uuid.uuid4().hex[:12]
db = 'iot_platform_lab'

def run(args, data=None, stage='fixture', **kwargs):
    result = subprocess.run(args, input=data, capture_output=True, timeout=90, **kwargs)
    if result.returncode:
        # SQL stdin may include disposable credentials. Keep diagnostic text scoped.
        states = re.findall(rb'(?m)^ERROR:\s+([0-9A-Z]{5})\s*$', result.stderr)
        suffix = f", SQLSTATE {states[0].decode()}" if states else ""
        raise RuntimeError(f'{stage} failed with exit {result.returncode}{suffix}')
    return result.stdout.decode().strip()

def sql(text, stage, database=db):
    return run(['docker','exec','-i','--user','postgres',container,'psql','-XqAt',
        '-v','ON_ERROR_STOP=1','-v','VERBOSITY=sqlstate','-U','postgres','-d',database],text.encode(), stage)

def verify_canonical_migration_ledger():
    """Đối chiếu đầy đủ version và checksum trước khi chạy ca fixture Command.

    Output: số migration canonical đã xác minh trong ledger.
    Errors: RuntimeError nếu ledger thiếu, thừa hoặc khác checksum so với nguồn canonical.
    """
    # Bundle được phát hành từ nguồn Git LF; chuẩn hóa checkout Windows để so đúng checksum đã phát hành.
    expected = []
    for path in sources():
        version, _ = migration_identity(path)
        canonical_bytes = path.read_bytes().replace(b'\r\n', b'\n')
        expected.append(f'{version}|{hashlib.sha256(canonical_bytes).hexdigest()}')
    # Đọc metadata phiên bản từ database fixture hiện tại; SQL cố định không nhận tham số bên ngoài.
    observed = sql(
        'SELECT version, checksum FROM migration_control.applied_migrations ORDER BY version COLLATE "C";',
        'canonical migration ledger',
    ).splitlines()
    if observed != sorted(expected):
        raise RuntimeError('Canonical migration ledger mismatch')
    return len(expected)

def main():
    """Dựng PostgreSQL dùng một lần, kiểm ledger canonical rồi chạy ca Command đã chọn."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path, help='compiled pg_command_dispatch_clock test executable')
    selected = parser.add_mutually_exclusive_group(required=True)
    selected.add_argument('--results', action='store_true')
    selected.add_argument('--crash', action='store_true')
    selected.add_argument('--reconnect', action='store_true')
    selected.add_argument('--timeout', action='store_true')
    selected.add_argument('--late-result', action='store_true')
    selected.add_argument('--denial', choices=('expired-command', 'stale-clock', 'revoked-actor'))
    args = parser.parse_args()
    if not args.binary.is_file():
        parser.error('test executable does not exist')
    label = os.environ.get('AO_SESSION_ID', 'command-dispatch-fixture')
    secret_env = os.environ.copy()
    secret_env['POSTGRES_PASSWORD'] = secrets.token_hex(32)
    child = run(['docker','run','--detach','--name',container,'--pull','never',
          '--label',f'ao.session={label}','--publish','127.0.0.1::5432',
          '--env','POSTGRES_PASSWORD','--env','POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256',
          '--tmpfs','/var/lib/postgresql/data','--tmpfs','/var/run/postgresql',image],
          stage='owned postgres',env=secret_env)
    try:
        for _ in range(45):
            status=subprocess.run(['docker','exec',child,'pg_isready','-h','127.0.0.1','-U','postgres'],capture_output=True,timeout=5)
            if status.returncode == 0: break
            time.sleep(1)
        else: raise RuntimeError('Owned postgres did not start')
        issuer_password=secrets.token_hex(32)
        claimant_password=secrets.token_hex(32)
        consumer_password=secrets.token_hex(32)
        producer_password=secrets.token_hex(32)
        ack_password=secrets.token_hex(32)
        sql(f"""CREATE ROLE command_consumer LOGIN NOINHERIT PASSWORD '{consumer_password}';
            CREATE ROLE command_producer LOGIN NOINHERIT PASSWORD '{producer_password}';
            CREATE ROLE iot_migrator NOLOGIN; CREATE ROLE iot_runtime NOLOGIN;
            CREATE ROLE iot_command_lab_owner NOLOGIN NOINHERIT;
            CREATE ROLE iot_command_lab_issuer LOGIN NOINHERIT PASSWORD '{issuer_password}';
            CREATE ROLE iot_command_lab_claim LOGIN NOINHERIT PASSWORD '{claimant_password}';
            CREATE ROLE iot_command_lab_publisher NOLOGIN NOINHERIT;
            CREATE ROLE iot_command_lab_ack LOGIN NOINHERIT PASSWORD '{ack_password}';
            CREATE DATABASE {db} OWNER iot_migrator;""",'bootstrap','postgres')
        migrations=root/'backend/migrations'
        sql((migrations/'lab/template_guard_role.sql').read_text(encoding='utf-8'),'template guard')
        sql((migrations/'lab/rule_projection_owner.sql').read_text(encoding='utf-8'),'rule projection owner')
        sql((migrations/'lab/rule_publication_guard_owner.sql').read_text(encoding='utf-8'),'rule publication owner')
        sql('SET ROLE iot_migrator;\n'+(migrations/'platform.sql').read_text(encoding='utf-8'),'platform bundle')
        print(f'COMMAND_CANONICAL_MIGRATION_LEDGER_PASS count={verify_canonical_migration_ledger()}')
        fixtures=root/'backend/tests/database'
        sql((fixtures/'command_dispatch_authority_fixture.sql').read_text(encoding='utf-8'),'dispatch authority')
        denial = args.denial
        seed='\n'.join((fixtures/name).read_text(encoding='utf-8') for name in
            ('platform/fixture.sql','platform/domain_fixture.sql','command_dispatch_seed.sql'))
        if denial=='expired-command':
            seed=seed.replace("'BOOLEAN',true,date_trunc('milliseconds',now()),date_trunc('milliseconds',now())+interval '10 seconds'",
                              "'BOOLEAN',true,now()-interval '20 seconds',now()-interval '10 seconds'")
        sql(seed,'dispatch seed')
        if denial=='revoked-actor':
            sql("UPDATE public.sessions SET revoked_at=clock_timestamp()", 'revoke actor')
        if args.results or args.late_result:
            sql((fixtures/'command_result_authority_fixture.sql').read_text(encoding='utf-8'),'result authority')
        if args.reconnect:
            sql((fixtures/'command_mqtt_egress_fixture.sql').read_text(encoding='utf-8'),'command egress authority')
            sql("UPDATE command_lab.profile SET publisher_login='iot_command_lab_publisher'", 'bind egress publisher')
        if args.timeout or args.late_result:
            sql((fixtures/'command_timeout_fixture.sql').read_text(encoding='utf-8'),'timeout authority')
        if args.late_result:
            sql((fixtures/'command_manual_ack_fixture.sql').read_text(encoding='utf-8'),'manual ACK authority')
        port=int(run(['docker','port',child,'5432/tcp'],stage='owned port').split(':')[-1])
        fixture=dict(port=port,issuer_password=issuer_password,claimant_password=claimant_password,
                     crash_after_commit=args.crash or args.timeout or args.late_result,denial=denial)
        command=[str(args.binary.resolve()),'--ignored','--exact','scoped_clock_and_final_claim_are_one_shot','--nocapture']
        result=subprocess.run(command,input=(json.dumps(fixture)+'\n').encode(),capture_output=True,timeout=60)
        print(result.stdout.decode(errors='replace'))
        if result.returncode:
            raise RuntimeError(f'dispatch test exit {result.returncode}')
        if denial:
            untouched=sql("""
                SELECT NOT EXISTS(SELECT FROM public.command_final_attempts)
                    AND NOT EXISTS(SELECT FROM public.commands WHERE state<>'ADMITTED' OR revision<>1)
                    AND NOT EXISTS(SELECT FROM public.outbox_consumptions WHERE state<>'PENDING' OR lease_generation<>0);
            """,'owner denial readback')
            if untouched != 't':
                raise RuntimeError('Denied claim changed durable state')
            print('COMMAND_DENIAL_NO_WRITES_PASS',denial)
            return
        stored=sql("""
          SELECT (SELECT count(*)=1 FROM public.command_final_attempts WHERE admission_order=1 AND connection_generation=1
                 AND connection_id='00000000-0000-0000-0000-000000009804' AND boot_id='00000000-0000-0000-0000-000000009805')
             AND (SELECT count(*)=1 FROM public.commands WHERE state='DISPATCHING' AND revision=2 AND dispatch_intent_at IS NOT NULL)
             AND (SELECT count(*)=1 FROM public.outbox_consumptions WHERE consumer_code='COMMAND_DISPATCH'
                  AND state='COMPLETED' AND lease_generation=1)
             AND (SELECT state='PENDING' AND lease_generation=0 FROM public.outbox_consumptions
                  WHERE outbox_event_id='00000000-0000-0000-0000-000000009813' AND consumer_code='COMMAND_DISPATCH')
             AND NOT pg_has_role('iot_command_lab_claim','iot_command_lab_owner','MEMBER')
             AND NOT pg_has_role('iot_command_lab_issuer','iot_command_lab_owner','MEMBER')
             AND NOT has_column_privilege('iot_command_lab_owner','public.users','password_hash','SELECT')
             AND NOT has_column_privilege('iot_command_lab_owner','public.sessions','token_digest','SELECT')
             AND NOT has_column_privilege('iot_command_lab_owner','public.device_credentials','verifier_digest','SELECT');
        """,'owner final claim readback')
        if stored != 't':
            raise RuntimeError('Unexpected owner final claim readback')
        print('COMMAND_FINAL_CLAIM_ONE_ATTEMPT_SCOPED_ACL_PASS')
        if args.timeout or args.late_result:
            readback=sql("""
                CREATE TEMP TABLE attempt_probe AS SELECT attempt_id FROM public.command_final_attempts;
                GRANT SELECT ON attempt_probe TO iot_command_lab_claim;
                SET SESSION AUTHORIZATION iot_command_lab_claim;
                SELECT command_lab.timeout_attempt((SELECT attempt_id FROM attempt_probe)) IS NULL;
                RESET SESSION AUTHORIZATION;
                SELECT pg_sleep(greatest(0,(SELECT extract(epoch FROM deadline_at-clock_timestamp())
                    FROM public.commands WHERE command_id='00000000-0000-0000-0000-000000009808')));
                BEGIN;
                SET LOCAL SESSION AUTHORIZATION iot_command_lab_claim;
                SELECT command_lab.timeout_attempt((SELECT attempt_id FROM attempt_probe))=3;
                ROLLBACK;
                SELECT state='DISPATCHING' AND revision=2 FROM public.commands
                    WHERE command_id='00000000-0000-0000-0000-000000009808';
                SET SESSION AUTHORIZATION iot_command_lab_claim;
                SELECT command_lab.timeout_attempt((SELECT attempt_id FROM attempt_probe))=3;
                SELECT command_lab.timeout_attempt((SELECT attempt_id FROM attempt_probe)) IS NULL;
                RESET SESSION AUTHORIZATION;
                SELECT (SELECT count(*)=1 FROM public.event_occurrences
                    WHERE public_event_type='command.completed' AND immutable_payload->>'outcome'='UNKNOWN')
                    AND (SELECT count(*)=1 FROM public.outbox_events WHERE event_type='command.updated')
                    AND (SELECT state='TIMED_OUT' AND outcome='UNKNOWN' AND revision=3
                        FROM public.commands WHERE command_id='00000000-0000-0000-0000-000000009808');
            """,'expiry boundary and one terminal commit')
            if [line for line in readback.splitlines() if line] != ['t']*6:
                raise RuntimeError('Unexpected timeout sequence')
            print('COMMAND_TIMEOUT_ORIGINAL_DEADLINE_ROLLBACK_REPLAY_PASS')
        if args.late_result:
            prepare, verify = (fixtures/'command_late_result_fixture.sql').read_text(encoding='utf-8').split(
                '/* RUST_CONSUMER_BOUNDARY */', 1)
            if sql(prepare, 'owned ACK and late journal append').splitlines() != ['t']*6:
                raise RuntimeError('ACK or authenticated late append did not commit')
            fixture['result_consumer_password'] = consumer_password
            print(run([str(args.binary.resolve()),'--ignored','--exact','worker_commits_result_before_returning_ack'],
                (json.dumps(fixture)+'\n').encode(),'late result worker'))
            expected = ('ack-replay','original-outcome-and-revision','one-command-occurrence',
                        'one-manual-audit','linked-resolution-and-evidence','unmodified-actuator','cursor')
            observed = sql(verify, 'late result cursor/typed evidence readback').splitlines()
            if observed != ['t']*len(expected):
                failed = [label for label, result in zip(expected, observed) if result != 't']
                raise RuntimeError(f'Late result readback failed: {failed}; checks returned {len(observed)}')
            print('COMMAND_LATE_RESULT_PRESERVES_UNKNOWN_WITH_ONE_TERMINAL_OCCURRENCE_PASS')
            ack_replay=run(['docker','exec','-i','--env','PGPASSWORD',child,'psql','-XqAt','-v','ON_ERROR_STOP=1',
                '-h','127.0.0.1','-U','iot_command_lab_ack','-d',db],
                data=b"""SELECT session_user='iot_command_lab_ack'
                    AND command_lab.acknowledge_unknown(
                        '00000000-0000-0000-0000-000000009808',3,
                        sha256(convert_to('manual-ack-intent-0001','UTF8')),
                        sha256(convert_to('{"observedValue":false,"reason":"Owner checked relay"}','UTF8')),
                        'Owner checked relay',false)->>'revision'='4'
                    AND command_lab.read_reconciled('00000000-0000-0000-0000-000000009808') @>
                         '{"state":"TIMED_OUT","outcome":"UNKNOWN","revision":5,"reported":null,
                           "resolutionStatus":"DEVICE_CONFIRMED_LATE","resolutionReason":"Owner checked relay",
                           "lateEvidence":[{"state":"SUCCEEDED","source":"DEVICE_RESULT"}]}'::jsonb
                    AND command_lab.read_reconciled('00000000-0000-0000-0000-000000009814') IS NULL
                    AND NOT has_column_privilege(session_user,'public.command_resolutions','resolution_reason','SELECT');""",
                stage='manual ACK actual login original replay',env=dict(os.environ,PGPASSWORD=ack_password))
            if ack_replay != 't':
                raise RuntimeError('Manual ACK login lost its original scoped response')
            print('COMMAND_ACK_ACTUAL_LOGIN_REPLAYS_ORIGINAL_REVISION_PASS')
        if args.reconnect:
            readback=sql("""
                CREATE TEMP TABLE attempt_probe AS SELECT attempt_id FROM public.command_final_attempts;
                GRANT SELECT ON attempt_probe TO iot_command_lab_claim,iot_command_lab_publisher;
                SET SESSION AUTHORIZATION iot_command_lab_publisher;
                SELECT command_lab.take_egress((SELECT attempt_id FROM attempt_probe),
                    '00000000-0000-0000-0000-000000009804')::jsonb->'params'='{"key":"fan","value":true}'::jsonb;
                SELECT command_lab.take_egress((SELECT attempt_id FROM attempt_probe),
                    '00000000-0000-0000-0000-000000009804') IS NULL;
                SELECT command_lab.egress_current((SELECT attempt_id FROM attempt_probe),
                    '00000000-0000-0000-0000-000000009804');
                RESET SESSION AUTHORIZATION;
                UPDATE public.ingress_device_authority SET
                    binding=jsonb_set(binding,'{connectionId}',to_jsonb('00000000-0000-0000-0000-000000009889'::text)),
                    connection_generation=connection_generation+1,fence_revision=fence_revision+1;
                SET SESSION AUTHORIZATION iot_command_lab_publisher;
                SELECT NOT command_lab.egress_current((SELECT attempt_id FROM attempt_probe),
                    '00000000-0000-0000-0000-000000009804');
                RESET SESSION AUTHORIZATION;
            """,'same client replacement delivery')
            if readback.splitlines() != ['t','t','t','t']:
                raise RuntimeError('Replacement inherited original attempt')
            print('COMMAND_REPLACEMENT_LINEAGE_DENY_PASS')
        if args.results:
            print(sql((fixtures/'command_result_settlement_fixture.sql').read_text(encoding='utf-8'),'result settlement'))
            readback=run(['docker','exec','-i','--env','PGPASSWORD',child,'psql','-XqAt','-v','ON_ERROR_STOP=1',
                '-h','127.0.0.1','-U','command_consumer','-d',db],
                data=b"""SELECT session_user='command_consumer'
                    AND command_lab.accept_result(1)->>'cursor'='1'
                    AND NOT has_column_privilege(session_user,'public.command_result_receipts','result_snapshot','SELECT')
                    AND NOT has_function_privilege(session_user,
                        'public.decide_ingress_v1(text,bigint,uuid,bigint,text,text)','EXECUTE');""",
                stage='result consumer login',env=dict(os.environ,PGPASSWORD=consumer_password))
            if readback != 't':
                raise RuntimeError('Result consumer login did not retain the scoped ACK and ACL')
            print('COMMAND_RESULT_ACTUAL_CONSUMER_LOGIN_PASS')
    finally:
        run(['docker','rm','-f',child],stage='exact owned cleanup')
        if run(['docker','ps','-aq','--filter',f'id={child}'],stage='cleanup assertion'):
            raise RuntimeError('Owned container still exists')
        print('Verified cleanup for owned PostgreSQL container')
if __name__=='__main__':
    main()
