/* Journal v1 lưu prefix và quyết định trong PostgreSQL chính.
 * Migration không cấp quyền cho role runtime hiện có và không mở listener.
 */
CREATE TABLE public.ingress_slots (
    broker_slot text PRIMARY KEY CHECK (broker_slot ~ '^[a-z0-9][a-z0-9-]{0,62}$'),
    producer_role name NOT NULL UNIQUE,
    consumer_role name NOT NULL UNIQUE,
    consumer_id uuid NOT NULL UNIQUE,
    term bigint NOT NULL CHECK (term > 0),
    incarnation uuid NOT NULL,
    lease_until timestamptz NOT NULL,
    last_sequence bigint NOT NULL DEFAULT 0 CHECK (last_sequence >= 0),
    consumer_cursor bigint NOT NULL DEFAULT 0 CHECK (consumer_cursor BETWEEN 0 AND last_sequence),
    used_bytes bigint NOT NULL DEFAULT 0 CHECK (used_bytes >= 0),
    record_limit bigint NOT NULL CHECK (record_limit > 0 AND last_sequence <= record_limit),
    byte_limit bigint NOT NULL CHECK (byte_limit > 0 AND used_bytes <= byte_limit),
    CHECK (producer_role <> consumer_role)
);

CREATE TABLE public.ingress_journal (
    broker_slot text NOT NULL REFERENCES public.ingress_slots (broker_slot),
    term bigint NOT NULL CHECK (term > 0),
    incarnation uuid NOT NULL,
    sequence bigint NOT NULL CHECK (sequence > 0),
    append_id uuid NOT NULL,
    attempt bytea NOT NULL,
    record jsonb NOT NULL,
    decision text,
    reason text,
    PRIMARY KEY (broker_slot, term, incarnation, sequence),
    UNIQUE (broker_slot, term, incarnation, append_id),
    CHECK ((decision IS NULL AND reason IS NULL) OR
        (decision IS NOT NULL AND reason IS NOT NULL AND (
            (decision = 'ADMITTED' AND reason IN ('APPLIED', 'DUPLICATE', 'ACCEPTED_LIFECYCLE')) OR
            (decision = 'REJECTED' AND reason IN ('STALE_AUTHORITY', 'INVALID_PAYLOAD', 'INVALID_TOPIC', 'INELIGIBLE'))
        )))
);

CREATE TABLE public.ingress_device_authority (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    broker_slot text NOT NULL REFERENCES public.ingress_slots (broker_slot),
    term bigint NOT NULL CHECK (term > 0),
    incarnation uuid NOT NULL,
    fence_revision bigint NOT NULL CHECK (fence_revision > 0),
    binding jsonb,
    PRIMARY KEY (workspace_id, device_id),
    FOREIGN KEY (workspace_id, device_id) REFERENCES public.devices (workspace_id, device_id),
    CHECK (binding IS NULL OR (
        jsonb_typeof(binding) = 'object' AND
        binding->'workspaceId' IS NOT DISTINCT FROM to_jsonb(workspace_id) AND
        binding->'deviceId' IS NOT DISTINCT FROM to_jsonb(device_id)
    ))
);

COMMENT ON TABLE public.ingress_slots IS 'Prefix hiện hành và ngân sách journal theo một broker slot có lease.';
COMMENT ON COLUMN public.ingress_slots.broker_slot IS 'Tên ổn định của slot broker dùng định tuyến quyền producer và consumer.';
COMMENT ON COLUMN public.ingress_slots.producer_role IS 'Login PostgreSQL producer được gắn riêng cho slot.';
COMMENT ON COLUMN public.ingress_slots.consumer_role IS 'Login PostgreSQL consumer được gắn riêng cho slot.';
COMMENT ON COLUMN public.ingress_slots.consumer_id IS 'ID consumer cố định để tạo ACK v1.';
COMMENT ON COLUMN public.ingress_slots.term IS 'Term dương của authority hiện hành.';
COMMENT ON COLUMN public.ingress_slots.incarnation IS 'ID incarnation của term hiện hành.';
COMMENT ON COLUMN public.ingress_slots.lease_until IS 'Hạn lease theo thời gian PostgreSQL, bằng hạn là hết hiệu lực.';
COMMENT ON COLUMN public.ingress_slots.last_sequence IS 'Sequence cuối của prefix đã append trong term hiện hành.';
COMMENT ON COLUMN public.ingress_slots.consumer_cursor IS 'Sequence cuối đã quyết định liên tục trong term hiện hành.';
COMMENT ON COLUMN public.ingress_slots.used_bytes IS 'Tổng số byte attempt gốc trong term hiện hành.';
COMMENT ON COLUMN public.ingress_slots.record_limit IS 'Giới hạn bản ghi ingress đã cấu hình cho slot.';
COMMENT ON COLUMN public.ingress_slots.byte_limit IS 'Giới hạn byte attempt gốc đã cấu hình cho slot.';
COMMENT ON TABLE public.ingress_journal IS 'Bản ghi journal bất biến và quyết định consumer theo prefix.';
COMMENT ON COLUMN public.ingress_journal.broker_slot IS 'Slot broker sở hữu bản ghi trong journal dùng chung.';
COMMENT ON COLUMN public.ingress_journal.term IS 'Term gốc của bản ghi để phân biệt các prefix của cùng broker slot.';
COMMENT ON COLUMN public.ingress_journal.incarnation IS 'Incarnation gốc của bản ghi để chặn việc replay sang tiến trình broker khác.';
COMMENT ON COLUMN public.ingress_journal.sequence IS 'Sequence liên tục được cấp trong transaction append.';
COMMENT ON COLUMN public.ingress_journal.append_id IS 'ID cố định của một callback attempt để đối chiếu commit không chắc chắn.';
COMMENT ON COLUMN public.ingress_journal.attempt IS 'Bytes attempt gốc, dùng so khớp chính xác khi retry.';
COMMENT ON COLUMN public.ingress_journal.record IS 'Record v1 có khóa do PostgreSQL cấp.';
COMMENT ON COLUMN public.ingress_journal.decision IS 'Quyết định consumer đã stage cùng cursor và business effects.';
COMMENT ON COLUMN public.ingress_journal.reason IS 'Mã lý do quyết định theo v1 được giữ lại khi consumer đọc ACK đã lưu.';
COMMENT ON TABLE public.ingress_device_authority IS 'Fence hiện hành của một thiết bị thuộc workspace, quản lý ngoài producer và consumer.';
COMMENT ON COLUMN public.ingress_device_authority.workspace_id IS 'Workspace sở hữu thiết bị trong khóa tổng hợp của fence.';
COMMENT ON COLUMN public.ingress_device_authority.device_id IS 'Thiết bị được đối chiếu authority khi đọc prefix của slot.';
COMMENT ON COLUMN public.ingress_device_authority.broker_slot IS 'Slot được phép mang connection hiện hành.';
COMMENT ON COLUMN public.ingress_device_authority.term IS 'Term của binding hoặc fence đóng đã cài.';
COMMENT ON COLUMN public.ingress_device_authority.incarnation IS 'Broker incarnation được cài cho authority.';
COMMENT ON COLUMN public.ingress_device_authority.fence_revision IS 'Phiên bản fence dương của thiết bị.';
COMMENT ON COLUMN public.ingress_device_authority.binding IS 'Tuple authenticated binding v1; NULL đóng admission.';

REVOKE ALL ON public.ingress_slots, public.ingress_journal, public.ingress_device_authority FROM PUBLIC;

-- Append ghép recordKey do database cấp vào attempt v1. Role gọi hàm phải là
-- login producer của chính slot, và kết quả chỉ có ý nghĩa sau COMMIT.
CREATE FUNCTION public.append_ingress_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid, body bytea
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    existing public.ingress_journal%ROWTYPE;
    wire jsonb;
    wire_text text;
    attempt_id uuid;
    next_sequence bigint;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND producer_role = session_user
    FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation
        OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress producer fenced' USING ERRCODE = '42501';
    END IF;
    IF body IS NULL OR octet_length(body) > slot.byte_limit THEN
        RAISE EXCEPTION 'ingress attempt exceeds slot capacity' USING ERRCODE = '54000';
    END IF;
    wire_text := convert_from(body, 'UTF8');
    IF wire_text IS NOT JSON OBJECT WITH UNIQUE KEYS THEN
        RAISE EXCEPTION 'invalid ingress attempt object' USING ERRCODE = '22023';
    END IF;
    wire := wire_text::jsonb;
    IF wire - ARRAY['schemaVersion','type','appendId','binding','topic','qos','retain','receivedAt','payloadBase64'] <> '{}'::jsonb
        OR wire->'schemaVersion' IS DISTINCT FROM '1'::jsonb
        OR wire->>'type' IS DISTINCT FROM 'INGRESS'
        OR wire->'qos' IS DISTINCT FROM '1'::jsonb
        OR wire->'retain' IS DISTINCT FROM 'false'::jsonb
        OR NOT coalesce(pg_input_is_valid(wire->>'appendId', 'uuid'), false)
        OR jsonb_typeof(wire->'binding') IS DISTINCT FROM 'object'
        OR jsonb_typeof(wire->'topic') IS DISTINCT FROM 'string'
        OR jsonb_typeof(wire->'receivedAt') IS DISTINCT FROM 'string'
        OR jsonb_typeof(wire->'payloadBase64') IS DISTINCT FROM 'string' THEN
        RAISE EXCEPTION 'invalid ingress attempt' USING ERRCODE = '22023';
    END IF;
    attempt_id := (wire->>'appendId')::uuid;
    IF to_jsonb(attempt_id) IS DISTINCT FROM wire->'appendId' THEN
        RAISE EXCEPTION 'invalid ingress append ID' USING ERRCODE = '22023';
    END IF;
    PERFORM set_config('synchronous_commit', 'on', true);
    SELECT * INTO existing FROM public.ingress_journal
    WHERE broker_slot = slot_name AND term = slot_term
        AND incarnation = slot_incarnation AND append_id = attempt_id;
    IF FOUND THEN
        IF existing.attempt IS DISTINCT FROM body THEN
            RAISE EXCEPTION 'ingress append identity conflict' USING ERRCODE = '23505';
        END IF;
        RETURN existing.sequence;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.ingress_device_authority authority
        WHERE authority.broker_slot = slot_name AND authority.term = slot_term
        AND authority.incarnation = slot_incarnation AND authority.binding = wire->'binding')
        OR NOT public.ingress_authority_v1(slot_name, slot_term, slot_incarnation, wire->'binding') THEN
        RAISE EXCEPTION 'ingress device fenced' USING ERRCODE = '42501';
    END IF;
    IF slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress producer lease expired' USING ERRCODE = '42501';
    END IF;
    IF slot.last_sequence >= slot.record_limit
        OR octet_length(body) > slot.byte_limit - slot.used_bytes THEN
        RAISE EXCEPTION 'ingress slot capacity exhausted' USING ERRCODE = '54000';
    END IF;
    next_sequence := slot.last_sequence + 1;
    INSERT INTO public.ingress_journal
        (broker_slot, term, incarnation, sequence, append_id, attempt, record)
    VALUES (slot_name, slot_term, slot_incarnation, next_sequence, attempt_id, body,
        wire || jsonb_build_object('recordKey', jsonb_build_object(
            'brokerSlot', slot_name, 'term', slot_term::text,
            'incarnation', slot_incarnation, 'sequence', next_sequence::text)));
    UPDATE public.ingress_slots SET last_sequence = next_sequence,
        used_bytes = used_bytes + octet_length(body)
    WHERE broker_slot = slot_name;
    RETURN next_sequence;
END
$$;

-- Kiểm tra authority sau khóa slot và theo thứ tự Workspace → Device.
-- Thiếu fence chưa thể giải quyết thành stale; caller không được ghi ACK.
CREATE FUNCTION public.ingress_authority_v1(slot_name text, slot_term bigint, slot_incarnation uuid, record_binding jsonb)
RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    scope_workspace uuid := (record_binding->>'workspaceId')::uuid;
    scope_device uuid := (record_binding->>'deviceId')::uuid;
    current_fence public.ingress_device_authority%ROWTYPE;
    workspace_state text;
    device_state text;
BEGIN
    SELECT status INTO STRICT workspace_state FROM public.workspaces
    WHERE workspace_id = scope_workspace FOR UPDATE;
    SELECT lifecycle_status INTO STRICT device_state FROM public.devices
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR UPDATE;
    SELECT * INTO STRICT current_fence FROM public.ingress_device_authority
    WHERE workspace_id = scope_workspace AND device_id = scope_device FOR SHARE;
    IF current_fence.broker_slot <> slot_name OR current_fence.term <> slot_term
        OR current_fence.incarnation <> slot_incarnation
        OR current_fence.binding IS DISTINCT FROM record_binding
        OR workspace_state <> 'ACTIVE' OR device_state <> 'ACTIVE' THEN
        RETURN false;
    END IF;
    RETURN EXISTS (SELECT 1 FROM public.device_credentials
        WHERE workspace_id = scope_workspace AND device_id = scope_device
        AND credential_generation = (record_binding->>'credentialGeneration')::bigint
        AND credential_identifier = record_binding->>'principal'
        AND credential_state = 'ACTIVE' AND revoked_at IS NULL FOR SHARE);
END
$$;

-- Đọc bản ghi tiếp theo dưới khóa slot; caller giữ cùng transaction cho
-- authority/business effects và quyết định. Prefix thiếu không tự tiến.
CREATE FUNCTION public.lock_next_ingress_v1(slot_name text, slot_term bigint, slot_incarnation uuid)
RETURNS TABLE (record jsonb, eligible boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    next_record jsonb;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND consumer_role = session_user
    FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation
        OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress consumer fenced' USING ERRCODE = '42501';
    END IF;
    IF slot.consumer_cursor = slot.last_sequence THEN
        RETURN;
    END IF;
    SELECT journal.record INTO STRICT next_record FROM public.ingress_journal journal
    WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
        AND sequence = slot.consumer_cursor + 1 AND decision IS NULL;
    RETURN QUERY SELECT next_record, public.ingress_authority_v1(
        slot_name, slot_term, slot_incarnation, next_record->'binding');
END
$$;

-- Ghi ACK và cursor trong transaction đang stage business effects; caller chỉ
-- công bố ACK sau COMMIT. Retry cùng quyết định trả ACK đã lưu, không tiến lại.
CREATE FUNCTION public.decide_ingress_v1(
    slot_name text, slot_term bigint, slot_incarnation uuid, target_sequence bigint,
    target_decision text, target_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    entry public.ingress_journal%ROWTYPE;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots
    WHERE broker_slot = slot_name AND consumer_role = session_user FOR UPDATE;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term
        OR slot.incarnation IS DISTINCT FROM slot_incarnation
        OR slot.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'ingress consumer fenced' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO STRICT entry FROM public.ingress_journal
    WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
        AND sequence = target_sequence;
    IF target_sequence <= slot.consumer_cursor THEN
        IF entry.decision IS NULL OR entry.decision IS DISTINCT FROM target_decision
            OR entry.reason IS DISTINCT FROM target_reason THEN
            RAISE EXCEPTION 'ingress decision conflict' USING ERRCODE = '23505';
        END IF;
    ELSE
        IF target_sequence <> slot.consumer_cursor + 1 OR entry.decision IS NOT NULL
            OR target_decision IS NULL OR target_reason IS NULL THEN
            RAISE EXCEPTION 'ingress prefix unresolved' USING ERRCODE = '22023';
        END IF;
        IF NOT public.ingress_authority_v1(slot_name, slot_term, slot_incarnation, entry.record->'binding')
            AND (target_decision, target_reason) IS DISTINCT FROM ('REJECTED', 'STALE_AUTHORITY') THEN
            RAISE EXCEPTION 'ingress device fenced' USING ERRCODE = '42501';
        END IF;
        IF slot.lease_until <= clock_timestamp() THEN
            RAISE EXCEPTION 'ingress consumer lease expired' USING ERRCODE = '42501';
        END IF;
        PERFORM set_config('synchronous_commit', 'on', true);
        UPDATE public.ingress_journal SET decision = target_decision, reason = target_reason
        WHERE broker_slot = slot_name AND term = slot_term AND incarnation = slot_incarnation
            AND sequence = target_sequence;
        UPDATE public.ingress_slots SET consumer_cursor = target_sequence WHERE broker_slot = slot_name;
    END IF;
    RETURN jsonb_build_object('schemaVersion', 1, 'type', 'CONSUMER_ACK',
        'consumerId', slot.consumer_id, 'recordKey', entry.record->'recordKey',
        'cursor', target_sequence::text, 'decision', target_decision, 'reason', target_reason);
END
$$;

REVOKE ALL ON FUNCTION public.append_ingress_v1(text, bigint, uuid, bytea) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.lock_next_ingress_v1(text, bigint, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ingress_authority_v1(text, bigint, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.decide_ingress_v1(text, bigint, uuid, bigint, text, text) FROM PUBLIC;
