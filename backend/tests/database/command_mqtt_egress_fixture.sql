/* Owned-only broker bridge. The fixture owner sets publisher_login for the exact profile. */
BEGIN;
GRANT USAGE ON SCHEMA command_lab TO iot_command_lab_publisher;
SET ROLE iot_command_lab_owner;
CREATE TABLE command_lab.egress_grants (
    attempt uuid PRIMARY KEY,
    connection uuid NOT NULL,
    publisher name NOT NULL
);

CREATE FUNCTION command_lab.take_egress(target_attempt uuid,target_connection uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    profile command_lab.profile%ROWTYPE;
    payload text;
BEGIN
    SELECT * INTO STRICT profile FROM command_lab.profile WHERE publisher_login=session_user;
    IF NOT command_lab.delivery_current(target_attempt) THEN RETURN NULL; END IF;
    SELECT jsonb_build_object('commandId',c.command_id,'type','SET_VALUE',
        'params',jsonb_build_object('key',c.stream_key,'value',
            coalesce(to_jsonb(c.numeric_value),to_jsonb(c.boolean_value),to_jsonb(c.text_value))),
        'issuedAt',to_char(c.admitted_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'expiresAt',to_char(c.deadline_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'correlationId',o.payload->'correlationId')::text INTO payload
    FROM public.command_final_attempts a
    JOIN public.commands c USING(workspace_id,command_id,device_id,stream_key,admission_order)
    JOIN public.outbox_events o ON o.workspace_id=c.workspace_id AND
        o.event_key='COMMAND_DISPATCH_REQUESTED:'||c.command_id::text
    WHERE a.workspace_id=profile.workspace_id AND a.device_id=profile.device_id
        AND a.attempt_id=target_attempt AND a.connection_id=target_connection
        AND o.event_type='COMMAND_DISPATCH_REQUESTED' AND o.payload_schema_version=1;
    IF payload IS NULL THEN RETURN NULL; END IF;
    PERFORM set_config('synchronous_commit','on',true);
    INSERT INTO command_lab.egress_grants VALUES(target_attempt,target_connection,session_user)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN payload;
END
$$;

CREATE FUNCTION command_lab.egress_current(target_attempt uuid,target_connection uuid) RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
SELECT EXISTS (SELECT FROM command_lab.egress_grants
    WHERE attempt=target_attempt AND connection=target_connection AND publisher=session_user)
    AND command_lab.delivery_current(target_attempt)
$$;

REVOKE ALL ON FUNCTION command_lab.take_egress(uuid,uuid),command_lab.egress_current(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.take_egress(uuid,uuid),command_lab.egress_current(uuid,uuid)
    TO iot_command_lab_publisher;
RESET ROLE;
COMMIT;
