/* Seed tổng hợp sau platform/domain fixture, không cấp quyền writer cho app. */
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO public.users(user_id,email_normalized,password_hash,account_status,activation_provenance) VALUES
    (pg_temp.fixture_id(3),'command-owner@example.invalid','fixture-no-password','ACTIVE','TEST_FIXTURE'),
    (pg_temp.fixture_id(4),'command-other@example.invalid','fixture-no-password','ACTIVE','TEST_FIXTURE'),
    (pg_temp.fixture_id(5),'command-removed-admin@example.invalid','fixture-no-password','ACTIVE','TEST_FIXTURE');
INSERT INTO public.workspaces(workspace_id,name,created_by_user_id)
VALUES(pg_temp.fixture_id(103),'Archived command fixture',pg_temp.fixture_id(1));
INSERT INTO public.memberships(workspace_id,user_id,role,current_grant_generation) VALUES
    (pg_temp.fixture_id(101),pg_temp.fixture_id(3),'USER',1),
    (pg_temp.fixture_id(101),pg_temp.fixture_id(4),'USER',1),
    (pg_temp.fixture_id(102),pg_temp.fixture_id(4),'USER',1),
    (pg_temp.fixture_id(103),pg_temp.fixture_id(2),'ADMIN',1),
    (pg_temp.fixture_id(103),pg_temp.fixture_id(4),'USER',1),
    (pg_temp.fixture_id(103),pg_temp.fixture_id(5),'ADMIN',1);
INSERT INTO public.membership_grants(workspace_id,user_id,grant_generation)
SELECT workspace_id,user_id,1 FROM public.memberships
WHERE workspace_id=pg_temp.fixture_id(103) OR user_id IN(pg_temp.fixture_id(3),pg_temp.fixture_id(4));
INSERT INTO public.devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,lifecycle_status)
VALUES(pg_temp.fixture_id(331),pg_temp.fixture_id(101),'COMMAND-READ-OWNER',pg_temp.fixture_id(211),pg_temp.fixture_id(3),'Owned command target','ESP32','ACTIVE');
INSERT INTO public.actuator_states(workspace_id,device_id,stream_key,pinned_template_version_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),'fan',pg_temp.fixture_id(211));
INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,value_type,
    boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
SELECT pg_temp.fixture_id(workspace),pg_temp.fixture_id(command),pg_temp.fixture_id(device),'fan','MANUAL',
    pg_temp.fixture_id(actor),'BOOLEAN',true,'2026-01-01T00:00:00Z','2026-01-01T00:00:10Z',0
FROM (VALUES (101,9701,331,1),(101,9702,302,1),(101,9703,303,1),(102,9704,321,2)) AS v(workspace,command,device,actor);
UPDATE public.commands SET state='EXPIRED_BEFORE_DISPATCH',outcome='FAILED',terminal_at=deadline_at,revision=2
WHERE command_id=pg_temp.fixture_id(9701);
UPDATE public.commands SET state='CANCELLED',outcome='FAILED',terminal_at=deadline_at,revision=2
WHERE command_id=pg_temp.fixture_id(9704);
INSERT INTO public.command_evidence(workspace_id,command_evidence_id,command_id,evidence_type,received_at,payload_digest,sanitized_payload)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(9710),pg_temp.fixture_id(9703),'CONFLICTING_RESULT',now(),
    decode(repeat('31',32),'hex'),'{"shape":"fixture-redacted-shape"}');
INSERT INTO public.workspace_idempotency_records
    (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,expires_at,
     state,response_status,sanitized_result,command_id)
SELECT workspace_id,pg_temp.fixture_id(9720),actor_user_id,'fixture-command-create',decode(repeat('11',32),'hex'),
    decode(repeat('22',32),'hex'),admitted_at,admitted_at+interval '24 hours','COMPLETED',202,
    jsonb_build_object('id',command_id,'state','ADMITTED','outcome','PENDING','expiresAt',deadline_at),command_id
FROM public.commands WHERE command_id=pg_temp.fixture_id(9701);
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
VALUES (pg_temp.fixture_id(9730),pg_temp.fixture_id(101),'fixture-command-expiry','command.updated',1,
    jsonb_build_object('resourceId',pg_temp.fixture_id(9701),'revision',2,'occurredAt','2026-01-01T00:00:10Z',
        'data',jsonb_build_object('deviceId',pg_temp.fixture_id(331))));
UPDATE public.workspaces SET status='SUSPENDED' WHERE workspace_id=pg_temp.fixture_id(102);

INSERT INTO public.templates(workspace_id,template_id,name,model,created_by_user_id)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(203),'Archived fan template','ESP32',pg_temp.fixture_id(2));
INSERT INTO public.template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(213),pg_temp.fixture_id(203),1,'Archived fan template','ESP32',pg_temp.fixture_id(2),decode(repeat('03',32),'hex'));
INSERT INTO public.datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(213),'fan','Fan','BOOLEAN','READ_WRITE','STATE');
INSERT INTO public.datastream_capabilities(workspace_id,template_version_id,stream_key,command_type,safe_value)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(213),'fan','SET_VALUE','false');
INSERT INTO public.devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,lifecycle_status)
VALUES(pg_temp.fixture_id(341),pg_temp.fixture_id(103),'COMMAND-ARCHIVE-OWNER',pg_temp.fixture_id(213),pg_temp.fixture_id(4),'Historical command target','ESP32','ACTIVE');
INSERT INTO public.actuator_states(workspace_id,device_id,stream_key,pinned_template_version_id)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(341),'fan',pg_temp.fixture_id(213));
INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,value_type,
    boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
VALUES(pg_temp.fixture_id(103),pg_temp.fixture_id(9705),pg_temp.fixture_id(341),'fan','MANUAL',pg_temp.fixture_id(2),
    'BOOLEAN',true,now()-interval '1 hour',now()-interval '59 minutes 50 seconds',0);
UPDATE public.commands SET state='EXPIRED_BEFORE_DISPATCH',outcome='FAILED',terminal_at=deadline_at,revision=2
WHERE command_id=pg_temp.fixture_id(9705);
UPDATE public.memberships SET status='REMOVED',removed_at=now(),revision=revision+1,authorization_version=authorization_version+1
WHERE workspace_id=pg_temp.fixture_id(103) AND user_id=pg_temp.fixture_id(5);
UPDATE public.membership_grants SET revoked_at=now() WHERE workspace_id=pg_temp.fixture_id(103) AND user_id=pg_temp.fixture_id(5);
UPDATE public.workspaces SET status='SUSPENDED',authorization_version=authorization_version+1 WHERE workspace_id=pg_temp.fixture_id(103);
UPDATE public.workspaces SET status='ARCHIVED',archived_at=now(),authorization_version=authorization_version+1
WHERE workspace_id=pg_temp.fixture_id(103);
