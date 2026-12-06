/* Chiếu invalidation Event/Notification/Execution v1 từ outbox đã commit.
 * Runtime không cần SELECT payload thô. Socket vẫn kiểm session/authority và object policy trước mỗi frame.
 */
-- Kiểm resource theo tenant và actor lấy từ session đã xác thực tại endpoint socket.
CREATE FUNCTION public.can_read_batch2b_realtime_v1(w uuid,actor uuid,role text,kind text,resource uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE kind
      WHEN 'EXECUTION' THEN EXISTS (
        SELECT FROM public.rule_executions e JOIN public.rules r USING(workspace_id,rule_id)
        JOIN public.rule_execution_snapshots s USING(workspace_id,rule_execution_id)
        WHERE e.workspace_id=w AND e.rule_execution_id=resource AND r.owner_user_id=actor
          AND e.history_revision IS NOT NULL AND s.trigger_snapshot IS NOT NULL
          AND e.admitted_at>=clock_timestamp()-interval '30 days')
      WHEN 'EVENT' THEN EXISTS (
        SELECT FROM public.events e LEFT JOIN public.devices d ON (d.workspace_id,d.device_id)=(e.workspace_id,e.source_device_id)
        LEFT JOIN public.rules r ON (r.workspace_id,r.rule_id)=(e.workspace_id,e.source_rule_id)
        WHERE e.workspace_id=w AND e.event_id=resource AND e.wire_event_type IS NOT NULL
          AND e.wire_payload_digest IS NOT NULL AND CASE WHEN e.source_device_id IS NOT NULL
            THEN d.device_id IS NOT NULL AND (role='ADMIN' OR d.owner_user_id=actor)
            ELSE r.owner_user_id=actor END)
      WHEN 'NOTIFICATION' THEN EXISTS (
        SELECT FROM public.notifications n
        LEFT JOIN public.events e ON (e.workspace_id,e.event_id)=(n.workspace_id,n.event_id)
        LEFT JOIN public.devices d ON (d.workspace_id,d.device_id)=(e.workspace_id,e.source_device_id)
        LEFT JOIN public.rules r ON (r.workspace_id,r.rule_id)=(e.workspace_id,e.source_rule_id)
        LEFT JOIN public.devices target_device ON (target_device.workspace_id,target_device.device_id)=(n.workspace_id,n.target_device_id)
        LEFT JOIN public.rule_executions target_run ON (target_run.workspace_id,target_run.rule_execution_id)
            =(n.workspace_id,n.target_rule_execution_id)
        LEFT JOIN public.rules target_rule ON (target_rule.workspace_id,target_rule.rule_id)=(target_run.workspace_id,target_run.rule_id)
        WHERE n.workspace_id=w AND n.notification_id=resource AND n.recipient_user_id=actor
          AND (n.kind='PUSH_TEST' OR (n.kind='EVENT' AND e.wire_payload_digest IS NOT NULL
            AND CASE WHEN e.source_device_id IS NOT NULL THEN d.device_id IS NOT NULL AND (role='ADMIN' OR d.owner_user_id=actor)
              ELSE r.owner_user_id=actor END
            AND CASE n.target_type WHEN 'EVENT' THEN true
              WHEN 'DEVICE' THEN target_device.device_id IS NOT NULL AND (role='ADMIN' OR target_device.owner_user_id=actor)
              WHEN 'EXECUTION' THEN target_rule.owner_user_id=actor ELSE false END)))
      ELSE false END
$$;

-- Dùng event key chính xác, tenant và resource authority; chỉ map metadata cần refetch, bỏ recipient routing.
CREATE FUNCTION public.read_batch2b_realtime_outbox_v1(w uuid,occurrence uuid)
RETURNS TABLE(event_id uuid,event_type text,resource_id text,revision text,created_at timestamptz,occurred_at text,data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH entry AS (
      SELECT o.*,CASE WHEN o.event_type='NOTIFICATION_READ' THEN o.payload->>'notificationId'
                 ELSE o.payload->>'resourceId' END AS resource_key
      FROM public.outbox_events o WHERE o.workspace_id=w AND o.outbox_event_id=occurrence
        AND o.payload_schema_version=1 AND o.payload->>'workspaceId'=w::text
    )
    SELECT o.outbox_event_id,o.event_type,e.event_id::text,o.payload->>'revision',o.created_at,
      o.payload->>'occurredAt',jsonb_build_object('state',o.payload->'data'->'state')
    FROM entry o JOIN public.events e ON e.workspace_id=w AND e.event_id::text=o.resource_key
    WHERE o.event_type='event.updated' AND o.payload->>'eventId'=occurrence::text
      AND o.event_key='event:'||e.event_id||':'||(o.payload->>'revision')
    UNION ALL
    SELECT o.outbox_event_id,o.event_type,e.rule_execution_id::text,o.payload->>'revision',o.created_at,
      o.payload->>'occurredAt',jsonb_build_object('ruleId',e.rule_id)
    FROM entry o JOIN public.rule_executions e ON e.workspace_id=w AND e.rule_execution_id::text=o.resource_key
    WHERE o.event_type='execution.updated' AND o.payload->>'eventId'=occurrence::text
      AND o.event_key='execution:'||e.rule_execution_id||':'||(o.payload->>'revision')
    UNION ALL
    SELECT o.outbox_event_id,'notification.created',n.notification_id::text,'1',o.created_at,
      o.payload->>'occurredAt',jsonb_build_object('schemaVersion',1,'notificationId',n.notification_id,
        'eventId',n.event_id,'kind',n.kind)
    FROM entry o JOIN public.notifications n ON n.workspace_id=w AND n.notification_id::text=o.resource_key
    WHERE o.event_type='notification.created' AND n.kind='EVENT' AND n.event_id IS NOT NULL
      AND o.payload->>'eventId'=occurrence::text AND o.event_key='notification-created:'||n.notification_id
      AND o.payload->'data'->>'recipientId'=n.recipient_user_id::text
    UNION ALL
    SELECT o.outbox_event_id,'notification.updated',n.notification_id::text,'2',o.created_at,
      o.payload->>'readAt',jsonb_build_object('schemaVersion',1,'notificationId',n.notification_id,
        'eventId',n.event_id,'kind',n.kind,'readAt',o.payload->'readAt','revision',2,'updatedAt',o.payload->'updatedAt')
    FROM entry o JOIN public.notifications n ON n.workspace_id=w AND n.notification_id::text=o.resource_key
    WHERE o.event_type='NOTIFICATION_READ' AND o.event_key='notification-read:'||n.notification_id
      AND o.payload->>'recipientId'=n.recipient_user_id::text AND n.read_at IS NOT NULL
      AND o.payload->>'readAt'=to_char(n.read_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

REVOKE ALL ON FUNCTION public.can_read_batch2b_realtime_v1(uuid,uuid,text,text,uuid),
    public.read_batch2b_realtime_outbox_v1(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.can_read_batch2b_realtime_v1(uuid,uuid,text,text,uuid),
    public.read_batch2b_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
