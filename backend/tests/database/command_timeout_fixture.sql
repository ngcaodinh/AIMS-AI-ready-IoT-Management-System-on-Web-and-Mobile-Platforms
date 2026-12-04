/* Owned timeout writer for an already-durable attempt. No dispatcher or production grants. */
BEGIN;
GRANT UPDATE (outcome,terminal_at) ON public.commands TO iot_command_lab_owner;
GRANT UPDATE (unresolved_command_id) ON public.actuator_states TO iot_command_lab_owner;
GRANT INSERT (workspace_id,occurrence_id,source_kind,command_id,occurrence_type,public_event_type,
    occurred_at,committed_at,immutable_payload) ON public.event_occurrences TO iot_command_lab_owner;
GRANT INSERT ON public.outbox_events TO iot_command_lab_owner;
SET ROLE iot_command_lab_owner;

CREATE FUNCTION command_lab.timeout_attempt(target_attempt uuid) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    profile command_lab.profile%ROWTYPE;
    attempt public.command_final_attempts%ROWTYPE;
    settled_at timestamptz;
    revision_new bigint;
BEGIN
    SELECT * INTO STRICT profile FROM command_lab.profile WHERE claimant_login=session_user;
    SELECT * INTO attempt FROM public.command_final_attempts
    WHERE attempt_id=target_attempt AND workspace_id=profile.workspace_id AND device_id=profile.device_id
        AND broker_slot=profile.broker_slot;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM 1 FROM public.workspaces WHERE workspace_id=attempt.workspace_id FOR UPDATE;
    PERFORM 1 FROM public.devices
    WHERE (workspace_id,device_id)=(attempt.workspace_id,attempt.device_id) FOR UPDATE;
    PERFORM 1 FROM public.actuator_states
    WHERE (workspace_id,device_id,stream_key)=(attempt.workspace_id,attempt.device_id,attempt.stream_key) FOR UPDATE;
    settled_at := clock_timestamp();
    UPDATE public.commands SET state='TIMED_OUT',outcome='UNKNOWN',terminal_at=settled_at,revision=revision+1
    WHERE (workspace_id,device_id,stream_key,command_id,admission_order)
        =(attempt.workspace_id,attempt.device_id,attempt.stream_key,attempt.command_id,attempt.admission_order)
      AND state IN ('DISPATCHING','DISPATCHED','ACCEPTED') AND dispatch_intent_at IS NOT NULL
      AND deadline_at<=settled_at AND revision<9007199254740991
    RETURNING revision INTO revision_new;
    IF NOT FOUND THEN RETURN NULL; END IF;

    UPDATE public.actuator_states SET unresolved_command_id=NULL
    WHERE (workspace_id,device_id,stream_key)=(attempt.workspace_id,attempt.device_id,attempt.stream_key)
      AND unresolved_command_id=attempt.command_id AND last_admission_order=attempt.admission_order;
    INSERT INTO public.event_occurrences
        (workspace_id,occurrence_id,source_kind,command_id,occurrence_type,public_event_type,
         occurred_at,committed_at,immutable_payload)
    VALUES(attempt.workspace_id,gen_random_uuid(),'COMMAND',attempt.command_id,'COMMAND_TERMINAL','command.completed',
        settled_at,settled_at,jsonb_build_object('deviceId',attempt.device_id,'commandId',attempt.command_id,
            'actuatorKey',attempt.stream_key,'state','TIMED_OUT','outcome','UNKNOWN',
            'completedAt',to_char(settled_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
    INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
    VALUES(gen_random_uuid(),attempt.workspace_id,'command.updated:'||attempt.command_id||':'||revision_new,'command.updated',1,
        jsonb_build_object('resourceId',attempt.command_id,'revision',revision_new,
            'occurredAt',to_char(settled_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'data',jsonb_build_object('deviceId',attempt.device_id)));
    RETURN revision_new;
END
$$;

REVOKE ALL ON FUNCTION command_lab.timeout_attempt(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.timeout_attempt(uuid) TO iot_command_lab_claim;
RESET ROLE;
COMMIT;
