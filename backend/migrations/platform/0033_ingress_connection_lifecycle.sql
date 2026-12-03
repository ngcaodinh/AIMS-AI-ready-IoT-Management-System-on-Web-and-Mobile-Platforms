/* Control writer cho lifecycle v1. Chưa cấp EXECUTE cho bất kỳ role runtime nào. */
ALTER TABLE public.ingress_slots
    ADD COLUMN control_role name UNIQUE,
    ADD CONSTRAINT ck_ingress_distinct_control CHECK (control_role NOT IN (producer_role, consumer_role));
ALTER TABLE public.ingress_device_authority
    ADD COLUMN connection_generation bigint CHECK (connection_generation > 0);
ALTER TABLE public.ingress_journal
    ADD COLUMN lifecycle_applied boolean,
    ADD CONSTRAINT ck_ingress_lifecycle_decision CHECK (
        CASE
            WHEN lifecycle_applied IS NULL THEN
                record->>'type' = 'INGRESS' AND reason IS DISTINCT FROM 'ACCEPTED_LIFECYCLE'
            WHEN lifecycle_applied THEN
                record->>'type' IN ('OPEN','CLOSE') AND (decision IS NULL OR reason = 'ACCEPTED_LIFECYCLE')
            ELSE record->>'type' = 'CLOSE' AND (decision IS NULL OR reason = 'STALE_AUTHORITY')
        END
    );

CREATE TABLE public.ingress_issuer_bindings (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    credential_generation bigint NOT NULL,
    credential_id uuid NOT NULL UNIQUE,
    broker_slot text NOT NULL REFERENCES public.ingress_slots (broker_slot),
    principal text NOT NULL CHECK (char_length(principal) BETWEEN 1 AND 128),
    client_id text NOT NULL CHECK (char_length(client_id) BETWEEN 1 AND 128),
    PRIMARY KEY (workspace_id, device_id, credential_generation),
    UNIQUE (broker_slot, principal),
    UNIQUE (broker_slot, client_id),
    FOREIGN KEY (workspace_id, device_id, credential_generation)
        REFERENCES public.device_credentials (workspace_id, device_id, credential_generation)
);
REVOKE ALL ON public.ingress_issuer_bindings FROM PUBLIC;

-- Publisher đời mới phải có connection ID khác ngay cả khi boot và credential được giữ.
CREATE UNIQUE INDEX uq_ingress_open_connection ON public.ingress_journal ((record->'binding'->>'connectionId'))
    WHERE lifecycle_applied AND record->>'type' = 'OPEN';

COMMENT ON COLUMN public.ingress_slots.control_role IS 'Login control được chỉ định riêng cho slot, không dùng quyền producer hay consumer.';
COMMENT ON COLUMN public.ingress_device_authority.connection_generation IS 'Generation nội bộ cấp một lần khi OPEN; NULL với fence đóng hoặc binding cũ chưa có chứng cứ.';
COMMENT ON COLUMN public.ingress_journal.lifecycle_applied IS 'Kết quả áp dụng OPEN hoặc CLOSE trong transaction append; NULL với bản ghi publish.';
COMMENT ON TABLE public.ingress_issuer_bindings IS 'Mapping issuer đã đối chiếu readback broker cho từng credential và slot; control chỉ được đọc qua routine.';
COMMENT ON COLUMN public.ingress_issuer_bindings.workspace_id IS 'Workspace sở hữu credential được đối chiếu trong mapping issuer.';
COMMENT ON COLUMN public.ingress_issuer_bindings.device_id IS 'Thiết bị được issuer xác nhận thuộc đúng workspace và credential.';
COMMENT ON COLUMN public.ingress_issuer_bindings.credential_generation IS 'Generation đã readback; tham chiếu khóa đăng ký credential hiện hành.';
COMMENT ON COLUMN public.ingress_issuer_bindings.credential_id IS 'ID credential v1 đối chiếu trong binding, không chứa mật khẩu.';
COMMENT ON COLUMN public.ingress_issuer_bindings.broker_slot IS 'Namespace broker đã readback credential, client ID và quyền hiệu lực.';
COMMENT ON COLUMN public.ingress_issuer_bindings.principal IS 'Principal đã xác thực do issuer đối chiếu với broker, gồm legacy được kiểm.';
COMMENT ON COLUMN public.ingress_issuer_bindings.client_id IS 'Client ID đã readback, duy nhất trong slot và ràng buộc với principal.';

-- Chỉ control của slot hiện hành được append lifecycle và thay đổi fence.
-- Wire lưu đúng v1. Row kết quả cũ chỉ được tái sử dụng nếu attempt không đổi.
CREATE FUNCTION public.append_ingress_lifecycle_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid,
    attempt_id uuid, lifecycle_kind text, revision bigint, target_binding jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    issuer public.ingress_issuer_bindings%ROWTYPE;
    authority public.ingress_device_authority%ROWTYPE;
    existing public.ingress_journal%ROWTYPE;
    workspace_state text;
    device_state text;
    scope_workspace uuid;
    scope_device uuid;
    connection_id uuid;
    generation bigint;
    connection_generation_new bigint;
    wire jsonb;
    body bytea;
    next_sequence bigint;
    applied boolean := false;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND control_role = session_user FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress control fenced' USING ERRCODE = '42501';
    END IF;
    IF attempt_id IS NULL OR lifecycle_kind IS NULL OR lifecycle_kind NOT IN ('OPEN', 'CLOSE')
        OR revision IS NULL OR revision <= 0 OR jsonb_typeof(target_binding) IS DISTINCT FROM 'object'
        OR coalesce(target_binding->>'credentialGeneration','') !~ '^[1-9][0-9]{0,18}$' THEN
        RAISE EXCEPTION 'invalid lifecycle attempt' USING ERRCODE = '22023';
    END IF;
    scope_workspace := (target_binding->>'workspaceId')::uuid;
    scope_device := (target_binding->>'deviceId')::uuid;
    connection_id := (target_binding->>'connectionId')::uuid;
    generation := (target_binding->>'credentialGeneration')::bigint;
    IF connection_id IS NULL THEN
        RAISE EXCEPTION 'missing lifecycle connection' USING ERRCODE = '22023';
    END IF;
    wire := jsonb_build_object('schemaVersion', 1, 'type', lifecycle_kind,
        'appendId', attempt_id, 'binding', target_binding, 'fenceRevision', revision::text);
    body := convert_to(wire::text, 'UTF8');
    SELECT * INTO existing FROM public.ingress_journal
    WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
        AND append_id = attempt_id;
    IF FOUND THEN
        IF existing.attempt IS DISTINCT FROM body OR existing.lifecycle_applied IS NULL THEN
            RAISE EXCEPTION 'lifecycle append identity conflict' USING ERRCODE = '23505';
        END IF;
        RETURN existing.sequence;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.ingress_issuer_bindings
        WHERE broker_slot = slot_name AND workspace_id = scope_workspace AND device_id = scope_device
            AND credential_generation = generation) THEN
        RAISE EXCEPTION 'unverified issuer binding' USING ERRCODE = '42501';
    END IF;
    SELECT status INTO workspace_state FROM public.workspaces WHERE workspace_id = scope_workspace FOR UPDATE;
    SELECT lifecycle_status INTO device_state FROM public.devices
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR UPDATE;
    SELECT * INTO issuer FROM public.ingress_issuer_bindings
    WHERE broker_slot = slot_name AND workspace_id = scope_workspace AND device_id = scope_device
        AND credential_generation = generation FOR SHARE;
    IF NOT FOUND OR target_binding IS DISTINCT FROM jsonb_build_object(
        'workspaceId', issuer.workspace_id, 'deviceId', issuer.device_id,
        'credentialId', issuer.credential_id, 'credentialGeneration', issuer.credential_generation::text,
        'principal', issuer.principal, 'clientId', issuer.client_id, 'connectionId', connection_id) THEN
        RAISE EXCEPTION 'unverified issuer binding' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO authority FROM public.ingress_device_authority
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR UPDATE;
    IF lifecycle_kind = 'OPEN' THEN
        IF workspace_state IS DISTINCT FROM 'ACTIVE' OR device_state IS DISTINCT FROM 'ACTIVE'
            OR NOT EXISTS (SELECT 1 FROM public.device_credentials
                WHERE workspace_id = scope_workspace AND device_id = scope_device
                AND credential_generation = generation AND credential_identifier = issuer.principal
                AND credential_state = 'ACTIVE' AND revoked_at IS NULL FOR SHARE) THEN
            RAISE EXCEPTION 'ingress device fenced' USING ERRCODE = '42501';
        END IF;
        IF authority.fence_revision IS NOT NULL AND (authority.broker_slot <> slot_name
            OR revision <= authority.fence_revision
            OR authority.binding->>'connectionId' = connection_id::text) THEN
            RAISE EXCEPTION 'stale lifecycle OPEN' USING ERRCODE = '42501';
        END IF;
        UPDATE public.device_runtime SET connection_generation = connection_generation + 1
        WHERE workspace_id = scope_workspace AND device_id = scope_device
        RETURNING connection_generation INTO STRICT connection_generation_new;
        INSERT INTO public.ingress_device_authority
            (workspace_id, device_id, broker_slot, term, incarnation, fence_revision, binding, connection_generation)
        VALUES (scope_workspace, scope_device, slot_name, slot_term, slot_incarnation,
            revision, target_binding, connection_generation_new)
        ON CONFLICT (workspace_id, device_id) DO UPDATE SET
            term = EXCLUDED.term, incarnation = EXCLUDED.incarnation, fence_revision = EXCLUDED.fence_revision,
            binding = EXCLUDED.binding, connection_generation = EXCLUDED.connection_generation;
        applied := true;
    ELSIF authority.broker_slot = slot_name AND authority.term = slot_term
        AND authority.incarnation = slot_incarnation AND authority.binding = target_binding
        AND revision > authority.fence_revision THEN
        UPDATE public.ingress_device_authority SET binding = NULL, connection_generation = NULL, fence_revision = revision
        WHERE workspace_id = scope_workspace AND device_id = scope_device;
        applied := true;
    END IF;
    IF slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress control lease expired' USING ERRCODE = '42501';
    END IF;
    IF slot.last_sequence >= slot.record_limit OR octet_length(body) > slot.byte_limit - slot.used_bytes THEN
        RAISE EXCEPTION 'ingress lifecycle capacity exhausted' USING ERRCODE = '54000';
    END IF;
    PERFORM set_config('synchronous_commit', 'on', true);
    next_sequence := slot.last_sequence + 1;
    INSERT INTO public.ingress_journal
        (broker_slot, term, incarnation, sequence, append_id, attempt, record, lifecycle_applied)
    VALUES (slot_name, slot_term, slot_incarnation, next_sequence, attempt_id, body,
        wire || jsonb_build_object('recordKey', jsonb_build_object('brokerSlot', slot_name,
            'term', slot_term::text, 'incarnation', slot_incarnation, 'sequence', next_sequence::text)),
        applied);
    UPDATE public.ingress_slots SET last_sequence = next_sequence, used_bytes = used_bytes + octet_length(body)
    WHERE broker_slot = slot_name;
    RETURN next_sequence;
END
$$;

-- Lifecycle dùng kết quả control đã commit; publish vẫn đối chiếu authority mới nhất.
CREATE OR REPLACE FUNCTION public.lock_next_ingress_v1(slot_name text, slot_term bigint, slot_incarnation uuid)
RETURNS TABLE (record jsonb, eligible boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    next_record jsonb;
    lifecycle_effect boolean;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND consumer_role = session_user FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress consumer fenced' USING ERRCODE = '42501';
    END IF;
    IF slot.consumer_cursor = slot.last_sequence THEN
        RETURN;
    END IF;
    SELECT journal.record, journal.lifecycle_applied INTO STRICT next_record, lifecycle_effect
    FROM public.ingress_journal journal
    WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
        AND sequence = slot.consumer_cursor + 1 AND decision IS NULL;
    IF lifecycle_effect IS NULL THEN
        lifecycle_effect := public.ingress_authority_v1(slot_name, slot_term, slot_incarnation, next_record->'binding');
    END IF;
    RETURN QUERY SELECT next_record, lifecycle_effect;
END
$$;

-- Consumer chỉ ACK lifecycle đã ghi bằng control, theo đúng prefix và live lease.
-- CLOSE áp dụng thành công không cần giữ binding đã bị fence đóng để ACK.
CREATE FUNCTION public.settle_ingress_lifecycle_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid, target_sequence bigint
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    entry public.ingress_journal%ROWTYPE;
    verdict text;
    reason_code text;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND consumer_role = session_user FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress consumer fenced' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO STRICT entry FROM public.ingress_journal
    WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
        AND sequence = target_sequence AND lifecycle_applied IS NOT NULL;
    verdict := CASE WHEN entry.lifecycle_applied THEN 'ADMITTED' ELSE 'REJECTED' END;
    reason_code := CASE WHEN entry.lifecycle_applied THEN 'ACCEPTED_LIFECYCLE' ELSE 'STALE_AUTHORITY' END;
    IF target_sequence <= slot.consumer_cursor THEN
        IF entry.decision IS DISTINCT FROM verdict OR entry.reason IS DISTINCT FROM reason_code THEN
            RAISE EXCEPTION 'lifecycle decision conflict' USING ERRCODE = '23505';
        END IF;
    ELSE
        IF target_sequence <> slot.consumer_cursor + 1 OR entry.decision IS NOT NULL THEN
            RAISE EXCEPTION 'ingress lifecycle prefix unresolved' USING ERRCODE = '22023';
        END IF;
        PERFORM set_config('synchronous_commit', 'on', true);
        UPDATE public.ingress_journal SET decision = verdict, reason = reason_code
        WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
            AND sequence = target_sequence;
        UPDATE public.ingress_slots SET consumer_cursor = target_sequence WHERE broker_slot = slot_name;
    END IF;
    RETURN jsonb_build_object('schemaVersion', 1, 'type', 'CONSUMER_ACK', 'consumerId', slot.consumer_id,
        'recordKey', entry.record->'recordKey', 'cursor', target_sequence::text, 'decision', verdict, 'reason', reason_code);
END
$$;

REVOKE ALL ON FUNCTION public.append_ingress_lifecycle_v1(text,bigint,uuid,uuid,text,bigint,jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.settle_ingress_lifecycle_v1(text,bigint,uuid,bigint) FROM PUBLIC;

-- Nhánh HELLO giới hạn cho thiết bị ACTIVE, boot hiện hành và metadata đã có
-- trong registry. UNSYNCED không cấp quyền điều khiển. Không xử lý boot mới,
-- enrollment hoặc OTA khi thiếu bằng chứng tương ứng.
CREATE FUNCTION public.stage_ingress_same_boot_hello_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid, target_sequence bigint
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    head record;
    scope_workspace uuid;
    scope_device uuid;
    payload bytea;
    payload_text text;
    hello jsonb;
    registry public.devices%ROWTYPE;
    runtime public.device_runtime%ROWTYPE;
    boot public.device_boot_sessions%ROWTYPE;
    generation bigint;
    seen_at timestamptz;
    now_at timestamptz;
BEGIN
    SELECT * INTO head FROM public.lock_next_ingress_v1(slot_name, slot_term, slot_incarnation);
    IF NOT FOUND OR head.eligible IS DISTINCT FROM true
        OR head.record->>'type' IS DISTINCT FROM 'INGRESS'
        OR head.record->'recordKey'->>'sequence' IS DISTINCT FROM target_sequence::text THEN
        RETURN NULL;
    END IF;
    scope_workspace := (head.record->'binding'->>'workspaceId')::uuid;
    scope_device := (head.record->'binding'->>'deviceId')::uuid;
    IF head.record->>'topic' IS DISTINCT FROM 'iot/v1/devices/' || scope_device::text || '/hello'
        OR length(head.record->>'payloadBase64') > 5464 THEN
        RETURN NULL;
    END IF;
    BEGIN
        payload := decode(head.record->>'payloadBase64', 'base64');
        IF payload IS NULL OR octet_length(payload) > 4096
            OR translate(encode(payload,'base64'),chr(10),'') IS DISTINCT FROM head.record->>'payloadBase64' THEN
            RETURN NULL;
        END IF;
        payload_text := convert_from(payload,'UTF8');
        IF payload_text IS NOT JSON OBJECT WITH UNIQUE KEYS THEN RETURN NULL; END IF;
        hello := payload_text::jsonb;
        IF coalesce(head.record->>'receivedAt','') !~
            '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-5][0-9](\.[0-9]{1,6})?Z$' THEN RETURN NULL; END IF;
        seen_at := (head.record->>'receivedAt')::timestamptz;
    EXCEPTION WHEN data_exception THEN
        RETURN NULL;
    END;
    IF hello - ARRAY['bootId','model','firmwareVersion','firmwareDigest','templateVersion','clockStatus'] <> '{}'::jsonb
        OR hello->'clockStatus' IS DISTINCT FROM '"UNSYNCED"'::jsonb THEN RETURN NULL; END IF;
    SELECT * INTO STRICT registry FROM public.devices
    WHERE workspace_id = scope_workspace AND device_id = scope_device;
    SELECT * INTO STRICT runtime FROM public.device_runtime
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR UPDATE;
    SELECT * INTO boot FROM public.device_boot_sessions
    WHERE workspace_id = scope_workspace AND device_id = scope_device
        AND boot_id = runtime.current_boot_id AND retired_at IS NULL FOR UPDATE;
    SELECT connection_generation INTO STRICT generation FROM public.ingress_device_authority
    WHERE workspace_id = scope_workspace AND device_id = scope_device;
    IF boot.boot_id IS NULL OR boot.boot_id !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
        OR generation IS NULL OR generation <> runtime.connection_generation
        OR boot.credential_generation <> (head.record->'binding'->>'credentialGeneration')::bigint
        OR registry.firmware_version IS NULL OR registry.firmware_digest IS NULL
        OR hello->'bootId' IS DISTINCT FROM to_jsonb(boot.boot_id)
        OR hello->'model' IS DISTINCT FROM to_jsonb(registry.model)
        OR hello->'firmwareVersion' IS DISTINCT FROM to_jsonb(registry.firmware_version)
        OR hello->'firmwareDigest' IS DISTINCT FROM to_jsonb(encode(registry.firmware_digest,'hex'))
        OR hello->'templateVersion' IS DISTINCT FROM to_jsonb(registry.template_version_id) THEN RETURN NULL; END IF;
    IF boot.connection_generation = generation THEN
        RETURN public.decide_ingress_v1(slot_name,slot_term,slot_incarnation,target_sequence,'ADMITTED','DUPLICATE');
    END IF;
    now_at := clock_timestamp();
    IF boot.connection_generation > generation OR runtime.presence_state <> 'ONLINE' OR seen_at > now_at
        OR seen_at < now_at - interval '30 seconds' THEN RETURN NULL; END IF;
    UPDATE public.device_boot_sessions SET connection_generation = generation
    WHERE workspace_id = scope_workspace AND device_id = scope_device AND boot_id = boot.boot_id;
    UPDATE public.device_runtime SET last_seen_at = greatest(last_seen_at, seen_at)
    WHERE workspace_id = scope_workspace AND device_id = scope_device;
    RETURN public.decide_ingress_v1(slot_name,slot_term,slot_incarnation,target_sequence,'ADMITTED','APPLIED');
END
$$;
REVOKE ALL ON FUNCTION public.stage_ingress_same_boot_hello_v1(text,bigint,uuid,bigint) FROM PUBLIC;
