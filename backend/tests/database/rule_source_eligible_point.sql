/* Ghi classification và nguồn nội bộ cho điểm GOOD synthetic đã lưu. */
INSERT INTO public.rule_threshold_point_provenance(workspace_id,device_id,envelope_id,point_index,schema_version,classification)
SELECT workspace_id,device_id,envelope_id,point_index,1,'ELIGIBLE' FROM public.telemetry_points
WHERE envelope_id='FIXTURE_ENVELOPE';

WITH events AS (
    INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
    SELECT 'FIXTURE_EVENT',v.workspace_id,'telemetry.stored:'||v.envelope_id,'telemetry.stored',1,
        jsonb_build_object('eventId','FIXTURE_EVENT','workspaceId',v.workspace_id,'deviceId',v.device_id,
            'envelopeId',v.envelope_id,'bootId',v.boot_id,'messageId',v.message_id,
            'receivedAt',to_char(v.received_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
            'pointIds',jsonb_build_array(p.id),'eligiblePointIds',jsonb_build_array(p.id))
    FROM public.telemetry_envelopes v
    CROSS JOIN LATERAL (SELECT encode(substring(sha256(uuid_send(v.envelope_id)||int4send(0)) from 1 for 16),'hex')::uuid AS id) p
    WHERE v.envelope_id='FIXTURE_ENVELOPE'
    RETURNING outbox_event_id
)
INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
SELECT outbox_event_id,'RULE_THRESHOLD_SOURCE_FIXTURE',clock_timestamp() FROM events;
