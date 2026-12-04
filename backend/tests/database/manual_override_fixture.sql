/* Nạp fixture.sql và domain_fixture.sql trước khi dựng role test này. */
INSERT INTO public.rule_version_actions
    (workspace_id,rule_version_id,action_position,action_type,target_device_id,target_template_version_id,target_stream_key,target_value)
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(801),pos,'SET_VALUE',pg_temp.fixture_id(device),pg_temp.fixture_id(211),'fan','false'
FROM (VALUES (1,301),(2,301),(3,302)) AS v(pos,device);
INSERT INTO public.rule_runtime (workspace_id,rule_id,active_generation,current_rule_version_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(701),1,pg_temp.fixture_id(801));
INSERT INTO public.rule_executions
    (workspace_id,rule_execution_id,rule_id,rule_version_id,trigger_key,state,admitted_at,deadline_at,owner_user_id_snapshot)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(9601),pg_temp.fixture_id(701),pg_temp.fixture_id(801),
    'manual-override-fixture','RUNNING',now(),now()+interval '15 minutes',pg_temp.fixture_id(1));
INSERT INTO public.execution_actuator_snapshots
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(9601),pg_temp.fixture_id(device),'fan',0 FROM (VALUES (301),(302)) AS v(device);
INSERT INTO public.action_executions
    (workspace_id,rule_execution_id,action_position,action_execution_id,rule_version_id,state)
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(9601),pos,pg_temp.fixture_id(9600+pos),pg_temp.fixture_id(801),state
FROM (VALUES (1,'READY'),(2,'BLOCKED'),(3,'READY')) AS v(pos,state);
INSERT INTO public.action_jobs (workspace_id,rule_execution_id,action_position,state,due_at,lease_until,lease_generation)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(9601),1,'READY',now(),now()+interval '10 seconds',1);
INSERT INTO public.commands
    (workspace_id,command_id,device_id,stream_key,origin_type,action_execution_id,value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(cmd),pg_temp.fixture_id(device),'fan','AUTOMATION',pg_temp.fixture_id(action),
    'BOOLEAN',false,now(),now()+interval '10s',0
FROM (VALUES (9610,301,9601),(9620,302,9603)) AS v(cmd,device,action);

INSERT INTO public.sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
VALUES(pg_temp.fixture_id(9630),pg_temp.fixture_id(1),decode(repeat('4a',32),'hex'),
       pg_temp.fixture_id(9631),false,'ANDROID',now(),now()+interval '24 hours');
ALTER TABLE public.audit_events ADD CONSTRAINT fixture_reject_command_audit
    CHECK (correlation_id <> '00000000-0000-0000-0000-000000009699');
GRANT SELECT (user_id,account_status,must_change_password), UPDATE (user_id) ON public.users TO iot_manual_override_fixture;
GRANT SELECT (session_id,user_id,auth_context_id,limited,client_type,token_digest,revoked_at,expires_at),
    UPDATE (session_id) ON public.sessions TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,status,authorization_version), UPDATE (workspace_id)
    ON public.workspaces TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,user_id,status,role,authorization_version,current_grant_generation),
    UPDATE (user_id) ON public.memberships TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,user_id,grant_generation,revoked_at),
    UPDATE (user_id) ON public.membership_grants TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,device_id,owner_user_id,lifecycle_status), UPDATE (updated_at)
    ON public.devices TO iot_manual_override_fixture;
GRANT SELECT, UPDATE (manual_epoch,last_admission_order) ON public.actuator_states TO iot_manual_override_fixture;
GRANT SELECT, INSERT, UPDATE (state,outcome,dispatch_intent_at,terminal_at,revision) ON public.commands TO iot_manual_override_fixture;
GRANT SELECT, INSERT ON public.workspace_idempotency_records TO iot_manual_override_fixture;
GRANT SELECT, INSERT ON public.outbox_events TO iot_manual_override_fixture;
GRANT SELECT, INSERT, UPDATE ON public.outbox_consumptions TO iot_manual_override_fixture;
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,correlation_id,
    client_type,resource_type,resource_id,reason_code,redacted_diff) ON public.audit_events TO iot_manual_override_fixture;
GRANT SELECT ON public.rule_version_actions, public.execution_actuator_snapshots TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,rule_id), UPDATE (active_generation) ON public.rule_runtime TO iot_manual_override_fixture;
GRANT SELECT (workspace_id,rule_execution_id), UPDATE (next_action_position) ON public.rule_executions TO iot_manual_override_fixture;
GRANT SELECT, UPDATE (state,ended_at,reason_code) ON public.action_executions TO iot_manual_override_fixture;
GRANT SELECT, UPDATE (state,lease_until,lease_generation) ON public.action_jobs TO iot_manual_override_fixture;
GRANT EXECUTE ON FUNCTION public.claim_outbox(text,integer,integer),public.complete_outbox(uuid,text,bigint) TO iot_manual_override_fixture;
GRANT EXECUTE ON FUNCTION public.assert_stream_value(public.datastream_definitions,jsonb,boolean) TO iot_manual_override_fixture;
GRANT SELECT ON public.datastream_definitions,public.datastream_capabilities,public.datastream_enum_values TO iot_manual_override_fixture;
GRANT SELECT (template_version_id) ON public.devices TO iot_manual_override_fixture;
COMMIT;
