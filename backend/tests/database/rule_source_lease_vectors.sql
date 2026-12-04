/* Dùng đúng telemetry do Rust ingest ghi; ledger presence tổng hợp có UUID sort ngược version. */
CREATE ROLE iot_rule_source_worker_fixture NOLOGIN;
CREATE ROLE iot_rule_source_sibling_fixture NOLOGIN;
GRANT EXECUTE ON FUNCTION public.claim_rule_source_fixture_v1(uuid,uuid,text,integer),
    public.lock_rule_source_lease_fixture_v1(uuid,uuid,text,uuid,bigint)
    TO iot_rule_source_worker_fixture,iot_rule_source_sibling_fixture;
\set w 00000000-0000-0000-0000-000000000101
\set d 00000000-0000-0000-0000-000000000301
\set old_presence 00000000-0000-4000-8000-000000000901
\set new_presence 00000000-0000-4000-8000-000000000101
INSERT INTO public.rule_source_worker_scope_fixture VALUES
    ('iot_rule_source_worker_fixture',:'w','THRESHOLD'),('iot_rule_source_worker_fixture',:'w','CONNECTIVITY'),
    ('iot_rule_source_sibling_fixture','00000000-0000-0000-0000-000000000102','THRESHOLD');
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
SELECT outbox_event_id,'RULE_THRESHOLD_SOURCE_FIXTURE',clock_timestamp()-interval '1 day'
    FROM public.outbox_events WHERE event_type='telemetry.stored';
SELECT outbox_event_id AS first FROM public.rule_source_order_fixture
WHERE source_kind='THRESHOLD' ORDER BY first_at,first_id LIMIT 1 \gset
SELECT outbox_event_id AS second FROM public.rule_source_order_fixture
WHERE source_kind='THRESHOLD' ORDER BY first_at,first_id LIMIT 1 OFFSET 1 \gset
SELECT outbox_event_id AS legacy FROM public.rule_source_order_fixture
WHERE source_kind='THRESHOLD' AND claimable IS DISTINCT FROM true \gset
UPDATE public.outbox_consumptions SET available_at=clock_timestamp()-interval '1 minute' WHERE outbox_event_id=:'first';

INSERT INTO public.connectivity_transitions(workspace_id,device_id,transition_sequence,connection_generation,
    from_state,to_state,observed_at,transition_id)
VALUES (:'w',:'d',1,1,'ONLINE','OFFLINE',clock_timestamp()-interval '1 minute','00000000-0000-4000-8000-000000000911'),
       (:'w',:'d',2,1,'OFFLINE','ONLINE',clock_timestamp(),'00000000-0000-4000-8000-000000000912');
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT CASE WHEN transition_sequence=1 THEN :'old_presence'::uuid ELSE :'new_presence'::uuid END,
    workspace_id,'device.presence.changed:'||transition_id,'device.presence.changed',1,
    jsonb_build_object('workspaceId',workspace_id,'deviceId',device_id,'transitionId',transition_id,
        'presenceVersion',transition_sequence,'from',from_state,'to',to_state,'occurredAt',
        to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
FROM public.connectivity_transitions WHERE workspace_id=:'w' AND device_id=:'d';
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at) VALUES
    (:'new_presence','RULE_CONNECTIVITY_SOURCE_FIXTURE',clock_timestamp()-interval '1 day');

SET SESSION AUTHORIZATION iot_rule_source_sibling_fixture;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:source_sibling_scope_denied' ELSE 'FAIL:source_sibling_scope_denied' END;
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN (SELECT event_id=:'first' AND lease_generation=1
    FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:threshold_ledger_not_available_at_order' ELSE 'FAIL:threshold_ledger_not_available_at_order' END;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:source_live_head_blocks_successor' ELSE 'FAIL:source_live_head_blocks_successor' END;
SELECT CASE WHEN public.lock_rule_source_lease_fixture_v1(:'w',:'d','THRESHOLD',:'first',1)
    AND NOT public.lock_rule_source_lease_fixture_v1(:'w',:'d','CONNECTIVITY',:'first',1)
    AND NOT public.lock_rule_source_lease_fixture_v1(:'w','00000000-0000-0000-0000-000000000302','THRESHOLD',:'first',1)
    THEN 'PASS:source_lease_exact_tuple' ELSE 'FAIL:source_lease_exact_tuple' END;
SELECT CASE WHEN (SELECT event_id=:'new_presence' AND lease_generation=1
    FROM public.claim_rule_source_fixture_v1(:'w',:'d','CONNECTIVITY',300))
    THEN 'PASS:presence_known_head_claimed' ELSE 'FAIL:presence_known_head_claimed' END;
RESET SESSION AUTHORIZATION;
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
VALUES (:'old_presence','RULE_CONNECTIVITY_SOURCE_FIXTURE',clock_timestamp());
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN NOT public.lock_rule_source_lease_fixture_v1(:'w',:'d','CONNECTIVITY',:'new_presence',1)
    THEN 'PASS:source_later_predecessor_fences_lease' ELSE 'FAIL:source_later_predecessor_fences_lease' END;
SELECT CASE WHEN (SELECT event_id=:'old_presence' AND lease_generation=1
    FROM public.claim_rule_source_fixture_v1(:'w',:'d','CONNECTIVITY',300))
    THEN 'PASS:presence_version_order_independent' ELSE 'FAIL:presence_version_order_independent' END;
RESET SESSION AUTHORIZATION;

UPDATE public.outbox_consumptions SET lease_until=clock_timestamp()-interval '1 second'
    WHERE outbox_event_id=:'first' AND consumer_code='RULE_THRESHOLD_SOURCE_FIXTURE';
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN NOT public.lock_rule_source_lease_fixture_v1(:'w',:'d','THRESHOLD',:'first',1)
    THEN 'PASS:source_expired_recheck' ELSE 'FAIL:source_expired_recheck' END;
SELECT CASE WHEN (SELECT event_id=:'first' AND lease_generation=2
    FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:source_reclaim_same_head' ELSE 'FAIL:source_reclaim_same_head' END;
SELECT CASE WHEN NOT public.lock_rule_source_lease_fixture_v1(:'w',:'d','THRESHOLD',:'first',1)
    AND public.lock_rule_source_lease_fixture_v1(:'w',:'d','THRESHOLD',:'first',2)
    THEN 'PASS:source_reclaim_fences_stale' ELSE 'FAIL:source_reclaim_fences_stale' END;
RESET SESSION AUTHORIZATION;

-- Test-only terminal update represents an external coordinator, which the candidate never invokes.
UPDATE public.outbox_consumptions SET state='COMPLETED',completed_at=clock_timestamp(),lease_until=NULL
    WHERE outbox_event_id=:'first' AND consumer_code='RULE_THRESHOLD_SOURCE_FIXTURE';
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN (SELECT event_id=:'second' AND lease_generation=1
    FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:terminal_head_unlocks_successor' ELSE 'FAIL:terminal_head_unlocks_successor' END;
RESET SESSION AUTHORIZATION;
UPDATE public.outbox_consumptions SET state='DEAD_LETTER',lease_until=NULL
    WHERE outbox_event_id=:'second' AND consumer_code='RULE_THRESHOLD_SOURCE_FIXTURE';
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:dead_letter_head_blocks' ELSE 'FAIL:dead_letter_head_blocks' END;
RESET SESSION AUTHORIZATION;
UPDATE public.outbox_consumptions SET state='COMPLETED',completed_at=clock_timestamp(),lease_until=NULL
    WHERE consumer_code='RULE_THRESHOLD_SOURCE_FIXTURE' AND outbox_event_id<>:'legacy';
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.claim_rule_source_fixture_v1(:'w',:'d','THRESHOLD',300))
    THEN 'PASS:legacy_head_never_claimed' ELSE 'FAIL:legacy_head_never_claimed' END;
RESET SESSION AUTHORIZATION;
DELETE FROM public.rule_source_worker_scope_fixture WHERE worker_role='iot_rule_source_worker_fixture'
    AND workspace_id=:'w' AND source_kind='CONNECTIVITY';
SET SESSION AUTHORIZATION iot_rule_source_worker_fixture;
SELECT CASE WHEN NOT public.lock_rule_source_lease_fixture_v1(:'w',:'d','CONNECTIVITY',:'old_presence',1)
    THEN 'PASS:source_revoked_scope_denied' ELSE 'FAIL:source_revoked_scope_denied' END;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT state='PENDING' AND lease_generation=0 FROM public.outbox_consumptions WHERE outbox_event_id=:'legacy')
    AND NOT EXISTS(SELECT FROM public.rule_trigger_receipts)
    AND NOT EXISTS(SELECT FROM public.rule_executions)
    THEN 'PASS:source_no_ack_or_admission_effects' ELSE 'FAIL:source_no_ack_or_admission_effects' END;
