/* Chỉ chạy trên DB fixture dùng một lần, dưới admin sau platform verify.
 * Nạp platform/fixture.sql và platform/domain_fixture.sql trước cùng session.
 */
CREATE ROLE lifecycle_control LOGIN;
CREATE ROLE lifecycle_producer LOGIN;
CREATE ROLE lifecycle_consumer LOGIN;
GRANT EXECUTE ON FUNCTION public.append_ingress_lifecycle_v1(text,bigint,uuid,uuid,text,bigint,jsonb) TO lifecycle_control;
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO lifecycle_producer;
GRANT EXECUTE ON FUNCTION public.lock_next_ingress_v1(text,bigint,uuid),
    public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint),
    public.stage_ingress_same_boot_hello_v1(text,bigint,uuid,bigint),
    public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO lifecycle_consumer;

-- Assertion trả PASS khi điều kiện đúng, bao gồm readback làm bởi admin fixture.
CREATE FUNCTION pg_temp.lifecycle_assert(test_name text, passed boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF passed IS DISTINCT FROM true THEN RAISE EXCEPTION 'Lifecycle assertion failed: %', test_name; END IF;
    RETURN 'PASS:' || test_name;
END
$$;
-- Param: connection — số synthetic để thay opaque connection của cùng issuer binding.
CREATE FUNCTION pg_temp.lifecycle_binding(connection integer) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
SELECT jsonb_build_object('workspaceId',pg_temp.fixture_id(101),'deviceId',pg_temp.fixture_id(301),
    'credentialId',pg_temp.fixture_id(9101),'credentialGeneration','1',
    'principal','synthetic-00000000-0000-0000-0000-000000000301','clientId','fixture-lifecycle-client',
    'connectionId',pg_temp.fixture_id(connection))
$$;
-- Param: attempt, kind, revision, connection — ID và revision của từng callback tổng hợp.
CREATE FUNCTION pg_temp.lifecycle_append(attempt integer, kind text, revision bigint, connection integer) RETURNS bigint
LANGUAGE sql AS $$
SELECT public.append_ingress_lifecycle_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),
    pg_temp.fixture_id(attempt),kind,revision,pg_temp.lifecycle_binding(connection))
$$;
-- Param: sequence — lifecycle record trong prefix hiện hành của fixture.
CREATE FUNCTION pg_temp.lifecycle_ack(sequence bigint) RETURNS jsonb LANGUAGE sql AS $$
SELECT public.settle_ingress_lifecycle_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),sequence)
$$;
UPDATE public.devices SET firmware_version='1.0',firmware_digest=decode(repeat('aa',32),'hex')
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
INSERT INTO public.device_boot_sessions
    (workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at,last_source_sequence)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),pg_temp.fixture_id(9130)::text,1,1,now(),17);
UPDATE public.device_runtime SET current_boot_id=pg_temp.fixture_id(9130)::text,connection_generation=1,last_seen_at='2026-12-03T00:00:00Z'
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
INSERT INTO public.ingress_slots
    (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('lifecycle-slot','lifecycle_producer','lifecycle_consumer','lifecycle_control',
    pg_temp.fixture_id(9102),1,pg_temp.fixture_id(9100),clock_timestamp()+interval '5 seconds',8,16384);
INSERT INTO public.ingress_issuer_bindings VALUES
    (pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,pg_temp.fixture_id(9101),
     'lifecycle-slot','synthetic-00000000-0000-0000-0000-000000000301','fixture-lifecycle-client');
COMMIT;

SET SESSION AUTHORIZATION lifecycle_control;
SELECT pg_temp.rejects('lifecycle_control_cannot_raw_bind', $$UPDATE public.ingress_issuer_bindings SET client_id='forged'$$,'42501');
SELECT pg_temp.rejects('lifecycle_control_cannot_raw_read_journal', $$SELECT record FROM public.ingress_journal$$,'42501');
SELECT pg_temp.rejects('lifecycle_control_cannot_ack', $$SELECT pg_temp.lifecycle_ack(1)$$,'42501');
SELECT pg_temp.rejects('lifecycle_control_cannot_publish', $$SELECT public.append_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),''::bytea)$$,'42501');
SELECT pg_temp.rejects('lifecycle_foreign_slot_denied', $$SELECT public.append_ingress_lifecycle_v1('foreign-slot',1,pg_temp.fixture_id(9100),pg_temp.fixture_id(9110),'OPEN',1,pg_temp.lifecycle_binding(9120))$$,'42501');
SELECT pg_temp.rejects('lifecycle_foreign_binding_denied', $$SELECT public.append_ingress_lifecycle_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),pg_temp.fixture_id(9110),'OPEN',1,pg_temp.lifecycle_binding(9120)||jsonb_build_object('workspaceId',pg_temp.fixture_id(102)))$$,'42501');
SELECT pg_temp.rejects('lifecycle_mismatched_issuer_denied', $$SELECT public.append_ingress_lifecycle_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),pg_temp.fixture_id(9110),'OPEN',1,pg_temp.lifecycle_binding(9120)||'{"clientId":"forged"}'::jsonb)$$,'42501');
BEGIN;
SET LOCAL synchronous_commit=off;
SELECT pg_temp.lifecycle_assert('lifecycle_open_stages',pg_temp.lifecycle_append(9110,'OPEN',10,9120)=1);
SELECT pg_temp.lifecycle_assert('lifecycle_durable_commit_setting',current_setting('synchronous_commit')='on');
ROLLBACK;
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_rollback_keeps_closed_prefix',
    (SELECT last_sequence=0 FROM public.ingress_slots WHERE broker_slot='lifecycle-slot') AND
    NOT EXISTS(SELECT FROM public.ingress_device_authority) AND
    (SELECT connection_generation=1 FROM public.device_runtime WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301)));
SET SESSION AUTHORIZATION lifecycle_control;
SELECT pg_temp.lifecycle_assert('lifecycle_open_commit',pg_temp.lifecycle_append(9110,'OPEN',10,9120)=1);
SELECT pg_temp.lifecycle_assert('lifecycle_open_replay',pg_temp.lifecycle_append(9110,'OPEN',10,9120)=1);
SELECT pg_temp.rejects('lifecycle_changed_retry_denied',$$SELECT pg_temp.lifecycle_append(9110,'OPEN',11,9120)$$,'23505');
SELECT pg_temp.lifecycle_assert('lifecycle_replacement_open',pg_temp.lifecycle_append(9111,'OPEN',11,9121)=2);
SELECT pg_temp.rejects('lifecycle_connection_id_reuse_denied',$$SELECT pg_temp.lifecycle_append(9112,'OPEN',12,9120)$$,'23505');
SELECT pg_temp.lifecycle_assert('lifecycle_stale_close_appended',pg_temp.lifecycle_append(9112,'CLOSE',12,9120)=3);
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_stale_close_keeps_replacement',
    (SELECT fence_revision=11 AND binding->>'connectionId'=pg_temp.fixture_id(9121)::text
            AND connection_generation=3 FROM public.ingress_device_authority) AND
    (SELECT lifecycle_applied=false FROM public.ingress_journal WHERE sequence=3));
SELECT pg_temp.lifecycle_assert('lifecycle_open_preserves_boot_and_does_not_mark_ready',
    (SELECT runtime.current_boot_id=boot.boot_id AND boot.last_source_sequence=17
         AND runtime.connection_generation=3 AND boot.connection_generation=1
         AND runtime.presence_state='ONLINE' AND runtime.last_seen_at='2026-12-03T00:00:00Z'
     FROM public.device_runtime runtime JOIN public.device_boot_sessions boot USING (workspace_id,device_id)
     WHERE runtime.workspace_id=pg_temp.fixture_id(101) AND runtime.device_id=pg_temp.fixture_id(301)
        AND boot.boot_id=runtime.current_boot_id));
SET SESSION AUTHORIZATION lifecycle_producer;
SELECT pg_temp.rejects('lifecycle_producer_cannot_open',$$SELECT pg_temp.lifecycle_append(9113,'OPEN',13,9122)$$,'42501');
SELECT pg_temp.rejects('lifecycle_producer_cannot_settle',$$SELECT pg_temp.lifecycle_ack(1)$$,'42501');
SET SESSION AUTHORIZATION lifecycle_consumer;
SELECT pg_temp.rejects('lifecycle_consumer_cannot_close',$$SELECT pg_temp.lifecycle_append(9113,'CLOSE',13,9121)$$,'42501');
SELECT pg_temp.rejects('lifecycle_consumer_cannot_skip_prefix',$$SELECT pg_temp.lifecycle_ack(2)$$,'22023');
SELECT pg_temp.rejects('lifecycle_generic_consumer_cannot_relabel',$$SELECT public.decide_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),1,'REJECTED','STALE_AUTHORITY')$$,'23514','ck_ingress_lifecycle_decision');
BEGIN;
SELECT pg_temp.lifecycle_assert('lifecycle_first_read_uses_committed_effect',
    eligible AND record->>'type'='OPEN' AND record->>'fenceRevision'='10')
FROM public.lock_next_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100));
SELECT pg_temp.lifecycle_assert('lifecycle_ack_staged',pg_temp.lifecycle_ack(1)->>'cursor'='1');
ROLLBACK;
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_ack_rollback_keeps_cursor',
    (SELECT consumer_cursor=0 FROM public.ingress_slots WHERE broker_slot='lifecycle-slot') AND
    (SELECT decision IS NULL FROM public.ingress_journal WHERE sequence=1));
SET SESSION AUTHORIZATION lifecycle_consumer;
SELECT pg_temp.lifecycle_assert('lifecycle_ack_applied',pg_temp.lifecycle_ack(1)->>'reason'='ACCEPTED_LIFECYCLE');
SELECT pg_temp.lifecycle_assert('lifecycle_ack_replay',pg_temp.lifecycle_ack(1)->>'cursor'='1');
SELECT pg_temp.lifecycle_assert('lifecycle_ack_replacement',pg_temp.lifecycle_ack(2)->>'decision'='ADMITTED');
SELECT pg_temp.lifecycle_assert('lifecycle_ack_stale_close',pg_temp.lifecycle_ack(3)->>'reason'='STALE_AUTHORITY');
RESET SESSION AUTHORIZATION;
-- Param: attempt, model — sinh HELLO cùng boot, giữ nguyên receivedAt của journal.
CREATE FUNCTION pg_temp.lifecycle_hello(attempt integer, model text) RETURNS bytea LANGUAGE sql AS $$
SELECT convert_to(jsonb_build_object('schemaVersion',1,'type','INGRESS','appendId',pg_temp.fixture_id(attempt),
    'binding',pg_temp.lifecycle_binding(9121),'topic','iot/v1/devices/'||pg_temp.fixture_id(301)||'/hello',
    'qos',1,'retain',false,'receivedAt',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'payloadBase64',translate(encode(convert_to(jsonb_build_object('bootId',pg_temp.fixture_id(9130),
        'model',model,'firmwareVersion','1.0','firmwareDigest',repeat('aa',32),
        'templateVersion',pg_temp.fixture_id(211),'clockStatus','UNSYNCED')::text,'UTF8'),'base64'),chr(10),''))::text,'UTF8')
$$;
-- Param: sequence — gọi consumer stage trên prefix hiện hành.
CREATE FUNCTION pg_temp.lifecycle_hello_stage(sequence bigint) RETURNS jsonb LANGUAGE sql AS $$
SELECT public.stage_ingress_same_boot_hello_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),sequence)
$$;
SET SESSION AUTHORIZATION lifecycle_producer;
SELECT pg_temp.rejects('lifecycle_hello_producer_cannot_stage',$$SELECT pg_temp.lifecycle_hello_stage(4)$$,'42501');
SELECT pg_temp.lifecycle_assert('lifecycle_hello_append_current',
    public.append_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),pg_temp.lifecycle_hello(9131,'ESP32'))=4);
SELECT pg_temp.lifecycle_assert('lifecycle_hello_append_duplicate',
    public.append_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),pg_temp.lifecycle_hello(9132,'ESP32'))=5);
SELECT pg_temp.lifecycle_assert('lifecycle_hello_append_wrong_model',
    public.append_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),pg_temp.lifecycle_hello(9133,'wrong'))=6);
SET SESSION AUTHORIZATION lifecycle_consumer;
BEGIN;
SELECT pg_temp.lifecycle_assert('lifecycle_hello_stages_unsynced',pg_temp.lifecycle_hello_stage(4)->>'reason'='APPLIED');
ROLLBACK;
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_hello_rollback_restores_boot_time_and_cursor',
    (SELECT consumer_cursor=3 FROM public.ingress_slots WHERE broker_slot='lifecycle-slot') AND
    (SELECT connection_generation=1 AND last_source_sequence=17 FROM public.device_boot_sessions WHERE boot_id=pg_temp.fixture_id(9130)::text) AND
    (SELECT last_seen_at='2026-12-03T00:00:00Z' FROM public.device_runtime WHERE device_id=pg_temp.fixture_id(301)));
SET SESSION AUTHORIZATION lifecycle_consumer;
SELECT pg_temp.lifecycle_assert('lifecycle_hello_commits_unsynced',pg_temp.lifecycle_hello_stage(4)->>'reason'='APPLIED');
SELECT pg_temp.lifecycle_assert('lifecycle_hello_duplicate_acks_without_activity',pg_temp.lifecycle_hello_stage(5)->>'reason'='DUPLICATE');
SELECT pg_temp.lifecycle_assert('lifecycle_hello_mismatched_metadata_unresolved',pg_temp.lifecycle_hello_stage(6) IS NULL);
SELECT pg_temp.lifecycle_assert('lifecycle_hello_rejection_can_settle_invalid_payload',
    public.decide_ingress_v1('lifecycle-slot',1,pg_temp.fixture_id(9100),6,'REJECTED','INVALID_PAYLOAD')->>'cursor'='6');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_hello_preserves_frontier_and_original_time',
    (SELECT connection_generation=3 AND last_source_sequence=17 FROM public.device_boot_sessions WHERE boot_id=pg_temp.fixture_id(9130)::text) AND
    (SELECT runtime.last_seen_at=(journal.record->>'receivedAt')::timestamptz AND runtime.presence_state='ONLINE'
     FROM public.device_runtime runtime CROSS JOIN public.ingress_journal journal
     WHERE runtime.device_id=pg_temp.fixture_id(301) AND journal.sequence=4) AND
    (SELECT revision=1 FROM public.devices WHERE device_id=pg_temp.fixture_id(301)) AND
    NOT EXISTS (SELECT 1 FROM public.outbox_events WHERE event_type='device.presence.changed'));
SET SESSION AUTHORIZATION lifecycle_control;
SELECT pg_temp.lifecycle_assert('lifecycle_current_close',pg_temp.lifecycle_append(9113,'CLOSE',13,9121)=7);
RESET SESSION AUTHORIZATION;
SELECT pg_temp.lifecycle_assert('lifecycle_current_close_clears_binding',
    (SELECT binding IS NULL AND connection_generation IS NULL AND fence_revision=13 FROM public.ingress_device_authority));
SET SESSION AUTHORIZATION lifecycle_consumer;
SELECT pg_temp.lifecycle_assert('lifecycle_closed_binding_ack',pg_temp.lifecycle_ack(7)->>'reason'='ACCEPTED_LIFECYCLE');
RESET SESSION AUTHORIZATION;
UPDATE public.ingress_slots SET lease_until=clock_timestamp();
SET SESSION AUTHORIZATION lifecycle_control;
SELECT pg_temp.rejects('lifecycle_expired_lease_closed',$$SELECT pg_temp.lifecycle_append(9114,'OPEN',14,9122)$$,'42501');
RESET SESSION AUTHORIZATION;
