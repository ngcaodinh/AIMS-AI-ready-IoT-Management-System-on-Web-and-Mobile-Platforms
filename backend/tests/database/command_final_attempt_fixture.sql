/* Chạy sau platform/fixture.sql và platform/domain_fixture.sql; caller rollback toàn bộ. */
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO public.ingress_slots
    (broker_slot,producer_role,consumer_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('command-fixture-a','command_producer_a','command_consumer_a',pg_temp.fixture_id(9101),1,
        pg_temp.fixture_id(9102),clock_timestamp()+interval '5 seconds',10,16000),
       ('command-fixture-b','command_producer_b','command_consumer_b',pg_temp.fixture_id(9103),1,
        pg_temp.fixture_id(9104),clock_timestamp()+interval '5 seconds',10,16000);
INSERT INTO public.ingress_issuer_bindings
    (workspace_id,device_id,credential_generation,credential_id,broker_slot,principal,client_id)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,pg_temp.fixture_id(9111),'command-fixture-a','issuer-a','alias-a'),
       (pg_temp.fixture_id(102),pg_temp.fixture_id(321),1,pg_temp.fixture_id(9112),'command-fixture-b','issuer-b','alias-b');
INSERT INTO public.commands (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(501),pg_temp.fixture_id(301),'fan','MANUAL',pg_temp.fixture_id(1),
        'BOOLEAN',true,now(),now()+interval '10 seconds',0,1);
SELECT pg_temp.rejects('command_attempt_immutable_admission_order',
    $$UPDATE public.commands SET admission_order=2 WHERE command_id=pg_temp.fixture_id(501)$$,
    '23514','ck_command_admission_immutable');

/* Ghép đúng command/boot để lỗi chỉ có thể đến từ issuer UUID hoặc slot sai. */
CREATE TEMP VIEW command_attempt_seed AS
SELECT pg_temp.fixture_id(101) AS workspace_id, pg_temp.fixture_id(501) AS command_id,
    pg_temp.fixture_id(301) AS device_id, 'fan'::text AS stream_key, 1::bigint AS admission_order,
    pg_temp.fixture_id(9121) AS attempt_id, pg_temp.fixture_id(9122) AS lease_id,
    'command-fixture-a'::text AS broker_slot, 1::bigint AS broker_term,
    pg_temp.fixture_id(9102) AS broker_incarnation, pg_temp.fixture_id(9123) AS connection_id,
    1::bigint AS connection_generation, 1::bigint AS fence_revision,
    pg_temp.fixture_id(9111) AS credential_id, 1::bigint AS credential_generation,
    'boot-test'::text AS boot_id, clock_timestamp() AS claimed_at;
SELECT pg_temp.rejects('command_attempt_wrong_credential',
    $$INSERT INTO public.command_final_attempts SELECT workspace_id,command_id,device_id,stream_key,
       admission_order,attempt_id,lease_id,broker_slot,broker_term,broker_incarnation,connection_id,
       connection_generation,fence_revision,pg_temp.fixture_id(9112),credential_generation,boot_id,claimed_at
       FROM command_attempt_seed$$,'23503','fk_command_attempt_issuer_scope');
SELECT pg_temp.rejects('command_attempt_wrong_slot',
    $$INSERT INTO public.command_final_attempts SELECT workspace_id,command_id,device_id,stream_key,
       admission_order,attempt_id,lease_id,'command-fixture-b',broker_term,broker_incarnation,connection_id,
       connection_generation,fence_revision,credential_id,credential_generation,boot_id,claimed_at
       FROM command_attempt_seed$$,'23503','fk_command_attempt_issuer_scope');
INSERT INTO public.command_final_attempts SELECT * FROM command_attempt_seed;
SELECT pg_temp.rejects('command_attempt_duplicate_claim',
    $$INSERT INTO public.command_final_attempts SELECT workspace_id,command_id,device_id,stream_key,
       admission_order,pg_temp.fixture_id(9124),lease_id,broker_slot,broker_term,broker_incarnation,connection_id,
       connection_generation,fence_revision,credential_id,credential_generation,boot_id,claimed_at
       FROM command_attempt_seed$$,'23505','command_final_attempts_pkey');
SELECT pg_temp.rejects('command_attempt_issuer_history_retained',
    $$DELETE FROM public.ingress_issuer_bindings WHERE credential_id=pg_temp.fixture_id(9111)$$,
    '23503','fk_command_attempt_issuer_scope');
