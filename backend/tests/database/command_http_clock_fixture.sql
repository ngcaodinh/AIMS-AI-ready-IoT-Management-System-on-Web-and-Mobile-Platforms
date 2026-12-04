/* Owned fixture only. Apply after the scoped ingress/clock schema and repository role setup. */
BEGIN;
GRANT CONNECT ON DATABASE iot_platform_lab TO iot_command_lab_issuer;
GRANT USAGE ON SCHEMA command_lab TO iot_repository_probe;
SET ROLE iot_command_lab_owner;
CREATE FUNCTION command_lab.lock_admission_clock(target_workspace uuid,target_device uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF session_user <> 'iot_repository_probe' THEN RETURN false; END IF;
    PERFORM 1 FROM command_lab.profile p JOIN public.ingress_slots s USING(broker_slot)
    WHERE p.workspace_id=target_workspace AND p.device_id=target_device FOR SHARE OF s;
    RETURN FOUND;
END
$$;
CREATE FUNCTION command_lab.read_admission_clock(target_workspace uuid,target_device uuid)
RETURNS TABLE(issuer uuid,max_age_ms bigint,max_uncertainty_ms bigint,boot uuid,credential uuid,
    credential_generation bigint,connection uuid,connection_generation bigint,fence_revision bigint,
    observed_ms bigint,device_utc_ms bigint,device_monotonic_ms bigint,uncertainty_ms bigint)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
SELECT p.issuer_id,p.max_age_ms,p.max_uncertainty_ms,e.boot_id,i.credential_id,i.credential_generation,
    (a.binding->>'connectionId')::uuid,a.connection_generation,a.fence_revision,
    e.observed_ms,e.device_utc_ms,e.device_monotonic_ms,e.uncertainty_ms
FROM command_lab.profile p
JOIN command_lab.clock_evidence e USING(workspace_id)
JOIN public.ingress_slots s USING(broker_slot)
JOIN public.ingress_device_authority a ON (a.workspace_id,a.device_id,a.broker_slot,a.term,a.incarnation)
    =(p.workspace_id,p.device_id,s.broker_slot,s.term,s.incarnation)
JOIN public.ingress_issuer_bindings i ON (i.workspace_id,i.device_id,i.credential_id,i.broker_slot)
    =(p.workspace_id,p.device_id,(a.binding->>'credentialId')::uuid,s.broker_slot)
JOIN public.device_credentials c ON (c.workspace_id,c.device_id,c.credential_generation)
    =(i.workspace_id,i.device_id,i.credential_generation)
JOIN public.device_runtime r ON (r.workspace_id,r.device_id,r.current_boot_id)
    =(p.workspace_id,p.device_id,e.boot_id::text)
JOIN public.device_boot_sessions b ON (b.workspace_id,b.device_id,b.boot_id)
    =(r.workspace_id,r.device_id,r.current_boot_id)
WHERE session_user='iot_repository_probe' AND p.workspace_id=target_workspace AND p.device_id=target_device
    AND s.lease_until>clock_timestamp() AND a.binding=e.binding AND a.fence_revision=e.fence_revision
    AND a.connection_generation=e.connection_generation AND r.connection_generation=e.connection_generation
    AND b.connection_generation=e.connection_generation AND b.retired_at IS NULL
    AND b.credential_generation=i.credential_generation AND c.credential_state='ACTIVE' AND c.revoked_at IS NULL
    AND c.credential_identifier=i.principal AND i.principal=a.binding->>'principal' AND i.client_id=a.binding->>'clientId'
    AND i.credential_generation=(a.binding->>'credentialGeneration')::bigint
$$;
REVOKE ALL ON FUNCTION command_lab.lock_admission_clock(uuid,uuid),command_lab.read_admission_clock(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.lock_admission_clock(uuid,uuid),command_lab.read_admission_clock(uuid,uuid)
    TO iot_repository_probe;
RESET ROLE;

/* These grants exist in the disposable HTTP fixture. Protected clock/issuer/attempt/result rows stay inaccessible. */
GRANT SELECT (workspace_id,user_id,api_key_id,route_key,key_digest,request_digest,admitted_at,expires_at,state,response_status,command_id),
    INSERT (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,expires_at,state,response_status,sanitized_result,command_id)
    ON public.workspace_idempotency_records TO iot_repository_probe;
GRANT SELECT (actor_user_id,api_key_id,action_execution_id,dispatch_intent_at,manual_epoch_snapshot),
    INSERT (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,value_type,numeric_value,boolean_value,text_value,
            admitted_at,deadline_at,manual_epoch_snapshot,admission_order),
    UPDATE (state,outcome,terminal_at,revision) ON public.commands TO iot_repository_probe;
GRANT SELECT (workspace_id,device_id,stream_key,last_admission_order,manual_epoch,unresolved_command_id),
    UPDATE (manual_epoch,last_admission_order) ON public.actuator_states TO iot_repository_probe;
GRANT INSERT (outbox_event_id,consumer_code,available_at) ON public.outbox_consumptions TO iot_repository_probe;
GRANT SELECT (outbox_event_id,created_at) ON public.outbox_events TO iot_repository_probe;
GRANT SELECT (workspace_id,action_execution_id,state,command_id,rule_execution_id,action_position)
    ON public.action_executions TO iot_repository_probe;
GRANT SELECT (workspace_id,rule_execution_id,action_position,state)
    ON public.action_jobs TO iot_repository_probe;
COMMIT;
