/*
 * Báo cho WebSocket khi outbox v1 commit, giữ nguyên writer và ledger delivery.
 * CREATE TRIGGER khóa outbox ngắn hạn; không backfill, không replay hàng cũ.
 * Chỉ cấp quyền đọc projection WS và cột cần đối chiếu phạm vi resource.
 */

-- Chuyển duy nhất ID occurrence; PostgreSQL chỉ giao NOTIFY sau commit.
CREATE FUNCTION public.notify_realtime_outbox() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    PERFORM pg_notify('iot_realtime_outbox_v1', NEW.outbox_event_id::text);
    RETURN NULL;
END
$$;
REVOKE ALL ON FUNCTION public.notify_realtime_outbox() FROM PUBLIC;

CREATE TRIGGER notify_realtime_outbox
AFTER INSERT ON public.outbox_events
FOR EACH ROW
WHEN (NEW.workspace_id IS NOT NULL AND NEW.payload_schema_version = 1
    AND NEW.event_type IN ('device.updated', 'device.presence.changed', 'telemetry.stored',
                           'config.updated', 'command.updated'))
EXECUTE FUNCTION public.notify_realtime_outbox();

-- Chỉ chiếu metadata của một occurrence trong workspace truyền vào. Hàm chạy dưới
-- owner migration để runtime không cần SELECT payload gốc; không có SQL động.
CREATE FUNCTION public.read_realtime_outbox_v1(target_workspace uuid, target_event uuid)
RETURNS TABLE (event_id uuid, event_type text, resource_id text, revision text,
               created_at timestamptz, occurred_at text, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
SELECT outbox_event_id, event_type,
       CASE WHEN event_type IN ('config.updated', 'command.updated') THEN payload->>'resourceId'
            ELSE payload->>'deviceId' END AS resource_id,
       CASE WHEN event_type = 'device.presence.changed' THEN payload->>'presenceVersion'
            ELSE payload->>'revision' END AS revision,
       created_at,
       CASE WHEN event_type = 'telemetry.stored' THEN payload->>'receivedAt'
            WHEN event_type IN ('device.presence.changed', 'config.updated', 'command.updated')
                 THEN payload->>'occurredAt'
            ELSE NULL END AS occurred_at,
       CASE event_type
           WHEN 'device.updated' THEN jsonb_build_object(
               'changedFields', payload->'data'->'changedFields')
           WHEN 'config.updated' THEN jsonb_build_object('changeKind', payload->'data'->'changeKind')
           -- Lấy deviceId từ command cùng tenant; payload sai không được chuyển sang client.
           WHEN 'command.updated' THEN jsonb_build_object('deviceId', (
               SELECT command.device_id FROM public.commands command
               WHERE command.workspace_id = target_workspace
                 AND command.command_id = CASE
                     WHEN pg_input_is_valid(payload->>'resourceId', 'uuid')
                     THEN (payload->>'resourceId')::uuid END
                 AND command.device_id::text = payload->'data'->>'deviceId'))
           WHEN 'device.presence.changed' THEN jsonb_build_object(
               'transitionId', payload->'transitionId', 'from', payload->'from',
               'to', payload->'to', 'reason', payload->'reason',
               'lastSeen', payload->'lastSeen', 'maintenanceJobId', payload->'maintenanceJobId')
           ELSE '{}'::jsonb
       END AS data
FROM public.outbox_events
WHERE workspace_id = target_workspace AND outbox_event_id = target_event
  AND payload_schema_version = 1
  AND (event_type <> 'config.updated' OR payload->'data'->>'resourceType' = 'DASHBOARD')
  AND event_type IN ('device.updated', 'device.presence.changed', 'telemetry.stored',
                     'config.updated', 'command.updated')
$$;

REVOKE ALL ON FUNCTION public.read_realtime_outbox_v1(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid, uuid) TO iot_runtime;
GRANT SELECT (workspace_id, dashboard_id, owner_user_id, lifecycle_status)
    ON public.dashboards TO iot_runtime;
GRANT SELECT (workspace_id, command_id, device_id)
    ON public.commands TO iot_runtime;
