/* Chỉ runner sở hữu chạy bằng admin trên database disposable. */
CREATE ROLE iot_revoke_control_fixture NOLOGIN;
CREATE ROLE iot_revoke_consumer_fixture NOLOGIN;
CREATE ROLE iot_revoke_sibling_fixture NOLOGIN;
GRANT EXECUTE ON FUNCTION public.claim_device_revoke_fixture_v1(text,bigint,uuid,uuid,uuid,uuid,bigint)
    TO iot_revoke_control_fixture,iot_revoke_sibling_fixture;
GRANT EXECUTE ON FUNCTION public.record_device_revoke_receipt_fixture_v1(text,bigint,uuid,uuid,uuid,uuid,bigint,integer,jsonb)
    TO iot_revoke_consumer_fixture,iot_revoke_sibling_fixture;

\set w 00000000-0000-0000-0000-000000000101
\set d 00000000-0000-0000-0000-000000000301
\set i 00000000-0000-4000-8000-000000000072
\set c 00000000-0000-4000-8000-000000000073
\set cn 00000000-0000-4000-8000-000000000074
SELECT device_operation_id AS op FROM public.device_operations WHERE device_id=:'d' \gset
UPDATE public.ingress_slots SET control_role='iot_revoke_control_fixture',consumer_role='iot_revoke_consumer_fixture'
    WHERE broker_slot='suspend-fixture';
INSERT INTO public.ingress_issuer_bindings(workspace_id,device_id,credential_generation,credential_id,broker_slot,principal,client_id)
VALUES (:'w',:'d',1,:'c','suspend-fixture','suspend-fixture-'||:'d','synthetic-client-id');
INSERT INTO public.ingress_device_authority(workspace_id,device_id,broker_slot,term,incarnation,fence_revision,binding,connection_generation)
VALUES (:'w',:'d','suspend-fixture',1,:'i',8,jsonb_build_object('workspaceId',:'w','deviceId',:'d','credentialId',:'c',
    'credentialGeneration','1','principal','suspend-fixture-'||:'d','clientId','synthetic-client-id','connectionId',:'cn'),1);

SET SESSION AUTHORIZATION iot_revoke_sibling_fixture;
SELECT CASE WHEN (public.claim_device_revoke_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1)).attempt_number IS NULL
    THEN 'PASS:sibling_control_denied' ELSE 'FAIL:sibling_control_denied' END;
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION iot_revoke_control_fixture;
SELECT CASE WHEN (public.claim_device_revoke_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1)).attempt_number=1
    THEN 'PASS:first_claim' ELSE 'FAIL:first_claim' END;
SELECT CASE WHEN (public.claim_device_revoke_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1)).attempt_number IS NULL
    THEN 'PASS:crash_retains_live_lease' ELSE 'FAIL:crash_retains_live_lease' END;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT state='PENDING' AND settled_at IS NULL FROM public.device_operations WHERE device_operation_id=:'op')
    AND (SELECT credential_state='REVOCATION_PENDING' FROM public.device_credentials WHERE device_id=:'d')
    THEN 'PASS:broker_down_remains_pending' ELSE 'FAIL:broker_down_remains_pending' END;

-- Chỉ lab tạo thời gian hết hạn và kết quả đóng cửa sổ; đây không phải broker readback.
UPDATE public.device_revoke_attempt_fixture SET lease_until=clock_timestamp()-interval '1 second' WHERE operation_id=:'op';
UPDATE public.device_operations SET intent_at=clock_timestamp()-interval '31 seconds' WHERE device_operation_id=:'op';
UPDATE public.ingress_device_authority SET binding=NULL,connection_generation=NULL,fence_revision=9 WHERE device_id=:'d';
SET SESSION AUTHORIZATION iot_revoke_control_fixture;
SELECT CASE WHEN (public.claim_device_revoke_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1)).attempt_number=2
    THEN 'PASS:expired_claim_reacquired_same_fence' ELSE 'FAIL:expired_claim_reacquired_same_fence' END;
RESET SESSION AUTHORIZATION;
SELECT jsonb_build_object('schemaVersion',1,'type','CONSUMER_REVOKE_RECEIPT','consumerId',
    '00000000-0000-4000-8000-000000000071','workspaceId',:'w','deviceId',:'d','operationId',:'op',
    'credentialId',:'c','credentialGeneration','1','fenceRevision','9')::text AS proof \gset

SET SESSION AUTHORIZATION iot_revoke_sibling_fixture;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:sibling_consumer_denied' ELSE 'FAIL:sibling_consumer_denied' END;
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION iot_revoke_consumer_fixture;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,1,:'proof')
    THEN 'PASS:stale_attempt_denied' ELSE 'FAIL:stale_attempt_denied' END;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,
    (:'proof')::jsonb || '{"credentialGeneration":"2"}')
    THEN 'PASS:wrong_generation_denied' ELSE 'FAIL:wrong_generation_denied' END;
SELECT CASE WHEN public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:durable_receipt' ELSE 'FAIL:durable_receipt' END;
SELECT CASE WHEN public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:duplicate_durable_receipt' ELSE 'FAIL:duplicate_durable_receipt' END;
RESET SESSION AUTHORIZATION;
UPDATE public.devices SET lifecycle_epoch=lifecycle_epoch+1 WHERE device_id=:'d';
SET SESSION AUTHORIZATION iot_revoke_consumer_fixture;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:stale_lifecycle_epoch_denied' ELSE 'FAIL:stale_lifecycle_epoch_denied' END;
RESET SESSION AUTHORIZATION;
UPDATE public.devices SET lifecycle_epoch=lifecycle_epoch-1 WHERE device_id=:'d';
UPDATE public.workspaces SET status='SUSPENDED' WHERE workspace_id=:'w';
SET SESSION AUTHORIZATION iot_revoke_consumer_fixture;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:workspace_revoke_denied' ELSE 'FAIL:workspace_revoke_denied' END;
RESET SESSION AUTHORIZATION;
UPDATE public.ingress_slots SET consumer_role='iot_revoke_sibling_fixture' WHERE broker_slot='suspend-fixture';
SET SESSION AUTHORIZATION iot_revoke_consumer_fixture;
SELECT CASE WHEN NOT public.record_device_revoke_receipt_fixture_v1('suspend-fixture',1,:'i',:'w',:'d',:'op',1,2,:'proof')
    THEN 'PASS:revoked_consumer_denied' ELSE 'FAIL:revoked_consumer_denied' END;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT count(*)=2 AND count(consumer_receipt)=1 FROM public.device_revoke_attempt_fixture)
    AND (SELECT credential_state='REVOCATION_PENDING' AND revoked_at IS NULL FROM public.device_credentials WHERE device_id=:'d')
    AND (SELECT state='PENDING' AND settled_at IS NULL FROM public.device_operations WHERE device_operation_id=:'op')
    THEN 'PASS:no_broker_settlement' ELSE 'FAIL:no_broker_settlement' END;
