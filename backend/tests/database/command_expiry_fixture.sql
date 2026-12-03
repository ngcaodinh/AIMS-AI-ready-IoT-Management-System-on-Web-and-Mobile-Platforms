/* Nạp fixture.sql và domain_fixture.sql trước; login test được tạo riêng.
 * Quyền chỉ dùng trong DB fixture; không cấu hình worker hoặc password.
 */
INSERT INTO public.commands (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,value_type,
    boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(9500+n),pg_temp.fixture_id(300+n),
    'fan','MANUAL',pg_temp.fixture_id(1),'BOOLEAN',true,instant,instant+interval '10 seconds',0
FROM generate_series(1,4) n
CROSS JOIN LATERAL (SELECT clock_timestamp() + CASE WHEN n=2 THEN interval '1 hour' ELSE interval '-1 minute' END AS instant) t;
INSERT INTO public.workspace_idempotency_records
    (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,expires_at,
     state,response_status,sanitized_result,command_id)
SELECT workspace_id,pg_temp.fixture_id(9511),actor_user_id,'fixture-command-create',
    decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),admitted_at,admitted_at+interval '24 hours',
    'COMPLETED',202,jsonb_build_object('id',command_id,'state',state,'outcome',outcome,'expiresAt',deadline_at),command_id
FROM public.commands WHERE workspace_id=pg_temp.fixture_id(101) AND command_id=pg_temp.fixture_id(9501);
UPDATE public.actuator_states SET last_reported_value='false',last_reported_at=clock_timestamp(),reported_source='TELEMETRY'
WHERE workspace_id=pg_temp.fixture_id(101) AND device_id=pg_temp.fixture_id(301) AND stream_key='fan';
ALTER TABLE public.outbox_events ADD CONSTRAINT fixture_command_expiry_outbox
CHECK (event_type <> 'command.updated' OR payload->>'resourceId' <> '00000000-0000-0000-0000-000000009504');
GRANT SELECT (workspace_id) ON public.workspaces TO iot_command_expiry_fixture;
GRANT UPDATE (workspace_id) ON public.workspaces TO iot_command_expiry_fixture;
GRANT SELECT (workspace_id,device_id) ON public.devices TO iot_command_expiry_fixture;
GRANT UPDATE (updated_at) ON public.devices TO iot_command_expiry_fixture;
GRANT SELECT (workspace_id,device_id,stream_key,last_reported_value,reported_source)
    ON public.actuator_states TO iot_command_expiry_fixture;
GRANT UPDATE (last_reported_at) ON public.actuator_states TO iot_command_expiry_fixture;
GRANT SELECT (workspace_id,command_id,device_id,stream_key,origin_type,state,outcome,admitted_at,deadline_at,
    dispatch_intent_at,terminal_at,revision,boolean_value) ON public.commands TO iot_command_expiry_fixture;
GRANT SELECT (workspace_id,command_id,response_status,sanitized_result) ON public.workspace_idempotency_records
    TO iot_command_expiry_fixture;
GRANT SELECT (workspace_id,command_id) ON public.command_result_receipts,public.command_evidence,public.command_resolutions
    TO iot_command_expiry_fixture;
GRANT UPDATE (state,outcome,dispatch_intent_at,terminal_at,revision) ON public.commands TO iot_command_expiry_fixture;
GRANT INSERT (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
    ON public.outbox_events TO iot_command_expiry_fixture;
GRANT SELECT (outbox_event_id,workspace_id,event_key) ON public.outbox_events TO iot_command_expiry_fixture;
GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid,uuid) TO iot_command_expiry_fixture;
COMMIT;
