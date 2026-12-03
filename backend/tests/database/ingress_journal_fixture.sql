/* Chỉ chạy trên fixture PostgreSQL dùng một lần, dưới admin sau platform verify.
 * Nạp platform/fixture.sql và platform/domain_fixture.sql trong cùng session trước.
 * SET SESSION AUTHORIZATION kiểm tra cả privilege lẫn binding theo login.
 */
CREATE ROLE ingress_fixture_producer LOGIN;
CREATE ROLE ingress_fixture_consumer LOGIN;
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO ingress_fixture_producer;
GRANT EXECUTE ON FUNCTION public.lock_next_ingress_v1(text,bigint,uuid),
    public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO ingress_fixture_consumer;
GRANT UPDATE (last_seen_at) ON public.device_runtime TO ingress_fixture_consumer;
GRANT SELECT (workspace_id, device_id) ON public.device_runtime TO ingress_fixture_consumer;

-- Assertion trả PASS cho điều kiện đúng và làm dừng fixture khi sai/NULL.
CREATE FUNCTION pg_temp.assert_true(test_name text, passed boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF passed IS DISTINCT FROM true THEN RAISE EXCEPTION 'Fixture assertion failed: %', test_name; END IF;
    RETURN 'PASS:' || test_name;
END
$$;

CREATE FUNCTION pg_temp.ingress_incarnation() RETURNS uuid LANGUAGE sql IMMUTABLE
AS $$ SELECT '00000000-0000-0000-0000-000000004721'::uuid $$;
CREATE FUNCTION pg_temp.ingress_binding() RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
SELECT jsonb_build_object('workspaceId','00000000-0000-0000-0000-000000000101',
    'deviceId','00000000-0000-0000-0000-000000000301','credentialGeneration','1',
    'credentialId','00000000-0000-0000-0000-000000004722',
    'principal','synthetic-00000000-0000-0000-0000-000000000301',
    'clientId','fixture-client','connectionId','00000000-0000-0000-0000-000000004723')
$$;
CREATE FUNCTION pg_temp.ingress_attempt(attempt_id uuid, payload text DEFAULT 'e30=')
RETURNS bytea LANGUAGE sql IMMUTABLE AS $$
SELECT convert_to(jsonb_build_object('schemaVersion',1,'type','INGRESS','appendId',attempt_id,
    'binding',pg_temp.ingress_binding(),'topic','iot/v1/devices/00000000-0000-0000-0000-000000000301/heartbeat',
    'qos',1,'retain',false,'receivedAt','2026-12-03T00:00:00Z','payloadBase64',payload)::text,'UTF8')
$$;
INSERT INTO public.ingress_slots (broker_slot,producer_role,consumer_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('fixture-slot','ingress_fixture_producer','ingress_fixture_consumer',pg_temp.fixture_id(4724),1,pg_temp.ingress_incarnation(),clock_timestamp()+interval '5 seconds',2,4096);
INSERT INTO public.ingress_device_authority
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'fixture-slot',1,pg_temp.ingress_incarnation(),1,pg_temp.ingress_binding());
COMMIT;

SET SESSION AUTHORIZATION ingress_fixture_producer;
BEGIN;
SET LOCAL synchronous_commit = off;
SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4725))) AS first \gset
SELECT pg_temp.assert_true('ingress_append_sequence', :first = 1 AND current_setting('synchronous_commit') = 'on');
ROLLBACK;
SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4726))) AS first \gset
SELECT pg_temp.assert_true('ingress_rollback_reuses_sequence', :first = 1);
SELECT pg_temp.assert_true('ingress_exact_retry', public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4726))) = 1);
SELECT pg_temp.rejects('ingress_conflicting_retry', $$SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4726),'W10='))$$,'23505');
SELECT pg_temp.rejects('ingress_foreign_slot_producer', $$SELECT public.append_ingress_v1('foreign-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4727)))$$,'42501');
SELECT pg_temp.rejects('ingress_foreign_workspace_binding', $$SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),convert_to(replace(convert_from(pg_temp.ingress_attempt(pg_temp.fixture_id(4727)),'UTF8'),'00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000102'),'UTF8'))$$,'42501');
SELECT pg_temp.rejects('ingress_producer_raw_update', $$UPDATE public.ingress_journal SET decision='ADMITTED'$$,'42501');
SELECT pg_temp.rejects('ingress_producer_cannot_ack', $$SELECT public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),1,'ADMITTED','APPLIED')$$,'42501');
SELECT pg_temp.assert_true('ingress_append_next', public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4727))) = 2);
SELECT pg_temp.rejects('ingress_slot_record_limit', $$SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4728)))$$,'54000');

SET SESSION AUTHORIZATION ingress_fixture_consumer;
BEGIN;
SELECT pg_temp.assert_true('ingress_first_eligible', eligible AND record->'recordKey'->>'sequence' = '1')
FROM public.lock_next_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation());
UPDATE public.device_runtime SET last_seen_at='2026-12-03T00:00:00Z'
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
SELECT pg_temp.assert_true('ingress_ack_staged', public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),1,'ADMITTED','APPLIED')->>'cursor' = '1');
ROLLBACK;
RESET SESSION AUTHORIZATION;
SELECT pg_temp.assert_true('ingress_rollback_effect_and_cursor',
    (SELECT consumer_cursor = 0 FROM public.ingress_slots WHERE broker_slot='fixture-slot') AND
    (SELECT decision IS NULL FROM public.ingress_journal WHERE sequence=1) AND
    NOT EXISTS (SELECT 1 FROM public.device_runtime WHERE last_seen_at='2026-12-03T00:00:00Z'));

SET SESSION AUTHORIZATION ingress_fixture_consumer;
SELECT pg_temp.rejects('ingress_consumer_raw_read', $$SELECT record FROM public.ingress_journal$$,'42501');
SELECT pg_temp.rejects('ingress_consumer_raw_write', $$INSERT INTO public.ingress_journal DEFAULT VALUES$$,'42501');
SELECT pg_temp.rejects('ingress_consumer_cannot_append', $$SELECT public.append_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),pg_temp.ingress_attempt(pg_temp.fixture_id(4728)))$$,'42501');
SELECT pg_temp.rejects('ingress_consumer_foreign_slot', $$SELECT public.lock_next_ingress_v1('foreign-slot',1,pg_temp.ingress_incarnation())$$,'42501');
SELECT pg_temp.rejects('ingress_gap_unresolved', $$SELECT public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),2,'ADMITTED','APPLIED')$$,'22023');
BEGIN;
SELECT pg_temp.assert_true('ingress_first_still_eligible', eligible)
FROM public.lock_next_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation());
UPDATE public.device_runtime SET last_seen_at='2026-12-03T00:00:00Z'
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
SELECT pg_temp.assert_true('ingress_ack_commits', public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),1,'ADMITTED','APPLIED')->>'cursor' = '1');
COMMIT;
SELECT pg_temp.assert_true('ingress_unchanged_ack_replay', public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),1,'ADMITTED','APPLIED')->>'cursor' = '1');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.assert_true('ingress_committed_effect_and_cursor',
    (SELECT consumer_cursor = 1 FROM public.ingress_slots WHERE broker_slot='fixture-slot') AND
    (SELECT decision = 'ADMITTED' FROM public.ingress_journal WHERE sequence=1) AND
    EXISTS (SELECT 1 FROM public.device_runtime WHERE last_seen_at='2026-12-03T00:00:00Z'));
UPDATE public.ingress_device_authority SET binding=NULL,fence_revision=2;
SET SESSION AUTHORIZATION ingress_fixture_consumer;
SELECT pg_temp.assert_true('ingress_closed_binding', NOT eligible)
FROM public.lock_next_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation());
SELECT pg_temp.rejects('ingress_closed_binding_cannot_admit', $$SELECT public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),2,'ADMITTED','APPLIED')$$,'42501');
SELECT pg_temp.assert_true('ingress_stale_decision', public.decide_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation(),2,'REJECTED','STALE_AUTHORITY')->>'cursor' = '2');
RESET SESSION AUTHORIZATION;
UPDATE public.ingress_slots SET lease_until=clock_timestamp();
SET SESSION AUTHORIZATION ingress_fixture_consumer;
SELECT pg_temp.rejects('ingress_expired_lease', $$SELECT public.lock_next_ingress_v1('fixture-slot',1,pg_temp.ingress_incarnation())$$,'42501');
RESET SESSION AUTHORIZATION;
