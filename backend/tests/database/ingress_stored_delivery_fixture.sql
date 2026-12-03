/* Chỉ nạp trong PostgreSQL disposable. Không đăng ký migration hay cấp quyền runtime sản phẩm. */
CREATE SCHEMA ingress_delivery_fixture;
REVOKE ALL ON SCHEMA ingress_delivery_fixture FROM PUBLIC;
CREATE TABLE ingress_delivery_fixture.publisher_slots (
    publisher name PRIMARY KEY,
    broker_slot text NOT NULL UNIQUE REFERENCES public.ingress_slots (broker_slot)
);

/* Param: slot_name..target_message — kiểm lại receipt đã commit và đúng phiên nhận tại thời điểm giao.
 * Output: boolean duy nhất; issuer, record và receipt thô không rời database.
 */
CREATE FUNCTION ingress_delivery_fixture.can_deliver_stored(
    slot_name text, slot_term bigint, slot_incarnation uuid, record_sequence bigint,
    target_connection uuid, target_credential uuid, target_boot uuid, target_message uuid
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $routine$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    entry public.ingress_journal%ROWTYPE;
    expected_binding jsonb;
    packet jsonb;
    scope_workspace uuid;
    scope_device uuid;
BEGIN
    SELECT s.* INTO slot FROM public.ingress_slots s
    JOIN ingress_delivery_fixture.publisher_slots p USING (broker_slot)
    WHERE s.broker_slot = slot_name AND p.publisher = session_user
    FOR UPDATE OF s;
    IF NOT FOUND OR slot.term IS DISTINCT FROM slot_term OR slot.incarnation IS DISTINCT FROM slot_incarnation
        OR slot.lease_until <= clock_timestamp() OR record_sequence IS NULL
        OR record_sequence > slot.consumer_cursor THEN RETURN false; END IF;

    SELECT * INTO entry FROM public.ingress_journal
    WHERE (broker_slot,term,incarnation,sequence)=(slot_name,slot_term,slot_incarnation,record_sequence);
    IF NOT FOUND OR entry.decision IS DISTINCT FROM 'ADMITTED'
        OR entry.reason NOT IN ('APPLIED','DUPLICATE') THEN RETURN false; END IF;
    expected_binding := entry.record->'binding';
    scope_workspace := (expected_binding->>'workspaceId')::uuid;
    scope_device := (expected_binding->>'deviceId')::uuid;
    IF entry.record->>'topic' IS DISTINCT FROM ('iot/v1/devices/' || scope_device::text || '/telemetry')
        OR expected_binding->>'connectionId' IS DISTINCT FROM target_connection::text
        OR expected_binding->>'credentialId' IS DISTINCT FROM target_credential::text
        OR NOT public.ingress_authority_v1(slot_name,slot_term,slot_incarnation,expected_binding)
        THEN RETURN false; END IF;

    packet := convert_from(decode(entry.record->>'payloadBase64','base64'),'UTF8')::jsonb;
    IF (packet->>'bootId')::uuid IS DISTINCT FROM target_boot
        OR (packet->>'messageId')::uuid IS DISTINCT FROM target_message THEN RETURN false; END IF;
    RETURN slot.lease_until > clock_timestamp() AND EXISTS (
        SELECT 1
        FROM public.ingress_device_authority a
        JOIN public.device_runtime r USING (workspace_id,device_id)
        JOIN public.device_boot_sessions b ON (b.workspace_id,b.device_id,b.boot_id)=
                                             (r.workspace_id,r.device_id,r.current_boot_id)
        JOIN public.telemetry_receipts t ON (t.workspace_id,t.device_id,t.boot_id,t.message_id)=
                                           (r.workspace_id,r.device_id,b.boot_id,target_message::text)
        WHERE (a.workspace_id,a.device_id)=(scope_workspace,scope_device)
          AND r.current_boot_id=target_boot::text AND b.retired_at IS NULL
          AND r.maintenance='NONE' AND b.connection_generation=a.connection_generation
          AND r.connection_generation=a.connection_generation
          AND b.credential_generation=(expected_binding->>'credentialGeneration')::bigint
    );
END
$routine$;
REVOKE ALL ON FUNCTION ingress_delivery_fixture.can_deliver_stored(text,bigint,uuid,bigint,uuid,uuid,uuid,uuid)
FROM PUBLIC;
