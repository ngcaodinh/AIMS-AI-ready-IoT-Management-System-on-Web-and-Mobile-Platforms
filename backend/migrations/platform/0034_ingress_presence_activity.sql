/* Ghi activity presence từ journal đã xác thực. Không cấp quyền runtime mới. */
ALTER TABLE public.device_boot_sessions
    ADD COLUMN last_heartbeat_sequence bigint CHECK (last_heartbeat_sequence BETWEEN 0 AND 9007199254740991);
ALTER TABLE public.connectivity_transitions
    ADD COLUMN transition_id uuid UNIQUE,
    DROP CONSTRAINT connectivity_transitions_from_state_check,
    ADD CONSTRAINT connectivity_transitions_from_state_check CHECK (
        from_state IN ('ONLINE','OFFLINE') OR (from_state = 'UNKNOWN' AND to_state = 'ONLINE')
    );
COMMENT ON COLUMN public.device_boot_sessions.last_heartbeat_sequence IS 'Số heartbeat đã nhận cao nhất theo boot; NULL khi chưa có và không dùng chung sequence telemetry.';
COMMENT ON COLUMN public.connectivity_transitions.transition_id IS 'ID ổn định cho event và outbox của transition mới; hàng lịch sử có thể không mang ID.';

-- Stage boot, activity, transition và ACK cùng transaction dưới khóa prefix.
-- Chỉ nhận core UNSYNCED và firmware metadata đã tồn tại trong registry.
CREATE FUNCTION public.stage_ingress_presence_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid, target_sequence bigint
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    head record;
    scope_workspace uuid;
    scope_device uuid;
    topic_root text;
    is_hello boolean;
    payload bytea;
    payload_text text;
    activity jsonb;
    payload_boot text;
    received_at timestamptz;
    now_at timestamptz;
    registry public.devices%ROWTYPE;
    runtime public.device_runtime%ROWTYPE;
    boot public.device_boot_sessions%ROWTYPE;
    generation bigint;
    credential bigint;
    heartbeat_sequence bigint;
    next_version bigint;
    transition uuid;
    seen_at timestamptz;
BEGIN
    SELECT * INTO head FROM public.lock_next_ingress_v1(slot_name, slot_term, slot_incarnation);
    IF NOT FOUND OR head.eligible IS DISTINCT FROM true
        OR head.record->>'type' IS DISTINCT FROM 'INGRESS'
        OR head.record->'recordKey'->>'sequence' IS DISTINCT FROM target_sequence::text THEN RETURN NULL; END IF;
    scope_workspace := (head.record->'binding'->>'workspaceId')::uuid;
    scope_device := (head.record->'binding'->>'deviceId')::uuid;
    credential := (head.record->'binding'->>'credentialGeneration')::bigint;
    topic_root := 'iot/v1/devices/' || scope_device::text || '/';
    is_hello := head.record->>'topic' IS NOT DISTINCT FROM topic_root || 'hello';
    IF (NOT is_hello AND head.record->>'topic' IS DISTINCT FROM topic_root || 'heartbeat')
        OR length(head.record->>'payloadBase64') > 5464 THEN RETURN NULL; END IF;
    BEGIN
        payload := decode(head.record->>'payloadBase64','base64');
        IF payload IS NULL OR octet_length(payload) > 4096
            OR translate(encode(payload,'base64'),chr(10),'') IS DISTINCT FROM head.record->>'payloadBase64'
            THEN RETURN NULL; END IF;
        payload_text := convert_from(payload,'UTF8');
        IF payload_text IS NOT JSON OBJECT WITH UNIQUE KEYS THEN RETURN NULL; END IF;
        activity := payload_text::jsonb;
        IF coalesce(head.record->>'receivedAt','') !~
            '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-5][0-9](\.[0-9]{1,6})?Z$' THEN RETURN NULL; END IF;
        received_at := (head.record->>'receivedAt')::timestamptz;
    EXCEPTION WHEN data_exception THEN
        RETURN NULL;
    END;
    payload_boot := activity->>'bootId';
    IF activity->'clockStatus' IS DISTINCT FROM '"UNSYNCED"'::jsonb
        OR jsonb_typeof(activity->'bootId') IS DISTINCT FROM 'string'
        OR payload_boot !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN RETURN NULL; END IF;
    SELECT * INTO STRICT runtime FROM public.device_runtime
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR UPDATE;
    SELECT connection_generation INTO STRICT generation FROM public.ingress_device_authority
    WHERE workspace_id = scope_workspace AND device_id = scope_device;
    IF generation IS NULL OR generation <> runtime.connection_generation OR runtime.maintenance <> 'NONE' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO boot FROM public.device_boot_sessions
    WHERE workspace_id = scope_workspace AND device_id = scope_device AND boot_id = payload_boot FOR UPDATE;
    IF boot.boot_id IS NOT NULL AND (boot.retired_at IS NOT NULL OR boot.credential_generation <> credential
        OR boot.connection_generation > generation OR runtime.current_boot_id IS DISTINCT FROM payload_boot) THEN
        RETURN NULL;
    END IF;
    IF is_hello THEN
        SELECT * INTO STRICT registry FROM public.devices
        WHERE workspace_id = scope_workspace AND device_id = scope_device;
        IF activity - ARRAY['bootId','clockStatus','model','firmwareVersion','firmwareDigest','templateVersion'] <> '{}'::jsonb
            OR registry.firmware_version IS NULL OR registry.firmware_digest IS NULL
            OR activity->'model' IS DISTINCT FROM to_jsonb(registry.model)
            OR activity->'firmwareVersion' IS DISTINCT FROM to_jsonb(registry.firmware_version)
            OR activity->'firmwareDigest' IS DISTINCT FROM to_jsonb(encode(registry.firmware_digest,'hex'))
            OR activity->'templateVersion' IS DISTINCT FROM to_jsonb(registry.template_version_id) THEN RETURN NULL; END IF;
        IF boot.connection_generation = generation THEN
            RETURN public.decide_ingress_v1(slot_name,slot_term,slot_incarnation,target_sequence,'ADMITTED','DUPLICATE');
        END IF;
        -- Chỉ connection OPEN mới được đổi boot; UUID không phải thứ tự thời gian.
        IF boot.boot_id IS NULL AND EXISTS (
            SELECT 1 FROM public.device_boot_sessions previous
            WHERE previous.workspace_id = scope_workspace AND previous.device_id = scope_device
                AND previous.boot_id = runtime.current_boot_id AND previous.connection_generation >= generation
        ) THEN RETURN NULL; END IF;
    ELSE
        IF boot.connection_generation IS DISTINCT FROM generation
            OR activity - ARRAY['bootId','clockStatus','seq'] <> '{}'::jsonb
            OR jsonb_typeof(activity->'seq') IS DISTINCT FROM 'number'
            OR coalesce(activity->>'seq','') !~ '^(0|[1-9][0-9]{0,15})$' THEN RETURN NULL; END IF;
        heartbeat_sequence := (activity->>'seq')::bigint;
        IF heartbeat_sequence > 9007199254740991 THEN RETURN NULL; END IF;
        IF heartbeat_sequence <= boot.last_heartbeat_sequence THEN
            RETURN public.decide_ingress_v1(slot_name,slot_term,slot_incarnation,target_sequence,'ADMITTED','DUPLICATE');
        END IF;
    END IF;
    now_at := clock_timestamp();
    IF received_at > now_at OR received_at < now_at - interval '30 seconds' THEN RETURN NULL; END IF;
    IF boot.boot_id IS NULL THEN
        UPDATE public.device_boot_sessions SET retired_at = now_at
        WHERE workspace_id = scope_workspace AND device_id = scope_device
            AND boot_id = runtime.current_boot_id AND retired_at IS NULL;
        INSERT INTO public.device_boot_sessions
            (workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
        VALUES (scope_workspace,scope_device,payload_boot,credential,generation,received_at);
    ELSIF is_hello THEN
        UPDATE public.device_boot_sessions SET connection_generation = generation
        WHERE workspace_id = scope_workspace AND device_id = scope_device AND boot_id = payload_boot;
    ELSE
        UPDATE public.device_boot_sessions SET last_heartbeat_sequence = heartbeat_sequence
        WHERE workspace_id = scope_workspace AND device_id = scope_device AND boot_id = payload_boot;
    END IF;
    seen_at := greatest(runtime.last_seen_at,received_at);
    UPDATE public.device_runtime SET current_boot_id = payload_boot, last_seen_at = seen_at, presence_state = 'ONLINE'
    WHERE workspace_id = scope_workspace AND device_id = scope_device;
    IF runtime.presence_state <> 'ONLINE' THEN
        SELECT coalesce(max(transition_sequence),0) + 1 INTO next_version FROM public.connectivity_transitions
        WHERE workspace_id = scope_workspace AND device_id = scope_device;
        transition := gen_random_uuid();
        INSERT INTO public.connectivity_transitions
            (workspace_id,device_id,transition_sequence,connection_generation,from_state,to_state,observed_at,boot_id,transition_id)
        VALUES (scope_workspace,scope_device,next_version,generation,runtime.presence_state,'ONLINE',received_at,payload_boot,transition);
        INSERT INTO public.outbox_events (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
        VALUES (gen_random_uuid(), scope_workspace, 'device.presence.changed:' || transition::text,
            'device.presence.changed', 1, jsonb_build_object(
                'workspaceId',scope_workspace,'deviceId',scope_device,'transitionId',transition,'presenceVersion',next_version,
                'from',runtime.presence_state,'to','ONLINE','reason','NORMAL','occurredAt',head.record->>'receivedAt',
                'lastSeen',to_char(seen_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'maintenanceJobId',NULL));
    END IF;
    RETURN public.decide_ingress_v1(slot_name,slot_term,slot_incarnation,target_sequence,'ADMITTED','APPLIED');
END
$$;
REVOKE ALL ON FUNCTION public.stage_ingress_presence_v1(text,bigint,uuid,bigint) FROM PUBLIC;
