/* Run after a committed fixture final claim. Keep the original receivedAt through all retries. */
CREATE FUNCTION pg_temp.fixture_id(id integer) RETURNS uuid LANGUAGE sql AS $$
SELECT ('00000000-0000-0000-0000-'||lpad(id::text,12,'0'))::uuid
$$;
CREATE FUNCTION pg_temp.check_result(label text, truth boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF truth IS DISTINCT FROM true THEN RAISE EXCEPTION 'result fixture assertion: %',label; END IF;
    RETURN label;
END $$;
CREATE FUNCTION pg_temp.result_denied(statement text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE statement;
    RETURN false;
EXCEPTION WHEN insufficient_privilege THEN RETURN true;
END $$;
CREATE FUNCTION pg_temp.acceptance_attempt(number integer, result_state text DEFAULT 'ACCEPTED') RETURNS bytea LANGUAGE sql AS $$
SELECT convert_to(jsonb_build_object('schemaVersion',1,'type','INGRESS','appendId',pg_temp.fixture_id(number),
    'binding',jsonb_build_object('workspaceId',pg_temp.fixture_id(101),'deviceId',pg_temp.fixture_id(301),
        'credentialId',pg_temp.fixture_id(9803),'credentialGeneration','1','principal','synthetic-'||pg_temp.fixture_id(301),
        'clientId','command-lab-device','connectionId',pg_temp.fixture_id(9804)),
    'topic','iot/v1/devices/'||pg_temp.fixture_id(301)||'/results','qos',1,'retain',false,
    'receivedAt',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'payloadBase64',replace(encode(convert_to((jsonb_build_object('commandId',pg_temp.fixture_id(9808),
      'state',result_state,'resultCode',CASE result_state WHEN 'ACCEPTED' THEN 'ACCEPTED'
          WHEN 'SUCCEEDED' THEN 'APPLIED' ELSE 'APPLY_FAILED' END)
      || CASE WHEN result_state='SUCCEEDED' THEN '{"reported":{"fan":true},"appliedAt":"2026-09-22T03:00:00.000Z"}'::jsonb
              ELSE '{}'::jsonb END)::text,
      'UTF8'),'base64'),chr(10),''))::text,'UTF8')
$$;

SET SESSION AUTHORIZATION command_producer;
SELECT pg_temp.check_result('result_append_current',public.append_ingress_v1(
    'command-lab',1,pg_temp.fixture_id(9802),pg_temp.acceptance_attempt(9820))=1);
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_generic_direct_denied',pg_temp.result_denied(
    $$SELECT public.decide_ingress_v1('command-lab',1,pg_temp.fixture_id(9802),1,'ADMITTED','APPLIED')$$));
SELECT pg_temp.check_result('result_wrapped_generic_denied',pg_temp.result_denied(
    $$SELECT command_lab.decide_non_result(1,'ADMITTED','APPLIED')$$));
SELECT pg_temp.check_result('result_raw_receipt_denied',pg_temp.result_denied(
    $$SELECT result_snapshot FROM public.command_result_receipts$$));
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_result('generic_does_not_advance_cursor',
    (SELECT consumer_cursor=0 FROM public.ingress_slots WHERE broker_slot='command-lab'));

BEGIN;
SET LOCAL SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_tentative_ack',command_lab.accept_result(1)->>'reason'='APPLIED');
ROLLBACK;
SELECT pg_temp.check_result('result_rollback_preserves_cursor_and_command',
    (SELECT consumer_cursor=0 FROM public.ingress_slots WHERE broker_slot='command-lab')
    AND (SELECT state='DISPATCHING' AND revision=2 FROM public.commands WHERE command_id=pg_temp.fixture_id(9808))
    AND NOT EXISTS (SELECT FROM public.command_result_receipts));

SET SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_commit_ack',command_lab.accept_result(1)->>'cursor'='1');
SELECT pg_temp.check_result('result_same_head_ack_replay',command_lab.accept_result(1)->>'reason'='APPLIED');
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION command_producer;
SELECT pg_temp.check_result('result_repeat_append',public.append_ingress_v1(
    'command-lab',1,pg_temp.fixture_id(9802),pg_temp.acceptance_attempt(9821))=2);
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_repeat_no_effect',command_lab.accept_result(2)->>'reason'='DUPLICATE');
RESET SESSION AUTHORIZATION;

SELECT pg_temp.check_result('result_receipt_cursor_outbox_atomic',
    (SELECT consumer_cursor=2 FROM public.ingress_slots WHERE broker_slot='command-lab')
    AND (SELECT state='ACCEPTED' AND outcome='PENDING' AND revision=3 FROM public.commands
         WHERE command_id=pg_temp.fixture_id(9808))
    AND (SELECT count(*)=1 FROM public.command_result_receipts r
         JOIN public.ingress_journal j ON j.broker_slot='command-lab' AND j.sequence=1
         WHERE r.received_at=(j.record->>'receivedAt')::timestamptz
           AND r.result_snapshot->>'classification'='ACCEPTED'
           AND r.payload_digest=sha256(convert_to('{"commandId":"00000000-0000-0000-0000-000000009808","resultCode":"ACCEPTED","state":"ACCEPTED"}','UTF8')))
    AND (SELECT count(*)=1 FROM public.outbox_events WHERE event_type='command.updated'
         AND payload->'data'=jsonb_build_object('deviceId',pg_temp.fixture_id(301))));

SET SESSION AUTHORIZATION command_producer;
SELECT pg_temp.check_result('result_terminal_append',public.append_ingress_v1(
    'command-lab',1,pg_temp.fixture_id(9802),pg_temp.acceptance_attempt(9822,'FAILED'))=3);
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_terminal_commits',command_lab.accept_result(3)->>'reason'='APPLIED');
SELECT pg_temp.check_result('result_terminal_replay',command_lab.accept_result(3)->>'reason'='APPLIED');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_result('result_terminal_one_occurrence_and_receipt',
    (SELECT consumer_cursor=3 FROM public.ingress_slots WHERE broker_slot='command-lab')
    AND (SELECT state='FAILED' AND outcome='FAILED' AND revision=4 FROM public.commands
         WHERE command_id=pg_temp.fixture_id(9808))
    AND (SELECT count(*)=1 FROM public.command_result_receipts WHERE result_phase='FAILED'
         AND result_snapshot->>'classification'='TIMELY_TERMINAL')
    AND (SELECT count(*)=1 FROM public.event_occurrences WHERE public_event_type='command.completed'
         AND immutable_payload->>'outcome'='FAILED'));

SET SESSION AUTHORIZATION command_producer;
SELECT pg_temp.check_result('result_conflict_append',public.append_ingress_v1(
    'command-lab',1,pg_temp.fixture_id(9802),pg_temp.acceptance_attempt(9823,'SUCCEEDED'))=4);
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION command_consumer;
SELECT pg_temp.check_result('result_conflict_settles_without_overwrite',
    command_lab.accept_result(4)->>'reason'='INELIGIBLE');
SELECT pg_temp.check_result('result_conflict_ack_replay',
    command_lab.accept_result(4)->>'decision'='REJECTED');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_result('result_conflict_one_sanitized_evidence',
    (SELECT consumer_cursor=4 FROM public.ingress_slots WHERE broker_slot='command-lab')
    AND (SELECT state='FAILED' AND outcome='FAILED' AND revision=4 FROM public.commands
         WHERE command_id=pg_temp.fixture_id(9808))
    AND (SELECT count(*)=1 FROM public.command_evidence WHERE evidence_type='CONFLICTING_RESULT'
        AND sanitized_payload='{"schemaVersion":1,"phase":"TERMINAL","reason":"RESULT_BODY_CONFLICT"}'::jsonb)
    AND (SELECT count(*)=1 FROM public.event_occurrences WHERE public_event_type='command.completed'));
