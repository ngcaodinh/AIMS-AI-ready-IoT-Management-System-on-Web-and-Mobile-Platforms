/* 023/067: projection riêng trong DB fixture, không thay 0031 hoặc cấp SELECT payload cho runtime. */
CREATE FUNCTION public.read_rule_realtime_outbox_v1(target_workspace uuid, target_event uuid)
RETURNS TABLE(event_id uuid, rule_id uuid, revision bigint, occurred_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH candidate AS (
        SELECT e.*, CASE WHEN (e.payload->>'resourceId') ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                        THEN (e.payload->>'resourceId')::uuid END AS rule_id,
            CASE WHEN (e.payload->>'revision') ~ '^[1-9][0-9]{0,15}$' THEN (e.payload->>'revision')::bigint END AS revision,
            CASE WHEN (e.payload->>'correlationId') ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->>'correlationId')::uuid END AS correlation
        FROM public.outbox_events e
        WHERE e.workspace_id=target_workspace AND e.outbox_event_id=target_event
          AND e.event_type='config.updated' AND e.payload_schema_version=1
    )
    SELECT outbox_event_id, rule_id, revision, created_at FROM candidate
    WHERE rule_id <> '00000000-0000-0000-0000-000000000000'
      AND correlation <> '00000000-0000-0000-0000-000000000000'
      AND revision BETWEEN 1 AND 9007199254740991
      AND event_key='rule:' || rule_id::text || ':' || revision::text
      AND payload=jsonb_build_object('eventId',outbox_event_id,'type','config.updated','workspaceId',workspace_id,
        'resourceId',rule_id,'revision',revision,
        'occurredAt',to_char(created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED'),'correlationId',correlation)
$$;

REVOKE ALL ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,owner_user_id) ON public.rules TO iot_runtime;
REVOKE SELECT ON public.outbox_events FROM iot_runtime;
GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT SELECT (workspace_id,dashboard_id,owner_user_id,lifecycle_status) ON public.dashboards TO iot_runtime;
/* Cùng truy vấn batch legacy còn đối chiếu COMMAND, dù request hiện chỉ có RULE. */
GRANT SELECT (workspace_id,command_id,device_id) ON public.commands TO iot_runtime;
