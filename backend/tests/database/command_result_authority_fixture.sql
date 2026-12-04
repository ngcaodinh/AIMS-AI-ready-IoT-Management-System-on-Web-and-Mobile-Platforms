/* Disposable result isolation for ACCEPTED and Boolean terminal results. */
BEGIN;
GRANT USAGE ON SCHEMA command_lab TO command_consumer;
GRANT SELECT (broker_slot,term,incarnation,sequence,record,reason)
    ON public.ingress_journal TO iot_command_lab_owner;
GRANT SELECT (workspace_id,command_id,result_phase,payload_digest)
    ON public.command_result_receipts TO iot_command_lab_owner;
GRANT INSERT ON public.command_result_receipts,public.outbox_events TO iot_command_lab_owner;
GRANT UPDATE (outcome,terminal_at) ON public.commands TO iot_command_lab_owner;
GRANT UPDATE (last_reported_value,last_reported_at,reported_source,unresolved_command_id)
    ON public.actuator_states TO iot_command_lab_owner;
GRANT INSERT (workspace_id,occurrence_id,source_kind,command_id,occurrence_type,public_event_type,
    occurred_at,committed_at,immutable_payload) ON public.event_occurrences TO iot_command_lab_owner;
GRANT INSERT ON public.command_evidence TO iot_command_lab_owner;
GRANT INSERT (workspace_id,command_id,resolution_status,device_evidence_id,reason_code),
    UPDATE (resolution_status,device_evidence_id,reason_code), SELECT (workspace_id,command_id,reason_code)
    ON public.command_resolutions TO iot_command_lab_owner;
GRANT EXECUTE ON FUNCTION public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) TO iot_command_lab_owner;
REVOKE ALL ON FUNCTION public.decide_ingress_v1(text,bigint,uuid,bigint,text,text) FROM command_consumer;
GRANT EXECUTE ON FUNCTION public.append_ingress_v1(text,bigint,uuid,bytea) TO command_producer;
GRANT EXECUTE ON FUNCTION public.lock_next_ingress_v1(text,bigint,uuid) TO command_consumer;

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
    phase text;
    code text;
    reported jsonb;
    applied timestamptz;
    canonical text;
    snapshot jsonb;
    evidence_id uuid;
    new_terminal boolean;
    late_terminal boolean;
    settled_at timestamptz;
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
    phase := wire->>'state';
    code := wire->>'resultCode';
    IF wire-ARRAY['commandId','state','resultCode','reported','appliedAt']<>'{}'::jsonb
        OR jsonb_typeof(wire->'commandId')<>'string'
        OR wire_command IS NULL OR wire_command !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
        RAISE EXCEPTION 'unsupported result payload' USING ERRCODE='22023';
    END IF;
    IF NOT coalesce(
        (phase='ACCEPTED' AND code='ACCEPTED' AND NOT (wire ?| ARRAY['reported','appliedAt']))
        OR (phase='SUCCEEDED' AND code='APPLIED' AND wire ?& ARRAY['reported','appliedAt'])
        OR (phase='FAILED' AND code IN ('EXPIRED','CLOCK_UNSYNCED','CAPABILITY_INVALID',
            'DEVICE_MAINTENANCE','APPLY_FAILED','READBACK_FAILED','READBACK_MISMATCH')),false)
    THEN RAISE EXCEPTION 'unsupported result phase' USING ERRCODE='22023'; END IF;
    IF wire ? 'appliedAt' THEN
        IF jsonb_typeof(wire->'appliedAt') IS DISTINCT FROM 'string'
          OR wire->>'appliedAt' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-5][0-9]\.[0-9]{3}Z$'
          OR NOT pg_input_is_valid(wire->>'appliedAt','timestamptz') THEN
            RAISE EXCEPTION 'unsupported result clock value' USING ERRCODE='22023';
        END IF;
        applied := (wire->>'appliedAt')::timestamptz;
    END IF;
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
    IF phase<>'ACCEPTED' AND ledger.value_type<>'BOOLEAN' THEN
        RAISE EXCEPTION 'only pinned Boolean terminal results are enabled in this fixture' USING ERRCODE='22023';
    END IF;
    IF wire ? 'reported' THEN
        reported := wire->'reported';
        IF jsonb_typeof(reported) IS DISTINCT FROM 'object'
          OR NOT (reported ? ledger.stream_key) OR reported-ledger.stream_key<>'{}'::jsonb
          OR jsonb_typeof(reported->ledger.stream_key) IS DISTINCT FROM 'boolean'
          OR (phase='SUCCEEDED' AND reported->ledger.stream_key IS DISTINCT FROM to_jsonb(ledger.boolean_value))
        THEN RAISE EXCEPTION 'result readback does not match pinned capability' USING ERRCODE='22023'; END IF;
    END IF;
    /* The validated wire subset consists only of ASCII strings and one Boolean reported value. */
    canonical := '{'||CASE WHEN applied IS NOT NULL THEN '"appliedAt":'||(wire->'appliedAt')::text||',' ELSE '' END
        ||'"commandId":'||(wire->'commandId')::text
        ||CASE WHEN reported IS NOT NULL THEN ',"reported":{'||to_jsonb(ledger.stream_key)::text||':'||
            (reported->ledger.stream_key)::text||'}' ELSE '' END
        ||',"resultCode":'||(wire->'resultCode')::text||',"state":'||(wire->'state')::text||'}';
    digest := sha256(convert_to(canonical,'UTF8'));
    IF phase<>'ACCEPTED' AND (SELECT count(*) FROM public.command_result_receipts WHERE
        (workspace_id,command_id)=(scope_workspace,attempt.command_id)
        AND result_phase IN ('SUCCEEDED','FAILED'))>1 THEN
        RAISE EXCEPTION 'ambiguous historical terminal slot' USING ERRCODE='23505';
    END IF;
    SELECT payload_digest INTO existing_digest FROM public.command_result_receipts WHERE
        (workspace_id,command_id)=(scope_workspace,attempt.command_id)
        AND (CASE WHEN phase='ACCEPTED' THEN result_phase='ACCEPTED' ELSE result_phase IN ('SUCCEEDED','FAILED') END)
    LIMIT 1;
    IF FOUND THEN
        IF existing_digest<>digest THEN
            IF sequence_id>slot.consumer_cursor THEN
                INSERT INTO public.command_evidence(workspace_id,command_evidence_id,command_id,evidence_type,
                    received_at,payload_digest,sanitized_payload)
                VALUES(scope_workspace,gen_random_uuid(),attempt.command_id,'CONFLICTING_RESULT',received,digest,
                    jsonb_build_object('schemaVersion',1,'phase',CASE WHEN phase='ACCEPTED' THEN phase ELSE 'TERMINAL' END,
                        'reason','RESULT_BODY_CONFLICT'));
            END IF;
            RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,'REJECTED','INELIGIBLE');
        END IF;
        RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,
            'ADMITTED',CASE WHEN entry.reason='APPLIED' THEN 'APPLIED' ELSE 'DUPLICATE' END);
    END IF;
    IF ledger.dispatch_intent_at IS NULL OR received<attempt.claimed_at OR received>clock_timestamp()
        OR ledger.revision>=9007199254740991 THEN
        RAISE EXCEPTION 'result ineligible' USING ERRCODE='42501';
    END IF;
    IF phase='ACCEPTED' AND (ledger.state NOT IN ('DISPATCHING','DISPATCHED') OR received>=ledger.deadline_at) THEN
        RETURN public.decide_ingress_v1(slot.broker_slot,slot.term,slot.incarnation,sequence_id,'REJECTED','INELIGIBLE');
    END IF;
    IF phase<>'ACCEPTED' AND ledger.state NOT IN ('DISPATCHING','DISPATCHED','ACCEPTED','TIMED_OUT') THEN
        RAISE EXCEPTION 'terminal result ineligible' USING ERRCODE='42501';
    END IF;

    late_terminal := phase<>'ACCEPTED' AND (ledger.state='TIMED_OUT' OR received>=ledger.deadline_at);
    new_terminal := phase<>'ACCEPTED' AND ledger.state<>'TIMED_OUT';
    settled_at := clock_timestamp();
    snapshot := jsonb_build_object('state',phase,'resultCode',code,'reported',reported,'appliedAt',wire->'appliedAt');
    INSERT INTO public.command_result_receipts
        (workspace_id,command_id,result_phase,device_id,boot_id,credential_generation,payload_digest,received_at,result_snapshot)
    VALUES(scope_workspace,attempt.command_id,phase,scope_device,attempt.boot_id,attempt.credential_generation,
        digest,received,jsonb_build_object('schemaVersion',1,'classification',
            CASE WHEN phase='ACCEPTED' THEN 'ACCEPTED' WHEN late_terminal THEN 'LATE_TERMINAL'
                 ELSE 'TIMELY_TERMINAL' END,'result',snapshot));
    UPDATE public.commands SET state=CASE WHEN late_terminal THEN 'TIMED_OUT' ELSE phase END,
        outcome=CASE WHEN phase='ACCEPTED' THEN 'PENDING' WHEN late_terminal THEN 'UNKNOWN' ELSE phase END,
        terminal_at=CASE WHEN new_terminal THEN settled_at ELSE terminal_at END,revision=revision+1
    WHERE (workspace_id,command_id)=(scope_workspace,attempt.command_id) RETURNING revision INTO revision_new;

    IF new_terminal THEN
        INSERT INTO public.event_occurrences(workspace_id,occurrence_id,source_kind,command_id,
            occurrence_type,public_event_type,occurred_at,committed_at,immutable_payload)
        VALUES(scope_workspace,gen_random_uuid(),'COMMAND',attempt.command_id,'COMMAND_TERMINAL','command.completed',
            settled_at,settled_at,jsonb_build_object('deviceId',scope_device,'commandId',attempt.command_id,
                'actuatorKey',attempt.stream_key,'state',CASE WHEN late_terminal THEN 'TIMED_OUT' ELSE phase END,
                'outcome',CASE WHEN late_terminal THEN 'UNKNOWN' ELSE phase END,
                'completedAt',to_char(settled_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
        UPDATE public.actuator_states SET unresolved_command_id=NULL
        WHERE (workspace_id,device_id,stream_key)=(scope_workspace,scope_device,attempt.stream_key)
          AND last_admission_order=attempt.admission_order AND unresolved_command_id=attempt.command_id;
    END IF;
    IF late_terminal THEN
        evidence_id := gen_random_uuid();
        INSERT INTO public.command_evidence(workspace_id,command_evidence_id,command_id,evidence_type,
            received_at,payload_digest,sanitized_payload)
        VALUES(scope_workspace,evidence_id,attempt.command_id,'LATE_RESULT',received,digest,
            jsonb_build_object('schemaVersion',1,'result',snapshot));
        INSERT INTO public.command_resolutions AS current_resolution
            (workspace_id,command_id,resolution_status,device_evidence_id,reason_code)
        VALUES(scope_workspace,attempt.command_id,'DEVICE_CONFIRMED_LATE',evidence_id,'DEVICE_CONFIRMED_LATE')
        ON CONFLICT(workspace_id,command_id) DO UPDATE SET resolution_status=excluded.resolution_status,
            device_evidence_id=excluded.device_evidence_id,
            reason_code=CASE WHEN current_resolution.reason_code='ACKNOWLEDGED_UNKNOWN'
                THEN current_resolution.reason_code ELSE excluded.reason_code END;
    ELSIF new_terminal AND reported IS NOT NULL AND applied IS NOT NULL THEN
        UPDATE public.actuator_states SET last_reported_value=reported->attempt.stream_key,
            last_reported_at=applied,reported_source='DEVICE_RESULT'
        WHERE (workspace_id,device_id,stream_key)=(scope_workspace,scope_device,attempt.stream_key)
          AND last_admission_order=attempt.admission_order
          AND (unresolved_command_id IS NULL OR unresolved_command_id=attempt.command_id)
          AND (last_reported_at IS NULL OR last_reported_at<applied);
    END IF;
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
