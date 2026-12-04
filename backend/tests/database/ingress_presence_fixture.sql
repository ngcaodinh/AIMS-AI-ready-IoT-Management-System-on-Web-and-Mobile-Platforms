/* Fixture dùng một lần, dưới admin sau platform verify.
 * Nạp platform/fixture.sql và platform/domain_fixture.sql trong cùng session trước.
 */
CREATE ROLE presence_control LOGIN;
CREATE ROLE presence_producer LOGIN;
CREATE ROLE presence_consumer LOGIN;
GRANT EXECUTE ON FUNCTION public.append_ingress_lifecycle_v1(text,bigint,uuid,uuid,text,bigint,jsonb) TO presence_control;
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO presence_producer;
GRANT EXECUTE ON FUNCTION public.stage_ingress_presence_v1(text,bigint,uuid,bigint),
    public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint),
    public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO presence_consumer;

-- Assertion không chấp nhận điều kiện NULL.
CREATE FUNCTION pg_temp.presence_assert(test_name text, passed boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF passed IS DISTINCT FROM true THEN RAISE EXCEPTION 'Presence assertion failed: %', test_name; END IF;
    RETURN 'PASS:' || test_name;
END
$$;
-- Param: connection — connection ID của credential cố định trong fixture.
CREATE FUNCTION pg_temp.presence_binding(connection integer) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
SELECT jsonb_build_object('workspaceId',pg_temp.fixture_id(101),'deviceId',pg_temp.fixture_id(301),
    'credentialId',pg_temp.fixture_id(9201),'credentialGeneration','1',
    'principal','synthetic-00000000-0000-0000-0000-000000000301','clientId','presence-fixture-client',
    'connectionId',pg_temp.fixture_id(connection))
$$;
-- Param: connection — mỗi OPEN trong fixture cấp generation mới và một record.
CREATE FUNCTION pg_temp.presence_open(connection integer) RETURNS bigint LANGUAGE sql AS $$
SELECT public.append_ingress_lifecycle_v1('presence-slot',1,pg_temp.fixture_id(9200),
    pg_temp.fixture_id(connection),'OPEN',connection,pg_temp.presence_binding(connection))
$$;
-- Param: attempt, connection, topic, boot, seq, clock_value, seen — wire giả lập callback đã xác thực.
CREATE FUNCTION pg_temp.presence_append(attempt integer, connection integer, topic text, boot integer,
    seq bigint DEFAULT NULL, clock_value text DEFAULT 'UNSYNCED', seen timestamptz DEFAULT clock_timestamp())
RETURNS bigint LANGUAGE sql AS $$
SELECT public.append_ingress_v1('presence-slot',1,pg_temp.fixture_id(9200),convert_to(jsonb_build_object(
    'schemaVersion',1,'type','INGRESS','appendId',pg_temp.fixture_id(attempt),'binding',pg_temp.presence_binding(connection),
    'topic','iot/v1/devices/'||pg_temp.fixture_id(301)||'/'||topic,'qos',1,'retain',false,
    'receivedAt',to_char(seen AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'payloadBase64',translate(encode(convert_to((jsonb_build_object('bootId',pg_temp.fixture_id(boot),
        'clockStatus',clock_value) || CASE WHEN topic='hello' THEN jsonb_build_object(
        'model','ESP32','firmwareVersion','1.0','firmwareDigest',repeat('aa',32),'templateVersion',pg_temp.fixture_id(211))
        ELSE jsonb_build_object('seq',seq) END)::text,'UTF8'),'base64'),chr(10),''))::text,'UTF8'))
$$;
-- Param: sequence — thao tác đối với head đã commit; các wrapper giữ role của caller.
CREATE FUNCTION pg_temp.presence_stage(sequence bigint) RETURNS jsonb LANGUAGE sql AS $$
SELECT public.stage_ingress_presence_v1('presence-slot',1,pg_temp.fixture_id(9200),sequence)
$$;
CREATE FUNCTION pg_temp.presence_lifecycle(sequence bigint) RETURNS jsonb LANGUAGE sql AS $$
SELECT public.settle_ingress_lifecycle_v1('presence-slot',1,pg_temp.fixture_id(9200),sequence)
$$;
CREATE FUNCTION pg_temp.presence_reject(sequence bigint) RETURNS jsonb LANGUAGE sql AS $$
SELECT public.decide_ingress_v1('presence-slot',1,pg_temp.fixture_id(9200),sequence,'REJECTED','INVALID_PAYLOAD')
$$;
UPDATE public.devices SET firmware_version='1.0',firmware_digest=decode(repeat('aa',32),'hex')
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
UPDATE public.device_runtime SET presence_state='UNKNOWN'
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
INSERT INTO public.ingress_slots
    (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('presence-slot','presence_producer','presence_consumer','presence_control',pg_temp.fixture_id(9202),
    1,pg_temp.fixture_id(9200),clock_timestamp()+interval '5 seconds',30,32000);
INSERT INTO public.ingress_issuer_bindings VALUES
    (pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,pg_temp.fixture_id(9201),'presence-slot',
     'synthetic-00000000-0000-0000-0000-000000000301','presence-fixture-client');
ALTER TABLE public.outbox_events ADD CONSTRAINT fixture_presence_outbox_fault CHECK (event_type <> 'device.presence.changed');
COMMIT;

SET SESSION AUTHORIZATION presence_control;
SELECT pg_temp.presence_assert('presence_initial_open',pg_temp.presence_open(9210)=1);
SELECT pg_temp.rejects('presence_control_cannot_stage',$$SELECT pg_temp.presence_stage(1)$$,'42501');
SET SESSION AUTHORIZATION presence_producer;
SELECT pg_temp.rejects('presence_producer_cannot_stage',$$SELECT pg_temp.presence_stage(1)$$,'42501');
SELECT pg_temp.presence_assert('presence_heartbeat_before_hello_append',pg_temp.presence_append(9230,9210,'heartbeat',9220,0)=2);
SELECT pg_temp.presence_assert('presence_initial_hello_append',pg_temp.presence_append(9231,9210,'hello',9220)=3);
SET SESSION AUTHORIZATION presence_consumer;
SELECT pg_temp.rejects('presence_consumer_cannot_write_runtime',$$UPDATE public.device_runtime SET presence_state='ONLINE'$$,'42501');
SELECT pg_temp.rejects('presence_consumer_cannot_write_outbox',$$INSERT INTO public.outbox_events DEFAULT VALUES$$,'42501');
SELECT pg_temp.presence_assert('presence_open_ack',pg_temp.presence_lifecycle(1)->>'cursor'='1');
SELECT pg_temp.presence_assert('presence_heartbeat_before_hello_unresolved',pg_temp.presence_stage(2) IS NULL);
SELECT pg_temp.presence_assert('presence_heartbeat_before_hello_rejected',pg_temp.presence_reject(2)->>'cursor'='2');
SELECT pg_temp.rejects('presence_outbox_fault_rolls_back',$$SELECT pg_temp.presence_stage(3)$$,'23514','fixture_presence_outbox_fault');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.presence_assert('presence_rollback_restores_boot_runtime_cursor',
    (SELECT consumer_cursor=2 FROM public.ingress_slots WHERE broker_slot='presence-slot') AND
    (SELECT presence_state='UNKNOWN' AND current_boot_id IS NULL AND last_seen_at IS NULL
        FROM public.device_runtime WHERE device_id=pg_temp.fixture_id(301)) AND
    NOT EXISTS (SELECT FROM public.device_boot_sessions WHERE boot_id=pg_temp.fixture_id(9220)::text) AND
    NOT EXISTS (SELECT FROM public.connectivity_transitions) AND
    NOT EXISTS (SELECT FROM public.outbox_events WHERE event_type='device.presence.changed'));
ALTER TABLE public.outbox_events DROP CONSTRAINT fixture_presence_outbox_fault;
SET SESSION AUTHORIZATION presence_consumer;
SELECT pg_temp.presence_assert('presence_first_online_committed',pg_temp.presence_stage(3)->>'reason'='APPLIED');
SELECT pg_temp.presence_assert('presence_same_record_reconciliation',
    public.decide_ingress_v1('presence-slot',1,pg_temp.fixture_id(9200),3,'ADMITTED','APPLIED')->>'cursor'='3');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.presence_assert('presence_one_joined_transition_outbox_cursor',
    (SELECT count(*)=1 FROM public.connectivity_transitions t
        JOIN public.outbox_events o ON o.workspace_id=t.workspace_id AND o.payload->>'transitionId'=t.transition_id::text
        JOIN public.device_runtime r ON (r.workspace_id,r.device_id)=(t.workspace_id,t.device_id)
        JOIN public.ingress_journal j ON j.broker_slot='presence-slot' AND j.sequence=3 AND j.decision='ADMITTED'
        JOIN public.ingress_slots s ON s.broker_slot=j.broker_slot AND s.consumer_cursor=3
        WHERE t.transition_sequence=1 AND t.from_state='UNKNOWN' AND t.to_state='ONLINE'
            AND o.event_type='device.presence.changed' AND o.payload_schema_version=1 AND o.payload->>'presenceVersion'='1'
            AND o.payload->>'from'='UNKNOWN' AND o.payload->>'to'='ONLINE' AND o.payload->>'reason'='NORMAL'
            AND r.presence_state='ONLINE' AND r.last_seen_at=(j.record->>'receivedAt')::timestamptz
            AND t.observed_at=r.last_seen_at AND (o.payload->>'lastSeen')::timestamptz=r.last_seen_at));
SELECT pg_temp.rejects('presence_unknown_offline_denied',$$INSERT INTO public.connectivity_transitions
    (workspace_id,device_id,transition_sequence,connection_generation,from_state,to_state,observed_at)
    VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),2,1,'UNKNOWN','OFFLINE',now())$$,'23514','connectivity_transitions_from_state_check');
SELECT pg_temp.rejects('presence_duplicate_transition_id_denied',$$INSERT INTO public.connectivity_transitions
    (workspace_id,device_id,transition_sequence,connection_generation,from_state,to_state,observed_at,transition_id)
    SELECT workspace_id,device_id,2,connection_generation,'ONLINE','OFFLINE',now(),transition_id
    FROM public.connectivity_transitions$$,'23505','connectivity_transitions_transition_id_key');
SET SESSION AUTHORIZATION presence_producer;
SELECT pg_temp.presence_assert('presence_first_heartbeat_append',pg_temp.presence_append(9232,9210,'heartbeat',9220,0)=4);
SELECT pg_temp.presence_assert('presence_duplicate_heartbeat_append',pg_temp.presence_append(9233,9210,'heartbeat',9220,0)=5);
SELECT pg_temp.presence_assert('presence_unapproved_clock_append',pg_temp.presence_append(9234,9210,'heartbeat',9220,1,'SYNCED')=6);
SET SESSION AUTHORIZATION presence_consumer;
SELECT pg_temp.presence_assert('presence_heartbeat_zero_accepted',pg_temp.presence_stage(4)->>'reason'='APPLIED');
SELECT pg_temp.presence_assert('presence_duplicate_heartbeat_no_refresh',pg_temp.presence_stage(5)->>'reason'='DUPLICATE');
SELECT pg_temp.presence_assert('presence_unapproved_clock_not_admitted',pg_temp.presence_stage(6) IS NULL);
SELECT pg_temp.presence_assert('presence_clock_reject_ack',pg_temp.presence_reject(6)->>'cursor'='6');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.presence_assert('presence_heartbeat_frontier_and_time_are_independent',
    (SELECT last_heartbeat_sequence=0 AND last_source_sequence IS NULL
        FROM public.device_boot_sessions WHERE boot_id=pg_temp.fixture_id(9220)::text) AND
    (SELECT r.last_seen_at=(j.record->>'receivedAt')::timestamptz FROM public.device_runtime r
        CROSS JOIN public.ingress_journal j WHERE r.device_id=pg_temp.fixture_id(301) AND j.sequence=4));
SET SESSION AUTHORIZATION presence_control;
SELECT pg_temp.presence_assert('presence_replacement_open',pg_temp.presence_open(9211)=7);
SET SESSION AUTHORIZATION presence_producer;
SELECT pg_temp.presence_assert('presence_reconnect_hello_append',pg_temp.presence_append(9235,9211,'hello',9220)=8);
SELECT pg_temp.presence_assert('presence_reconnect_repeat_heartbeat_append',pg_temp.presence_append(9236,9211,'heartbeat',9220,0)=9);
SET SESSION AUTHORIZATION presence_consumer;
SELECT pg_temp.presence_assert('presence_reconnect_open_ack',pg_temp.presence_lifecycle(7)->>'cursor'='7');
SELECT pg_temp.presence_assert('presence_same_boot_reconnect_hello',pg_temp.presence_stage(8)->>'reason'='APPLIED');
SELECT pg_temp.presence_assert('presence_same_boot_keeps_heartbeat_frontier',pg_temp.presence_stage(9)->>'reason'='DUPLICATE');
SET SESSION AUTHORIZATION presence_control;
SELECT pg_temp.presence_assert('presence_reboot_open',pg_temp.presence_open(9212)=10);
SET SESSION AUTHORIZATION presence_producer;
SELECT pg_temp.presence_assert('presence_new_boot_hello_append',pg_temp.presence_append(9237,9212,'hello',9221)=11);
SELECT pg_temp.presence_assert('presence_retired_boot_hello_append',pg_temp.presence_append(9238,9212,'hello',9220)=12);
SELECT pg_temp.presence_assert('presence_new_boot_heartbeat_append',pg_temp.presence_append(9239,9212,'heartbeat',9221,0)=13);
SET SESSION AUTHORIZATION presence_consumer;
SELECT pg_temp.presence_assert('presence_reboot_open_ack',pg_temp.presence_lifecycle(10)->>'cursor'='10');
SELECT pg_temp.presence_assert('presence_new_boot_hello',pg_temp.presence_stage(11)->>'reason'='APPLIED');
SELECT pg_temp.presence_assert('presence_retired_boot_cannot_reopen',pg_temp.presence_stage(12) IS NULL);
SELECT pg_temp.presence_assert('presence_retired_boot_rejection_ack',pg_temp.presence_reject(12)->>'cursor'='12');
SELECT pg_temp.presence_assert('presence_new_boot_heartbeat_frontier_starts_empty',pg_temp.presence_stage(13)->>'reason'='APPLIED');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.presence_assert('presence_reboot_preserves_online_and_config_revision',
    (SELECT runtime.presence_state='ONLINE' AND runtime.current_boot_id=pg_temp.fixture_id(9221)::text
         AND device.revision=1 AND device.lifecycle_status='ACTIVE'
         FROM public.device_runtime runtime JOIN public.devices device USING (workspace_id,device_id)
         WHERE runtime.device_id=pg_temp.fixture_id(301)) AND
    (SELECT retired_at IS NOT NULL FROM public.device_boot_sessions WHERE boot_id=pg_temp.fixture_id(9220)::text) AND
    (SELECT count(*)=1 FROM public.connectivity_transitions) AND
    (SELECT count(*)=1 FROM public.outbox_events WHERE event_type='device.presence.changed') AND
    (SELECT consumer_cursor=13 FROM public.ingress_slots WHERE broker_slot='presence-slot'));
SET SESSION AUTHORIZATION presence_producer;
SELECT pg_temp.presence_assert('presence_concurrent_heartbeat_queued',pg_temp.presence_append(9240,9212,'heartbeat',9221,1)=14);
RESET SESSION AUTHORIZATION;
