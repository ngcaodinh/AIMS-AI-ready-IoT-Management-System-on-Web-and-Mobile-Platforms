/* Thêm transition current mới và predecessor telemetry tới fanout sau frontier. */
BEGIN;
UPDATE public.device_runtime SET presence_state='ONLINE',last_seen_at=clock_timestamp()
    WHERE workspace_id='00000000-0000-0000-0000-000000000101' AND device_id='00000000-0000-0000-0000-000000000301';
INSERT INTO public.connectivity_transitions(workspace_id,device_id,transition_sequence,connection_generation,
    from_state,to_state,observed_at,transition_id)
VALUES ('00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000301',
    2,1,'OFFLINE','ONLINE',date_trunc('milliseconds',clock_timestamp()),'00000000-0000-0000-0000-000000000982');
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT '00000000-0000-0000-0000-000000000952',workspace_id,'device.presence.changed:'||transition_id,'device.presence.changed',1,
    jsonb_build_object('workspaceId',workspace_id,'deviceId',device_id,'transitionId',transition_id,'presenceVersion',transition_sequence,
        'from',from_state,'to',to_state,'occurredAt',to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'lastSeen',to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),'reason','NORMAL','maintenanceJobId',NULL::uuid)
FROM public.connectivity_transitions WHERE transition_id='00000000-0000-0000-0000-000000000982';
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at) VALUES
    ('00000000-0000-0000-0000-000000000952','RULE_CONNECTIVITY_SOURCE_FIXTURE',clock_timestamp()),
    ('00000000-0000-0000-0000-000000000961','RULE_THRESHOLD_SOURCE_FIXTURE',clock_timestamp());
COMMIT;
