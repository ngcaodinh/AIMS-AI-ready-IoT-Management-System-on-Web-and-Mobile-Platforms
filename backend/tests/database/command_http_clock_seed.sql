/* Apply after the GET/replay seed in the same disposable seed transaction. */
INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),1,'command-http-fixture',decode(repeat('73',32),'hex'),'ACTIVE');
INSERT INTO public.ingress_slots
    (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES('command-http-fixture','command_http_producer','command_http_consumer','command_http_control',pg_temp.fixture_id(9801),1,
    pg_temp.fixture_id(9802),now()+interval '30 seconds',16,16000);
INSERT INTO public.ingress_issuer_bindings
    (workspace_id,device_id,credential_generation,credential_id,broker_slot,principal,client_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),1,pg_temp.fixture_id(9803),'command-http-fixture',
    'command-http-fixture','command-http-client');
INSERT INTO public.ingress_device_authority
    (workspace_id,device_id,broker_slot,term,incarnation,fence_revision,binding,connection_generation)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),'command-http-fixture',1,pg_temp.fixture_id(9802),1,
    jsonb_build_object('workspaceId',pg_temp.fixture_id(101),'deviceId',pg_temp.fixture_id(331),
        'credentialId',pg_temp.fixture_id(9803),'credentialGeneration','1','principal','command-http-fixture',
        'clientId','command-http-client','connectionId',pg_temp.fixture_id(9804)),1);
INSERT INTO public.device_boot_sessions
    (workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),pg_temp.fixture_id(9805)::text,1,1,now());
UPDATE public.device_runtime SET current_boot_id=pg_temp.fixture_id(9805)::text,connection_generation=1,last_seen_at=clock_timestamp()
WHERE (workspace_id,device_id)=(pg_temp.fixture_id(101),pg_temp.fixture_id(331));
INSERT INTO command_lab.profile
    (workspace_id,device_id,broker_slot,issuer_login,claimant_login,issuer_id,max_age_ms,max_uncertainty_ms)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),'command-http-fixture',
    'iot_command_lab_issuer','iot_command_lab_claim',pg_temp.fixture_id(9812),2000,100);
