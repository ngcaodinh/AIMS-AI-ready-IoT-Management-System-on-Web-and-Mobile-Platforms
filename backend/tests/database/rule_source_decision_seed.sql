/* Nguồn synthetic có pin thật; dùng marker writer trước để tạo envelope/point. */
BEGIN;
/* Mã fixture UUID cố định để oracle không cần đọc ID từ output runtime. */
CREATE FUNCTION pg_temp.source_id(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
    SELECT ('00000000-0000-0000-0000-'||lpad(n::text,12,'0'))::uuid
$$;

UPDATE public.devices SET lifecycle_status='ACTIVE' WHERE device_id=pg_temp.source_id(301);
UPDATE public.device_runtime SET presence_state='OFFLINE' WHERE device_id=pg_temp.source_id(301);
INSERT INTO public.rules(workspace_id,rule_id,owner_user_id,name,lifecycle_status)
SELECT pg_temp.source_id(101),pg_temp.source_id(n),pg_temp.source_id(3),'Source '||n,'DISABLED'
FROM generate_series(711,714) n;

INSERT INTO public.rule_versions(workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,
    condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
SELECT pg_temp.source_id(101),pg_temp.source_id(n-100),pg_temp.source_id(n),1,
    CASE WHEN n=813 THEN 'THRESHOLD' ELSE 'CONNECTIVITY' END,
    CASE WHEN n=813 THEN jsonb_build_object('deviceId',pg_temp.source_id(301),'stream','temperature',
        'operator','GT','value',32,'clearOperator','LTE','clearValue',30,'holdSeconds',2)
    ELSE jsonb_build_object('deviceId',pg_temp.source_id(301),'transition',
        CASE WHEN n=814 THEN 'OFFLINE_TO_ONLINE' ELSE 'ONLINE_TO_OFFLINE' END) END,
    CASE WHEN n=812 THEN '{"op":"AND","children":[{"type":"VALUE","deviceId":"00000000-0000-0000-0000-000000000301","stream":"temperature","operator":"GT","value":95}]}'::jsonb
         WHEN n=814 THEN '{"op":"AND","children":[]}'::jsonb
         ELSE '{"op":"AND","children":[{"type":"DEVICE_STATE","deviceId":"00000000-0000-0000-0000-000000000301","operator":"EQ","value":"ONLINE"}]}'::jsonb END,
    60,'NORMAL','STOP',decode(repeat('42',32),'hex'),1
FROM generate_series(811,814) n;
INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
SELECT pg_temp.source_id(101),pg_temp.source_id(n),0,'WAIT',5,pg_temp.source_id(n+100)
FROM generate_series(811,814) n;
INSERT INTO public.rule_version_references(workspace_id,rule_version_id,reference_path,device_id,template_version_id,stream_key,reference_kind)
SELECT pg_temp.source_id(101),pg_temp.source_id(n),'/trigger',pg_temp.source_id(301),pg_temp.source_id(211),
    CASE WHEN n=813 THEN 'temperature' END,'TRIGGER' FROM generate_series(811,814) n
UNION ALL
SELECT pg_temp.source_id(101),pg_temp.source_id(n),'/conditions/children/0',
    pg_temp.source_id(301),pg_temp.source_id(211),CASE WHEN n=812 THEN 'temperature' END,'CONDITION'
FROM generate_series(811,813) n;
UPDATE public.rules r SET lifecycle_status='ENABLED',active_rule_version_id=v.rule_version_id,
    published_rule_version_id=v.rule_version_id
FROM public.rule_versions v WHERE (r.workspace_id,r.rule_id)=(v.workspace_id,v.rule_id)
    AND r.rule_id BETWEEN pg_temp.source_id(711) AND pg_temp.source_id(714);
INSERT INTO public.rule_runtime(workspace_id,rule_id,active_generation,current_rule_version_id)
SELECT workspace_id,rule_id,4,active_rule_version_id FROM public.rules
WHERE rule_id BETWEEN pg_temp.source_id(711) AND pg_temp.source_id(714);

/* Published version mới có cùng trigger nhưng không được đưa vào active fanout. */
INSERT INTO public.rule_versions(workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,
    condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
SELECT workspace_id,rule_id,pg_temp.source_id(821),2,trigger_type,trigger_config,
    '{"op":"AND","children":[]}',cooldown_seconds,priority,on_failure,decode(repeat('43',32),'hex'),source_draft_revision
FROM public.rule_versions WHERE rule_version_id=pg_temp.source_id(811);
INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
VALUES(pg_temp.source_id(101),pg_temp.source_id(821),0,'WAIT',5,pg_temp.source_id(921));
INSERT INTO public.rule_version_references(workspace_id,rule_version_id,reference_path,device_id,template_version_id,reference_kind)
VALUES(pg_temp.source_id(101),pg_temp.source_id(821),'/trigger',pg_temp.source_id(301),pg_temp.source_id(211),'TRIGGER');
UPDATE public.rules SET published_rule_version_id=pg_temp.source_id(821) WHERE rule_id=pg_temp.source_id(711);

INSERT INTO public.rule_threshold_point_provenance(workspace_id,device_id,envelope_id,point_index,schema_version,classification)
SELECT workspace_id,device_id,envelope_id,point_index,1,'UNUSABLE_MARKER' FROM public.telemetry_points
    WHERE envelope_id=pg_temp.source_id(601);
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT pg_temp.source_id(961),v.workspace_id,'telemetry.stored:'||v.envelope_id,'telemetry.stored',1,
    jsonb_build_object('eventId',pg_temp.source_id(961),'workspaceId',v.workspace_id,'deviceId',v.device_id,'envelopeId',v.envelope_id,
        'bootId',v.boot_id,'messageId',v.message_id,'receivedAt',to_char(v.received_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'pointIds',jsonb_build_array(encode(substring(sha256(uuid_send(v.envelope_id)||int4send(0)) from 1 for 16),'hex')::uuid),
        'eligiblePointIds','[]'::jsonb)
FROM public.telemetry_envelopes v WHERE v.envelope_id=pg_temp.source_id(601);

INSERT INTO public.connectivity_transitions(workspace_id,device_id,transition_sequence,connection_generation,
    from_state,to_state,observed_at,transition_id)
VALUES (pg_temp.source_id(101),pg_temp.source_id(301),1,1,'ONLINE','OFFLINE',date_trunc('milliseconds',clock_timestamp()),pg_temp.source_id(981));
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT pg_temp.source_id(951),workspace_id,'device.presence.changed:'||transition_id,'device.presence.changed',1,
    jsonb_build_object('workspaceId',workspace_id,'deviceId',device_id,'transitionId',transition_id,
        'presenceVersion',transition_sequence,'from',from_state,'to',to_state,'occurredAt',
        to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),'lastSeen',
        to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),'reason','NORMAL',
        'maintenanceJobId',NULL::uuid)
FROM public.connectivity_transitions WHERE transition_id=pg_temp.source_id(981);
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at) VALUES
    (pg_temp.source_id(951),'RULE_CONNECTIVITY_SOURCE_FIXTURE',clock_timestamp());
INSERT INTO public.rule_source_worker_scope_fixture VALUES
    ('iot_runtime',pg_temp.source_id(101),'THRESHOLD'),('iot_runtime',pg_temp.source_id(101),'CONNECTIVITY');
GRANT EXECUTE ON FUNCTION public.claim_rule_source_fixture_v1(uuid,uuid,text,integer),
    public.lock_rule_source_lease_fixture_v1(uuid,uuid,text,uuid,bigint),
    public.freeze_rule_source_fanout_fixture_v1(uuid,uuid,text,uuid,bigint),
    public.settle_rule_source_fixture_v1(uuid,uuid,text,uuid,bigint) TO iot_runtime;
GRANT SELECT ON public.rule_source_target_fixture,public.rule_source_fanout_fixture,public.rule_source_order_fixture TO iot_runtime;
GRANT SELECT (phase,decided_at,generation,source_device_id,source_stream_key,last_sample_point_index,last_sample_envelope_id,last_sample_received_at),
    UPDATE (phase,decision,decided_at,rule_execution_id,reason_code) ON public.rule_trigger_receipts TO iot_runtime;
GRANT SELECT (cooldown_until,cooldown_rule_version_id,cooldown_trigger_key,cooldown_generation) ON public.rule_runtime TO iot_runtime;
GRANT SELECT (transition_id,from_state,to_state,observed_at) ON public.connectivity_transitions TO iot_runtime;
GRANT SELECT (device_id,observed_at) ON public.telemetry_points TO iot_runtime;
GRANT SELECT (workspace_id,device_id,envelope_id,point_index,schema_version,classification)
    ON public.rule_threshold_point_provenance TO iot_runtime;
GRANT SELECT (point_count,boot_id,message_id) ON public.telemetry_envelopes TO iot_runtime;
GRANT SELECT (cooldown_seconds) ON public.rule_versions TO iot_runtime;
GRANT SELECT (runtime_revision), UPDATE (runtime_revision,cooldown_until,cooldown_rule_version_id,
    cooldown_trigger_key,cooldown_generation) ON public.rule_runtime TO iot_runtime;
GRANT SELECT,INSERT,UPDATE ON public.rule_trigger_states TO iot_runtime;
GRANT UPDATE (threshold_disposition,connectivity_skip) ON public.rule_source_target_fixture TO iot_runtime;
GRANT INSERT (phase,episode_id,source_device_id,source_stream_key,first_sample_received_at,first_sample_envelope_id,
    first_sample_point_index,last_sample_received_at,last_sample_envelope_id,last_sample_point_index,
    triggered_at,runtime_revision,generation,cooldown_until,reason_code) ON public.rule_trigger_receipts TO iot_runtime;
COMMIT;
