/* Load after the platform/domain seed in the owned Command fixture. */
INSERT INTO public.ingress_slots
    (broker_slot,producer_role,consumer_role,control_role,consumer_id,term,incarnation,lease_until,record_limit,byte_limit)
VALUES ('command-lab','command_producer','command_consumer','command_control',pg_temp.fixture_id(9801),1,
        pg_temp.fixture_id(9802),now()+interval '1 minute',10,16000);
INSERT INTO public.ingress_issuer_bindings
    (workspace_id,device_id,credential_generation,credential_id,broker_slot,principal,client_id)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,pg_temp.fixture_id(9803),'command-lab',
        'synthetic-'||pg_temp.fixture_id(301),'command-lab-device');
INSERT INTO public.ingress_device_authority
    (workspace_id,device_id,broker_slot,term,incarnation,fence_revision,binding,connection_generation)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'command-lab',1,pg_temp.fixture_id(9802),1,
        jsonb_build_object('workspaceId',pg_temp.fixture_id(101),'deviceId',pg_temp.fixture_id(301),
            'credentialId',pg_temp.fixture_id(9803),'credentialGeneration','1',
            'principal','synthetic-'||pg_temp.fixture_id(301),'clientId','command-lab-device',
            'connectionId',pg_temp.fixture_id(9804)),1);
INSERT INTO public.device_boot_sessions
    (workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),pg_temp.fixture_id(9805)::text,1,1,now());
UPDATE public.device_runtime SET current_boot_id=pg_temp.fixture_id(9805)::text,
    connection_generation=1,last_seen_at=now()
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301);
INSERT INTO public.sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
VALUES(pg_temp.fixture_id(9806),pg_temp.fixture_id(1),decode(repeat('6a',32),'hex'),
    pg_temp.fixture_id(9807),false,'ANDROID',now(),now()+interval '24 hours');

UPDATE public.actuator_states SET last_admission_order=1,manual_epoch=1
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301) AND stream_key='fan';
INSERT INTO public.commands (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(9808),pg_temp.fixture_id(301),'fan','MANUAL',pg_temp.fixture_id(1),
    'BOOLEAN',true,date_trunc('milliseconds',now()),date_trunc('milliseconds',now())+interval '10 seconds',1,1);
INSERT INTO public.audit_events(audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,
    correlation_id,client_type,resource_type,resource_id,reason_code)
VALUES(pg_temp.fixture_id(9809),pg_temp.fixture_id(101),pg_temp.fixture_id(1),pg_temp.fixture_id(9806),
    'COMMAND_ADMITTED','SUCCESS',pg_temp.fixture_id(9810),'ANDROID','COMMAND',pg_temp.fixture_id(9808)::text,'COMMAND_ADMITTED');
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
VALUES(pg_temp.fixture_id(9811),pg_temp.fixture_id(101),'COMMAND_DISPATCH_REQUESTED:'||pg_temp.fixture_id(9808),
    'COMMAND_DISPATCH_REQUESTED',1,jsonb_build_object('commandId',pg_temp.fixture_id(9808),'correlationId',pg_temp.fixture_id(9810)));
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
VALUES(pg_temp.fixture_id(9811),'COMMAND_DISPATCH',now());
INSERT INTO public.commands (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot,admission_order)
VALUES (pg_temp.fixture_id(102),pg_temp.fixture_id(9814),pg_temp.fixture_id(321),'fan','MANUAL',pg_temp.fixture_id(2),
    'BOOLEAN',true,now(),now()+interval '10 seconds',0,1);
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
VALUES(pg_temp.fixture_id(9813),pg_temp.fixture_id(102),'COMMAND_DISPATCH_REQUESTED:'||pg_temp.fixture_id(9814),
    'COMMAND_DISPATCH_REQUESTED',1,jsonb_build_object('commandId',pg_temp.fixture_id(9814),'correlationId',pg_temp.fixture_id(9815)));
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
VALUES(pg_temp.fixture_id(9813),'COMMAND_DISPATCH',now());
INSERT INTO command_lab.profile VALUES
    (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'command-lab','iot_command_lab_issuer','iot_command_lab_claim',
     pg_temp.fixture_id(9812),2000,100);
COMMIT;
