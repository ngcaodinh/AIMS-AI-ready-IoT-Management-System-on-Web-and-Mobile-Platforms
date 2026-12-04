/* A fresh producer/consumer transaction after the timeout worker committed UNKNOWN. */
INSERT INTO command_lab.ack_actor VALUES ('iot_command_lab_ack',
    '00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000009806');
CREATE TEMP TABLE ack_response (event jsonb);
GRANT SELECT,INSERT ON ack_response TO iot_command_lab_ack;
CREATE FUNCTION pg_temp.manual_ack_conflict() RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM command_lab.acknowledge_unknown(
        '00000000-0000-0000-0000-000000009808',3,sha256(convert_to('manual-ack-intent-0001','UTF8')),
        sha256(convert_to('{"reason":"Changed intent"}','UTF8')),'Changed intent',NULL);
    RETURN false;
EXCEPTION WHEN unique_violation THEN RETURN true;
END
$$;
SET SESSION AUTHORIZATION iot_command_lab_ack;
INSERT INTO ack_response SELECT command_lab.acknowledge_unknown(
    '00000000-0000-0000-0000-000000009808',3,sha256(convert_to('manual-ack-intent-0001','UTF8')),
    sha256(convert_to('{"observedValue":false,"reason":"Owner checked relay"}','UTF8')),
    'Owner checked relay',false);
SELECT event->>'revision'='4' AND event->>'outcome'='UNKNOWN'
    AND event->>'resolutionStatus'='ACKNOWLEDGED_UNKNOWN' FROM ack_response;
SELECT event=command_lab.acknowledge_unknown(
    '00000000-0000-0000-0000-000000009808',3,sha256(convert_to('manual-ack-intent-0001','UTF8')),
    sha256(convert_to('{"observedValue":false,"reason":"Owner checked relay"}','UTF8')),
    'Owner checked relay',false) FROM ack_response;
SELECT command_lab.acknowledge_unknown(
    '00000000-0000-0000-0000-000000009814',3,sha256(convert_to('manual-ack-intent-0001','UTF8')),
    sha256(convert_to('{"observedValue":false,"reason":"Owner checked relay"}','UTF8')),
    'Owner checked relay',false) IS NULL;
SELECT NOT has_column_privilege(session_user,'public.command_resolutions','resolution_reason','SELECT');
SELECT pg_temp.manual_ack_conflict();
RESET SESSION AUTHORIZATION;
CREATE FUNCTION pg_temp.owned_late_packet() RETURNS bytea LANGUAGE sql AS $$
SELECT convert_to(jsonb_build_object('schemaVersion',1,'type','INGRESS',
    'appendId','00000000-0000-0000-0000-000000009825',
    'binding',jsonb_build_object('workspaceId','00000000-0000-0000-0000-000000000101',
        'deviceId','00000000-0000-0000-0000-000000000301',
        'credentialId','00000000-0000-0000-0000-000000009803','credentialGeneration','1',
        'principal','synthetic-00000000-0000-0000-0000-000000000301','clientId','command-lab-device',
        'connectionId','00000000-0000-0000-0000-000000009804'),
    'topic','iot/v1/devices/00000000-0000-0000-0000-000000000301/results',
    'qos',1,'retain',false,'receivedAt',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'payloadBase64',replace(encode(convert_to(
        '{"commandId":"00000000-0000-0000-0000-000000009808","state":"SUCCEEDED","resultCode":"APPLIED","reported":{"fan":true},"appliedAt":"2026-09-22T03:00:00.000Z"}',
        'UTF8'),'base64'),chr(10),''))::text,'UTF8')
$$;
SET SESSION AUTHORIZATION command_producer;
SELECT public.append_ingress_v1('command-lab',1,'00000000-0000-0000-0000-000000009802',
    pg_temp.owned_late_packet())=1;
RESET SESSION AUTHORIZATION;
/* RUST_CONSUMER_BOUNDARY */
SET SESSION AUTHORIZATION command_consumer;
SELECT command_lab.accept_result(1)->>'reason'='APPLIED';
RESET SESSION AUTHORIZATION;
SELECT (SELECT c.state='TIMED_OUT' AND c.outcome='UNKNOWN' AND c.revision=5 AND c.terminal_at=o.occurred_at
        FROM public.commands c JOIN public.event_occurrences o USING(workspace_id,command_id)
        WHERE c.command_id='00000000-0000-0000-0000-000000009808');
SELECT count(*)=1 FROM public.event_occurrences WHERE public_event_type='command.completed'
    AND command_id='00000000-0000-0000-0000-000000009808';
SELECT count(*)=1 FROM public.audit_events WHERE event_type='COMMAND_UNKNOWN_ACKNOWLEDGED';
SELECT count(*)=1 FROM public.command_evidence e JOIN public.command_resolutions r USING(workspace_id,command_id)
        JOIN public.command_result_receipts p USING(workspace_id,command_id)
        WHERE r.device_evidence_id=e.command_evidence_id AND r.resolution_status='DEVICE_CONFIRMED_LATE'
          AND r.resolved_by_user_id='00000000-0000-0000-0000-000000000001'
          AND r.resolved_at IS NOT NULL AND r.resolution_reason='Owner checked relay'
          AND r.reason_code='ACKNOWLEDGED_UNKNOWN' AND r.manual_observation->'value'='false'::jsonb
          AND r.manual_observation->>'source'='MANUAL_OBSERVATION'
          AND e.received_at=p.received_at AND e.payload_digest=p.payload_digest
          AND e.sanitized_payload->'result'=p.result_snapshot->'result'
          AND p.result_snapshot->>'classification'='LATE_TERMINAL';
SELECT last_reported_value IS NULL FROM public.actuator_states
        WHERE (workspace_id,device_id,stream_key)=('00000000-0000-0000-0000-000000000101',
        '00000000-0000-0000-0000-000000000301','fan');
SELECT consumer_cursor=1 FROM public.ingress_slots WHERE broker_slot='command-lab';
