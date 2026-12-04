/* Extend the owned GET seed before COMMIT. No Command writer or raw snapshot grants. */
GRANT SELECT (workspace_id,user_id,route_key,key_digest,request_digest,admitted_at,expires_at,
    state,response_status,command_id) ON public.workspace_idempotency_records TO iot_repository_probe;
GRANT SELECT (actor_user_id) ON public.commands TO iot_repository_probe;

INSERT INTO public.device_runtime(workspace_id,device_id,presence_state,last_seen_at)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(331),'ONLINE',clock_timestamp());

INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
SELECT pg_temp.fixture_id(101),pg_temp.fixture_id(9780),pg_temp.fixture_id(331),'fan','MANUAL',
    pg_temp.fixture_id(3),'BOOLEAN',true,t,t+interval '10 seconds',0
FROM (SELECT clock_timestamp()-interval '2 minutes' AS t) AS instant;

INSERT INTO public.workspace_idempotency_records
    (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,
     expires_at,state,response_status,sanitized_result,command_id)
SELECT c.workspace_id,pg_temp.fixture_id(v.record),c.actor_user_id,
    'POST /api/v1/devices/00000000-0000-0000-0000-000000000331/commands',
    sha256(convert_to(v.intent_key,'UTF8')),
    sha256(convert_to('{"params":{"key":"fan","value":true},"type":"SET_VALUE"}','UTF8')),
    c.admitted_at,c.admitted_at+interval '24 hours',v.state,v.status,NULL,c.command_id
FROM public.commands c
CROSS JOIN (VALUES (9781,'replay-intent-0001','COMPLETED',202),(9782,'incomplete-intent-0001','IN_PROGRESS',NULL))
    AS v(record,intent_key,state,status)
WHERE c.command_id=pg_temp.fixture_id(9780);

UPDATE public.commands SET state='EXPIRED_BEFORE_DISPATCH',outcome='FAILED',terminal_at=deadline_at,revision=2
WHERE command_id=pg_temp.fixture_id(9780);

INSERT INTO public.workspace_idempotency_records
    (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,
     expires_at,state,response_status,sanitized_result,command_id)
SELECT c.workspace_id,pg_temp.fixture_id(9783),c.actor_user_id,
    'POST /api/v1/devices/00000000-0000-0000-0000-000000000331/commands',
    sha256(convert_to('expired-intent-0001','UTF8')),
    sha256(convert_to('{"params":{"key":"fan","value":true},"type":"SET_VALUE"}','UTF8')),
    c.admitted_at,c.admitted_at+interval '24 hours','COMPLETED',202,NULL,c.command_id
FROM public.commands c WHERE c.command_id=pg_temp.fixture_id(9701);
