/* Disposable result isolation and ACCEPTED handler. Terminal results remain closed. */
BEGIN;
GRANT USAGE ON SCHEMA command_lab TO command_consumer;
GRANT SELECT (broker_slot,term,incarnation,sequence,record,reason)
    ON public.ingress_journal TO iot_command_lab_owner;
GRANT SELECT (workspace_id,command_id,result_phase,payload_digest)
    ON public.command_result_receipts TO iot_command_lab_owner;
GRANT INSERT ON public.command_result_receipts,public.outbox_events TO iot_command_lab_owner;
GRANT EXECUTE ON FUNCTION public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO iot_command_lab_owner;
REVOKE ALL ON FUNCTION public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) FROM command_consumer;
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO command_producer;

SET ROLE iot_command_lab_owner;
CREATE FUNCTION command_lab.decide_non_result(sequence_id bigint, verdict text, reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    topic text;
BEGIN
    SELECT * INTO STRICT slot FROM public.ingress_slots
    WHERE consumer_role=session_user AND broker_slot='command-lab' FOR UPDATE;
    SELECT j.record->>'topic' INTO STRICT topic FROM public.ingress_journal j
    WHERE (j.broker_slot,j.term,j.incarnation,j.sequence)=(slot.broker_slot,slot.term,slot.incarnation,sequence_id);
    IF right(topic,8)='/results' THEN
        RAISE EXCEPTION 'result requires typed settlement' USING ERRCODE='42501';
    END IF;
    RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,verdict,reason);
END
$$;

CREATE FUNCTION command_lab.accept_result(sequence_id bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    slot public.ingress_slots%ROWTYPE;
    entry record;
    authority public.ingress_device_authority%ROWTYPE;
    attempt public.command_final_attempts%ROWTYPE;
    ledger public.commands%ROWTYPE;
    existing_digest bytea;
    scope_workspace uuid;
    scope_device uuid;
    payload_text text;
    wire jsonb;
    wire_command text;
    received timestamptz;
    digest bytea;
    revision_new bigint;
BEGIN
    SELECT * INTO STRICT slot FROM public.ingress_slots
    WHERE consumer_role=session_user AND broker_slot='command-lab' FOR UPDATE;
    IF slot.lease_until<=clock_timestamp() THEN
        RAISE EXCEPTION 'result consumer fenced' USING ERRCODE='42501';
    END IF;
    SELECT j.record,j.reason INTO STRICT entry FROM public.ingress_journal j
    WHERE (j.broker_slot,j.term,j.incarnation,j.sequence)=(slot.broker_slot,slot.term,slot.incarnation,sequence_id);
    IF sequence_id>slot.consumer_cursor+1 OR entry.record->>'type' IS DISTINCT FROM 'INGRESS' THEN
        RAISE EXCEPTION 'result head unavailable' USING ERRCODE='22023';
    END IF;
    scope_workspace := (entry.record->'binding'->>'workspaceId')::uuid;
    scope_device := (entry.record->'binding'->>'deviceId')::uuid;
    IF entry.record->>'topic' IS DISTINCT FROM 'iot/v1/devices/'||scope_device::text||'/results' THEN
        RAISE EXCEPTION 'result topic unavailable' USING ERRCODE='42501';
    END IF;
    IF octet_length(entry.record->>'payloadBase64')>5464 THEN
        RAISE EXCEPTION 'result payload unavailable' USING ERRCODE='22023';
    END IF;
    payload_text := convert_from(decode(entry.record->>'payloadBase64','base64'),'UTF8');
    IF octet_length(payload_text)>4096 OR payload_text IS NOT JSON OBJECT WITH UNIQUE KEYS THEN
        RAISE EXCEPTION 'result payload unavailable' USING ERRCODE='22023';
    END IF;
    wire := payload_text::jsonb;
    wire_command := wire->>'commandId';
    IF wire->'state' IS DISTINCT FROM '"ACCEPTED"'::jsonb OR wire->'resultCode' IS DISTINCT FROM '"ACCEPTED"'::jsonb
        OR wire-ARRAY['commandId','state','resultCode']<>'{}'::jsonb OR jsonb_typeof(wire->'commandId')<>'string'
        OR wire_command IS NULL OR wire_command !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
        RAISE EXCEPTION 'unsupported result payload' USING ERRCODE='22023';
    END IF;
    /* ACCEPTED has exactly three ASCII string fields, so this ordering is RFC 8785. */
    digest := sha256(convert_to('{"commandId":'||to_jsonb(wire_command)::text||
        ',"resultCode":"ACCEPTED","state":"ACCEPTED"}','UTF8'));
    received := (entry.record->>'receivedAt')::timestamptz;

    PERFORM 1 FROM public.workspaces WHERE workspace_id=scope_workspace FOR UPDATE;
    PERFORM 1 FROM public.devices WHERE (workspace_id,device_id)=(scope_workspace,scope_device) FOR UPDATE;
    SELECT * INTO STRICT authority FROM public.ingress_device_authority
    WHERE (workspace_id,device_id,broker_slot,term,incarnation)
      =(scope_workspace,scope_device,slot.broker_slot,slot.term,slot.incarnation)
      AND binding=entry.record->'binding';
    SELECT * INTO STRICT attempt FROM public.command_final_attempts
    WHERE (workspace_id,device_id,command_id)=(scope_workspace,scope_device,wire_command::uuid)
      AND broker_slot=slot.broker_slot AND credential_id=(authority.binding->>'credentialId')::uuid
      AND credential_generation=(authority.binding->>'credentialGeneration')::bigint;
    IF NOT EXISTS (
        SELECT FROM public.device_runtime r JOIN public.device_boot_sessions b
          ON (b.workspace_id,b.device_id,b.boot_id)=(r.workspace_id,r.device_id,r.current_boot_id)
        WHERE (r.workspace_id,r.device_id,r.current_boot_id)=(scope_workspace,scope_device,attempt.boot_id)
          AND r.connection_generation=authority.connection_generation
          AND b.connection_generation=authority.connection_generation
          AND b.credential_generation=attempt.credential_generation AND b.retired_at IS NULL
    ) THEN
        RAISE EXCEPTION 'result boot fenced' USING ERRCODE='42501';
    END IF;
    PERFORM 1 FROM public.actuator_states WHERE (workspace_id,device_id,stream_key)
        =(scope_workspace,scope_device,attempt.stream_key) FOR UPDATE;
    SELECT * INTO STRICT ledger FROM public.commands WHERE (workspace_id,device_id,command_id)
        =(scope_workspace,scope_device,attempt.command_id) FOR UPDATE;
    SELECT payload_digest INTO existing_digest FROM public.command_result_receipts WHERE (workspace_id,command_id,result_phase)
        =(scope_workspace,attempt.command_id,'ACCEPTED');
    IF FOUND THEN
        IF existing_digest<>digest THEN
            RAISE EXCEPTION 'result digest conflict' USING ERRCODE='23505';
        END IF;
        RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,
            'ADMITTED',CASE WHEN entry.reason='APPLIED' THEN 'APPLIED' ELSE 'DUPLICATE' END);
    END IF;
    IF ledger.state NOT IN ('DISPATCHING','DISPATCHED') OR ledger.dispatch_intent_at IS NULL
        OR received<attempt.claimed_at OR received>=ledger.deadline_at OR received>clock_timestamp()
        OR ledger.revision>=9007199254740991 THEN
        RAISE EXCEPTION 'acceptance ineligible' USING ERRCODE='42501';
    END IF;
    INSERT INTO public.command_result_receipts
        (workspace_id,command_id,result_phase,device_id,boot_id,credential_generation,payload_digest,received_at,result_snapshot)
    VALUES(scope_workspace,attempt.command_id,'ACCEPTED',scope_device,attempt.boot_id,attempt.credential_generation,
        digest,received,'{"schemaVersion":1,"classification":"ACCEPTED","result":{"state":"ACCEPTED","resultCode":"ACCEPTED","reported":null,"appliedAt":null}}');
    UPDATE public.commands SET state='ACCEPTED',revision=revision+1
    WHERE (workspace_id,command_id)=(scope_workspace,attempt.command_id) RETURNING revision INTO revision_new;
    INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
    VALUES(gen_random_uuid(),scope_workspace,'command.updated:'||attempt.command_id||':'||revision_new,'command.updated',1,
        jsonb_build_object('resourceId',attempt.command_id,'revision',revision_new,
            'occurredAt',to_char(received AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'data',jsonb_build_object('deviceId',scope_device)));
    RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,'ADMITTED','APPLIED');
END
$$;
REVOKE ALL ON FUNCTION command_lab.decide_non_result(bigint,text,text),command_lab.accept_result(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.decide_non_result(bigint,text,text),command_lab.accept_result(bigint) TO command_consumer;
RESET ROLE;
COMMIT;
