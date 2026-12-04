/* Dữ liệu loss/recovery và contradiction riêng sau source HELLO đã commit của fixture 0034. */
INSERT INTO public.connectivity_transitions(workspace_id,device_id,transition_sequence,connection_generation,
    from_state,to_state,observed_at,transition_id)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),2,1,'ONLINE','OFFLINE','2026-01-01T00:00:00Z',pg_temp.fixture_id(9302)),
       (pg_temp.fixture_id(101),pg_temp.fixture_id(301),3,1,'OFFLINE','ONLINE','2026-01-01T00:00:20Z',pg_temp.fixture_id(9303));

INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT pg_temp.fixture_id(9310+transition_sequence::integer),workspace_id,'device.presence.changed:'||transition_id,
       'device.presence.changed',1,jsonb_build_object('workspaceId',workspace_id,'deviceId',device_id,
           'transitionId',transition_id,'presenceVersion',transition_sequence,'from',from_state,'to',to_state,
           'reason',CASE WHEN transition_sequence=2 THEN 'NORMAL' ELSE 'OTA_MAINTENANCE' END,
           'occurredAt',to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
           'lastSeen',to_char(observed_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
           'maintenanceJobId', CASE WHEN transition_sequence=3 THEN pg_temp.fixture_id(9500) END)
FROM public.connectivity_transitions WHERE transition_sequence IN (2,3);

/* Key không khớp ledger, và webhook projection dùng type riêng không đi qua adapter. */
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
SELECT pg_temp.fixture_id(sample.id),workspace_id,sample.event_key,sample.event_type,1,
    CASE sample.id WHEN 9314 THEN payload||'{"presenceVersion":999}'::jsonb ELSE payload END
FROM public.outbox_events CROSS JOIN (VALUES (9314,'fixture-bad-scope','device.presence.changed'),
    (9315,'fixture-webhook','device.connectivity')) AS sample(id,event_key,event_type)
WHERE outbox_event_id=pg_temp.fixture_id(9312);

/* Launcher IAM cấp quyền rộng hơn cho auth fixture; probe này chỉ giữ quyền đọc cột nguồn. */
REVOKE SELECT,INSERT ON public.audit_events,public.outbox_events,public.outbox_consumptions FROM iot_runtime;
GRANT SELECT (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
ON public.outbox_events TO iot_runtime;
GRANT SELECT (workspace_id,device_id,transition_id,transition_sequence,from_state,to_state,observed_at)
ON public.connectivity_transitions TO iot_runtime;
