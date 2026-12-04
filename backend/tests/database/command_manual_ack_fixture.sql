/* Explicit session binding for the owned reconciliation login. No ordinary app grants. */
BEGIN;
GRANT USAGE ON SCHEMA command_lab TO iot_command_lab_ack;
GRANT SELECT (command_id,workspace_id,user_id,route_key,key_digest,request_digest,expires_at,
    state,response_status,sanitized_result) ON public.workspace_idempotency_records TO iot_command_lab_owner;
GRANT INSERT (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,
    admitted_at,expires_at,state,response_status,sanitized_result,command_id)
    ON public.workspace_idempotency_records TO iot_command_lab_owner;
GRANT SELECT (workspace_id,command_id,resolution_status),
    INSERT (resolved_by_user_id,resolved_at,manual_observation,resolution_reason)
    ON public.command_resolutions TO iot_command_lab_owner;
GRANT SELECT (resolved_by_user_id,resolved_at,manual_observation,resolution_reason,device_evidence_id)
    ON public.command_resolutions TO iot_command_lab_owner;
GRANT SELECT (workspace_id,command_id,result_phase,received_at,result_snapshot,payload_digest)
    ON public.command_result_receipts TO iot_command_lab_owner;
GRANT SELECT (workspace_id,command_id,command_evidence_id,evidence_type,received_at,payload_digest,sanitized_payload)
    ON public.command_evidence TO iot_command_lab_owner;
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,correlation_id,
    client_type,resource_type,resource_id,reason_code) ON public.audit_events TO iot_command_lab_owner;
GRANT SELECT (client_type) ON public.sessions TO iot_command_lab_owner;
SET ROLE iot_command_lab_owner;

CREATE TABLE command_lab.ack_actor (
    login name PRIMARY KEY,
    workspace_id uuid NOT NULL REFERENCES command_lab.profile (workspace_id),
    session_id uuid NOT NULL
);

/* Role-bound fixture actor with current IAM recheck, Command scope, replay then CAS. */
CREATE FUNCTION command_lab.acknowledge_unknown(target_command uuid,expected_revision bigint,
    key_digest bytea,request_digest bytea,note text,observation boolean DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    bound_actor command_lab.ack_actor%ROWTYPE;
    profile command_lab.profile%ROWTYPE;
    ledger public.commands%ROWTYPE;
    existing public.workspace_idempotency_records%ROWTYPE;
    target_owner uuid;
    actor uuid;
    transport text;
    member_role text;
    workspace_state text;
    stamp timestamptz;
    route text := 'POST /api/v1/commands/'||target_command::text||'/acknowledge-unknown';
    response jsonb;
BEGIN
    SELECT * INTO STRICT bound_actor FROM command_lab.ack_actor WHERE login=session_user;
    SELECT * INTO STRICT profile FROM command_lab.profile WHERE workspace_id=bound_actor.workspace_id;
    SELECT s.user_id INTO actor FROM public.sessions s WHERE s.session_id=bound_actor.session_id;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM 1 FROM public.users WHERE user_id=actor AND account_status='ACTIVE'
        AND NOT must_change_password FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT s.client_type INTO transport FROM public.sessions s WHERE s.session_id=bound_actor.session_id
      AND s.user_id=actor AND s.revoked_at IS NULL AND NOT s.limited FOR SHARE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT status INTO workspace_state FROM public.workspaces WHERE workspace_id=profile.workspace_id FOR UPDATE;
    IF workspace_state NOT IN ('ACTIVE','SUSPENDED') THEN RETURN NULL; END IF;
    SELECT m.role INTO member_role FROM public.memberships m JOIN public.membership_grants g
      ON (m.workspace_id,m.user_id,m.current_grant_generation)=(g.workspace_id,g.user_id,g.grant_generation)
    WHERE m.workspace_id=profile.workspace_id AND m.user_id=actor AND m.status='ACTIVE' AND g.revoked_at IS NULL
    FOR SHARE OF m,g;
    IF NOT FOUND OR (workspace_state='SUSPENDED' AND member_role<>'ADMIN') THEN RETURN NULL; END IF;
    SELECT owner_user_id INTO target_owner FROM public.devices
    WHERE (workspace_id,device_id)=(profile.workspace_id,profile.device_id) FOR UPDATE;
    IF NOT FOUND OR (member_role<>'ADMIN' AND target_owner<>actor) THEN RETURN NULL; END IF;
    SELECT * INTO ledger FROM public.commands
    WHERE (workspace_id,device_id,command_id)=(profile.workspace_id,profile.device_id,target_command);
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF expected_revision IS NULL OR expected_revision NOT BETWEEN 1 AND 9007199254740991
      OR octet_length(key_digest) IS DISTINCT FROM 32 OR octet_length(request_digest) IS DISTINCT FROM 32
      OR note IS NULL OR char_length(note) NOT BETWEEN 1 AND 1000 OR normalize(btrim(note),NFC)<>note
      OR (observation IS NOT NULL AND ledger.value_type<>'BOOLEAN')
    THEN RAISE EXCEPTION 'invalid reconciliation input' USING ERRCODE='22023'; END IF;
    PERFORM 1 FROM public.actuator_states
      WHERE (workspace_id,device_id,stream_key)=(profile.workspace_id,profile.device_id,ledger.stream_key) FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT * INTO STRICT ledger FROM public.commands
      WHERE (workspace_id,device_id,command_id)=(profile.workspace_id,profile.device_id,target_command) FOR UPDATE;
    stamp := clock_timestamp();
    IF NOT EXISTS (SELECT FROM public.sessions WHERE session_id=bound_actor.session_id AND expires_at>stamp)
      THEN RETURN NULL; END IF;
    SELECT i.request_digest,i.expires_at,i.state,i.response_status,i.sanitized_result
      INTO existing.request_digest,existing.expires_at,existing.state,existing.response_status,existing.sanitized_result
    FROM public.workspace_idempotency_records i WHERE i.workspace_id=profile.workspace_id AND i.user_id=actor
      AND i.route_key=route AND i.key_digest=acknowledge_unknown.key_digest AND i.command_id=target_command;
    IF FOUND THEN
        IF existing.expires_at<=stamp OR existing.request_digest<>request_digest
          OR existing.state<>'COMPLETED' OR existing.response_status<>200
        THEN RAISE EXCEPTION 'reconciliation intent unavailable' USING ERRCODE='23505'; END IF;
        RETURN existing.sanitized_result;
    END IF;
    IF ledger.revision<>expected_revision THEN
        RAISE EXCEPTION 'reconciliation revision changed' USING ERRCODE='40001';
    END IF;
    IF ledger.revision=9007199254740991 OR ledger.state<>'TIMED_OUT' OR ledger.outcome<>'UNKNOWN'
      OR EXISTS(SELECT FROM public.command_resolutions r WHERE r.workspace_id=profile.workspace_id
        AND r.command_id=target_command AND r.resolution_status<>'UNRESOLVED')
    THEN RETURN NULL; END IF;

    INSERT INTO public.command_resolutions(workspace_id,command_id,resolution_status,resolved_by_user_id,
      resolved_at,manual_observation,reason_code,resolution_reason)
    VALUES(profile.workspace_id,target_command,'ACKNOWLEDGED_UNKNOWN',actor,stamp,
      CASE WHEN observation IS NULL THEN NULL ELSE jsonb_build_object(
        'source','MANUAL_OBSERVATION','value',observation,'actorId',actor,'recordedAt',stamp) END,
      'ACKNOWLEDGED_UNKNOWN',note);
    UPDATE public.commands c SET revision=revision+1
      WHERE (c.workspace_id,c.command_id)=(profile.workspace_id,target_command) RETURNING revision INTO expected_revision;
    response := jsonb_build_object('id',target_command,'revision',expected_revision,
        'outcome','UNKNOWN','resolutionStatus','ACKNOWLEDGED_UNKNOWN');
    INSERT INTO public.workspace_idempotency_records(workspace_id,idempotency_record_id,user_id,route_key,
        key_digest,request_digest,admitted_at,expires_at,state,response_status,sanitized_result,command_id)
    VALUES(profile.workspace_id,gen_random_uuid(),actor,route,key_digest,request_digest,
        stamp,stamp+interval '24 hours','COMPLETED',200,response,target_command);
    INSERT INTO public.audit_events(audit_event_id,workspace_id,actor_user_id,session_id,
        event_type,outcome,correlation_id,client_type,resource_type,resource_id,reason_code)
    VALUES(gen_random_uuid(),profile.workspace_id,actor,bound_actor.session_id,'COMMAND_UNKNOWN_ACKNOWLEDGED',
        'SUCCESS',gen_random_uuid(),transport,'COMMAND',target_command::text,'ACKNOWLEDGED_UNKNOWN');
    INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
    VALUES(gen_random_uuid(),profile.workspace_id,'command.updated:'||target_command||':'||expected_revision,'command.updated',1,
        jsonb_build_object('resourceId',target_command,'revision',expected_revision,
            'occurredAt',to_char(stamp AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'data',jsonb_build_object('deviceId',profile.device_id)));
    RETURN response;
END
$$;

/* Fixture typed reader shares the bound login and checks current rights on every call. */
CREATE FUNCTION command_lab.read_reconciled(target_command uuid) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
SELECT jsonb_build_object('id',c.command_id,'state',c.state,'outcome',c.outcome,'revision',c.revision,
    'completedAt',c.terminal_at,'reported',NULL,'provenance',NULL,
    'resolutionStatus',r.resolution_status,'resolutionReason',r.resolution_reason,
    'resolvedBy',r.resolved_by_user_id,'resolvedAt',r.resolved_at,'manualObservation',r.manual_observation,
    'lateEvidence',jsonb_build_array(jsonb_build_object('id',e.command_evidence_id,'source','DEVICE_RESULT',
        'state',p.result_snapshot->'result'->'state','resultCode',p.result_snapshot->'result'->'resultCode',
        'reported',p.result_snapshot->'result'->'reported','appliedAt',p.result_snapshot->'result'->'appliedAt',
        'receivedAt',e.received_at,'bodyHash',encode(e.payload_digest,'hex'))))
FROM command_lab.ack_actor binding
JOIN command_lab.profile profile USING(workspace_id)
JOIN public.sessions s ON s.session_id=binding.session_id
JOIN public.users u ON u.user_id=s.user_id
JOIN public.workspaces w ON w.workspace_id=profile.workspace_id
JOIN public.memberships m ON (m.workspace_id,m.user_id)=(w.workspace_id,u.user_id)
JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
    =(m.workspace_id,m.user_id,m.current_grant_generation)
JOIN public.devices d ON (d.workspace_id,d.device_id)=(profile.workspace_id,profile.device_id)
JOIN public.commands c ON (c.workspace_id,c.device_id)=(d.workspace_id,d.device_id)
JOIN public.command_resolutions r ON (r.workspace_id,r.command_id)=(c.workspace_id,c.command_id)
JOIN public.command_evidence e ON (e.workspace_id,e.command_id,e.command_evidence_id)
    =(r.workspace_id,r.command_id,r.device_evidence_id)
JOIN public.command_result_receipts p ON (p.workspace_id,p.command_id)=(c.workspace_id,c.command_id)
WHERE binding.login=session_user AND c.command_id=target_command
    AND u.account_status='ACTIVE' AND NOT u.must_change_password
    AND s.revoked_at IS NULL AND NOT s.limited AND s.expires_at>clock_timestamp()
    AND m.status='ACTIVE' AND g.revoked_at IS NULL
    AND (m.role='ADMIN' OR (w.status='ACTIVE' AND d.owner_user_id=u.user_id))
    AND c.state='TIMED_OUT' AND c.outcome='UNKNOWN'
    AND r.resolution_status='DEVICE_CONFIRMED_LATE' AND e.evidence_type='LATE_RESULT'
    AND p.result_phase IN ('SUCCEEDED','FAILED') AND p.result_snapshot->>'classification'='LATE_TERMINAL'
    AND p.received_at=e.received_at AND p.payload_digest=e.payload_digest
    AND e.sanitized_payload->'result'=p.result_snapshot->'result'
    AND (SELECT count(*) FROM public.command_result_receipts peers
        WHERE (peers.workspace_id,peers.command_id)=(c.workspace_id,c.command_id)
        AND peers.result_phase IN ('SUCCEEDED','FAILED'))=1
$$;
REVOKE ALL ON FUNCTION command_lab.acknowledge_unknown(uuid,bigint,bytea,bytea,text,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.acknowledge_unknown(uuid,bigint,bytea,bytea,text,boolean) TO iot_command_lab_ack;
REVOKE ALL ON FUNCTION command_lab.read_reconciled(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.read_reconciled(uuid) TO iot_command_lab_ack;
RESET ROLE;
COMMIT;
