/* Disposable authority profile only. Roles are created by the owned fixture runner. */
BEGIN;
CREATE SCHEMA command_lab AUTHORIZATION iot_command_lab_owner;
REVOKE ALL ON SCHEMA command_lab FROM PUBLIC;
GRANT USAGE ON SCHEMA command_lab TO iot_command_lab_issuer,iot_command_lab_claim;
GRANT USAGE ON SCHEMA public TO iot_command_lab_owner;
GRANT SELECT ON public.ingress_slots,public.ingress_device_authority,public.ingress_issuer_bindings,
    public.device_runtime,public.device_boot_sessions,public.actuator_states,public.commands,
    public.outbox_events,public.outbox_consumptions
    TO iot_command_lab_owner;
GRANT SELECT (workspace_id,device_id,credential_generation,credential_identifier,credential_state,revoked_at)
    ON public.device_credentials TO iot_command_lab_owner;
GRANT SELECT (workspace_id,device_id,owner_user_id,lifecycle_status) ON public.devices TO iot_command_lab_owner;
GRANT SELECT (workspace_id,status) ON public.workspaces TO iot_command_lab_owner;
GRANT SELECT (user_id,account_status,must_change_password) ON public.users TO iot_command_lab_owner;
GRANT SELECT (session_id,user_id,limited,revoked_at,expires_at) ON public.sessions TO iot_command_lab_owner;
GRANT SELECT (workspace_id,user_id,status,role,current_grant_generation) ON public.memberships TO iot_command_lab_owner;
GRANT SELECT (workspace_id,user_id,grant_generation,revoked_at) ON public.membership_grants TO iot_command_lab_owner;
GRANT SELECT (workspace_id,actor_user_id,session_id,resource_type,resource_id,event_type,outcome,correlation_id)
    ON public.audit_events TO iot_command_lab_owner;
GRANT UPDATE (term) ON public.ingress_slots TO iot_command_lab_owner;
GRANT UPDATE (account_status) ON public.users TO iot_command_lab_owner;
GRANT UPDATE (revoked_at) ON public.sessions,public.membership_grants TO iot_command_lab_owner;
GRANT UPDATE (authorization_version) ON public.workspaces,public.memberships TO iot_command_lab_owner;
GRANT UPDATE (updated_at) ON public.devices TO iot_command_lab_owner;
GRANT UPDATE (manual_epoch) ON public.actuator_states TO iot_command_lab_owner;
GRANT UPDATE (state,dispatch_intent_at,revision) ON public.commands TO iot_command_lab_owner;
GRANT UPDATE (state,completed_at,lease_generation,attempt_count) ON public.outbox_consumptions TO iot_command_lab_owner;
GRANT SELECT, INSERT ON public.command_final_attempts TO iot_command_lab_owner;

SET ROLE iot_command_lab_owner;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

CREATE TABLE command_lab.profile (
    workspace_id uuid PRIMARY KEY,
    device_id uuid NOT NULL,
    broker_slot text NOT NULL,
    issuer_login name NOT NULL UNIQUE,
    claimant_login name NOT NULL UNIQUE,
    issuer_id uuid NOT NULL,
    max_age_ms bigint NOT NULL CHECK (max_age_ms > 0),
    max_uncertainty_ms bigint NOT NULL CHECK (max_uncertainty_ms > 0),
    publisher_login name UNIQUE,
    CHECK (issuer_login <> claimant_login AND publisher_login IS DISTINCT FROM issuer_login
        AND publisher_login IS DISTINCT FROM claimant_login)
);
CREATE TABLE command_lab.clock_evidence (
    workspace_id uuid PRIMARY KEY REFERENCES command_lab.profile,
    binding jsonb NOT NULL,
    boot_id uuid NOT NULL,
    connection_generation bigint NOT NULL,
    fence_revision bigint NOT NULL,
    observed_ms bigint NOT NULL,
    device_utc_ms bigint NOT NULL,
    device_monotonic_ms bigint NOT NULL CHECK (device_monotonic_ms >= 0),
    uncertainty_ms bigint NOT NULL CHECK (uncertainty_ms > 0)
);

/* The issuer login independently measures and submits time. The DB derives the current binding. */
CREATE FUNCTION command_lab.observe(expected_boot uuid, expected_connection uuid,
    device_utc_ms bigint, device_monotonic_ms bigint, uncertainty_ms bigint) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    profile command_lab.profile%ROWTYPE;
    slot public.ingress_slots%ROWTYPE;
    authority public.ingress_device_authority%ROWTYPE;
    observed_ms bigint;
BEGIN
    SELECT * INTO STRICT profile FROM command_lab.profile WHERE issuer_login=session_user;
    SELECT * INTO STRICT slot FROM public.ingress_slots WHERE broker_slot=profile.broker_slot FOR UPDATE;
    SELECT * INTO STRICT authority FROM public.ingress_device_authority
    WHERE workspace_id=profile.workspace_id AND device_id=profile.device_id;
    IF expected_boot IS NULL OR expected_connection IS NULL OR device_utc_ms IS NULL
        OR device_monotonic_ms IS NULL OR device_monotonic_ms<0 OR uncertainty_ms IS NULL
        OR uncertainty_ms NOT BETWEEN 1 AND profile.max_uncertainty_ms
        OR authority.broker_slot<>slot.broker_slot OR authority.term<>slot.term OR authority.incarnation<>slot.incarnation
        OR authority.binding->>'connectionId' IS DISTINCT FROM expected_connection::text
        OR NOT EXISTS (
            SELECT FROM public.device_runtime r JOIN public.device_boot_sessions b
              ON (b.workspace_id,b.device_id,b.boot_id)=(r.workspace_id,r.device_id,r.current_boot_id)
            WHERE (r.workspace_id,r.device_id)=(profile.workspace_id,profile.device_id)
              AND r.current_boot_id=expected_boot::text AND b.retired_at IS NULL
              AND r.connection_generation=authority.connection_generation
              AND b.connection_generation=authority.connection_generation
              AND b.credential_generation=(authority.binding->>'credentialGeneration')::bigint
        ) THEN
        RETURN false;
    END IF;
    observed_ms := floor(extract(epoch FROM clock_timestamp())*1000)::bigint;
    IF slot.lease_until<=clock_timestamp() OR abs(device_utc_ms::numeric-observed_ms)>uncertainty_ms THEN
        RETURN false;
    END IF;
    INSERT INTO command_lab.clock_evidence AS existing VALUES
        (profile.workspace_id,authority.binding,expected_boot,authority.connection_generation,authority.fence_revision,
         observed_ms,device_utc_ms,device_monotonic_ms,uncertainty_ms)
    ON CONFLICT (workspace_id) DO UPDATE SET binding=excluded.binding,boot_id=excluded.boot_id,
         connection_generation=excluded.connection_generation,fence_revision=excluded.fence_revision,
         observed_ms=excluded.observed_ms,device_utc_ms=excluded.device_utc_ms,
         device_monotonic_ms=excluded.device_monotonic_ms,uncertainty_ms=excluded.uncertainty_ms
    WHERE existing.boot_id<>excluded.boot_id
       OR existing.device_monotonic_ms<excluded.device_monotonic_ms;
    RETURN FOUND;
END
$$;

/* Hook automation chỉ mở khi fixture 2B thay các implementation fail-closed này. */
CREATE FUNCTION command_lab.automation_action_owner(w uuid,c uuid) RETURNS uuid
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$ SELECT NULL::uuid $$;
CREATE FUNCTION command_lab.automation_delivery_current(w uuid,c uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$ SELECT false $$;
CREATE FUNCTION command_lab.lock_automation_action(w uuid,c uuid,owner uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$ SELECT false $$;

/* One atomic Command lease/final claim. The returned grant is usable only after COMMIT. */
CREATE FUNCTION command_lab.claim_final(event_id uuid) RETURNS TABLE(
    attempt uuid, workspace uuid, device uuid, command uuid, stream text,
    boot uuid, credential uuid, credential_generation bigint, connection uuid, connection_generation bigint,
    fence_revision bigint, issuer uuid, max_age_ms bigint, max_uncertainty_ms bigint,
    observed_ms bigint, device_utc_ms bigint, device_monotonic_ms bigint, uncertainty_ms bigint,
    now_ms bigint, expires_ms bigint, issued_at timestamptz, expires_at timestamptz,
    requested jsonb, correlation uuid
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    profile command_lab.profile%ROWTYPE;
    slot public.ingress_slots%ROWTYPE;
    authority public.ingress_device_authority%ROWTYPE;
    evidence command_lab.clock_evidence%ROWTYPE;
    job public.outbox_events%ROWTYPE;
    ledger public.commands%ROWTYPE;
    target_owner uuid;
    actuator public.actuator_states%ROWTYPE;
    actor_session uuid;
    actor_id uuid;
    member_role text;
    db_now timestamptz;
    utc_ms bigint;
    deadline_ms bigint;
    snapshot_generation bigint;
    snapshot_credential uuid;
    allocated_attempt uuid := gen_random_uuid();
BEGIN
    SELECT * INTO STRICT profile FROM command_lab.profile WHERE claimant_login=session_user;
    SELECT * INTO job FROM public.outbox_events
    WHERE outbox_event_id=event_id AND workspace_id=profile.workspace_id
      AND event_type='COMMAND_DISPATCH_REQUESTED' AND payload_schema_version=1
      AND event_key='COMMAND_DISPATCH_REQUESTED:'||(payload->>'commandId')
      AND payload=(jsonb_build_object('commandId',payload->'commandId','correlationId',payload->'correlationId'));
    IF NOT FOUND THEN RETURN; END IF;
    SELECT * INTO ledger FROM public.commands
    WHERE workspace_id=profile.workspace_id AND device_id=profile.device_id
      AND command_id=(job.payload->>'commandId')::uuid AND origin_type IN ('MANUAL','AUTOMATION');
    IF NOT FOUND THEN RETURN; END IF;
    IF ledger.origin_type='AUTOMATION' THEN
        -- Hook do fixture 2B cài; đường manual vẫn chạy độc lập với schema automation.
        SELECT command_lab.automation_action_owner(ledger.workspace_id,ledger.command_id) INTO actor_id;
    ELSE
        actor_id := ledger.actor_user_id;
    END IF;
    SELECT * INTO STRICT slot FROM public.ingress_slots WHERE broker_slot=profile.broker_slot FOR UPDATE;
    PERFORM 1 FROM public.users WHERE user_id=actor_id AND account_status='ACTIVE'
        AND NOT must_change_password FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    IF ledger.origin_type='MANUAL' THEN
      SELECT audit.session_id INTO actor_session FROM public.audit_events audit
    WHERE audit.workspace_id=profile.workspace_id AND audit.actor_user_id=actor_id
      AND audit.resource_type='COMMAND' AND audit.resource_id=ledger.command_id::text
      AND audit.event_type='COMMAND_ADMITTED' AND audit.outcome='SUCCESS'
      AND audit.correlation_id=(job.payload->>'correlationId')::uuid;
    PERFORM 1 FROM public.sessions WHERE session_id=actor_session AND user_id=actor_id
        AND NOT limited AND revoked_at IS NULL FOR SHARE;
      IF NOT FOUND THEN RETURN; END IF;
    END IF;
    PERFORM 1 FROM public.workspaces WHERE workspace_id=profile.workspace_id AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT m.role INTO member_role FROM public.memberships m JOIN public.membership_grants g
      ON (m.workspace_id,m.user_id,m.current_grant_generation)=(g.workspace_id,g.user_id,g.grant_generation)
    WHERE m.workspace_id=profile.workspace_id AND m.user_id=actor_id
      AND m.status='ACTIVE' AND g.revoked_at IS NULL FOR SHARE OF m,g;
    IF NOT FOUND THEN RETURN; END IF;
    -- Lock quota/Rule/Execution trước Device/Actuator; hook chỉ dùng nguồn Command đã scope của claim.
    IF ledger.origin_type='AUTOMATION' AND NOT command_lab.lock_automation_action(ledger.workspace_id,ledger.command_id,actor_id)
    THEN RETURN; END IF;
    SELECT owner_user_id INTO target_owner FROM public.devices WHERE workspace_id=profile.workspace_id
      AND device_id=profile.device_id AND lifecycle_status='ACTIVE' FOR UPDATE;
    IF NOT FOUND OR (member_role<>'ADMIN' AND target_owner<>actor_id) THEN RETURN; END IF;
    SELECT * INTO authority FROM public.ingress_device_authority
    WHERE workspace_id=profile.workspace_id AND device_id=profile.device_id AND broker_slot=slot.broker_slot
      AND term=slot.term AND incarnation=slot.incarnation AND binding IS NOT NULL;
    IF NOT FOUND THEN RETURN; END IF;
    snapshot_generation := (authority.binding->>'credentialGeneration')::bigint;
    snapshot_credential := (authority.binding->>'credentialId')::uuid;
    IF NOT EXISTS (
        SELECT FROM public.ingress_issuer_bindings i JOIN public.device_credentials c
          USING(workspace_id,device_id,credential_generation)
        WHERE (i.workspace_id,i.device_id,i.credential_generation,i.credential_id,i.broker_slot)
            =(profile.workspace_id,profile.device_id,snapshot_generation,snapshot_credential,slot.broker_slot)
          AND i.principal=authority.binding->>'principal' AND i.client_id=authority.binding->>'clientId'
          AND c.credential_identifier=i.principal AND c.credential_state='ACTIVE' AND c.revoked_at IS NULL
    ) THEN RETURN; END IF;
    SELECT * INTO actuator FROM public.actuator_states WHERE workspace_id=profile.workspace_id
      AND device_id=profile.device_id AND stream_key=ledger.stream_key FOR UPDATE;
    IF NOT FOUND OR actuator.unresolved_command_id IS NOT NULL THEN RETURN; END IF;
    SELECT * INTO ledger FROM public.commands c WHERE c.workspace_id=profile.workspace_id
      AND c.device_id=profile.device_id AND c.command_id=(job.payload->>'commandId')::uuid
      AND c.state='ADMITTED' AND c.dispatch_intent_at IS NULL AND c.origin_type IN ('MANUAL','AUTOMATION')
      AND (c.origin_type='AUTOMATION' OR c.actor_user_id=actor_id)
      AND c.manual_epoch_snapshot=actuator.manual_epoch AND c.admission_order=actuator.last_admission_order
      AND c.revision<9007199254740991 FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM 1 FROM public.outbox_consumptions WHERE outbox_event_id=event_id
      AND consumer_code='COMMAND_DISPATCH' AND state='PENDING' AND lease_generation=0 FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT * INTO evidence FROM command_lab.clock_evidence e
    WHERE e.workspace_id=profile.workspace_id AND e.binding=authority.binding
      AND e.connection_generation=authority.connection_generation AND e.fence_revision=authority.fence_revision;
    IF NOT FOUND THEN RETURN; END IF;
    db_now := clock_timestamp();
    utc_ms := floor(extract(epoch FROM db_now)*1000)::bigint;
    deadline_ms := floor(extract(epoch FROM ledger.deadline_at)*1000)::bigint;
    IF slot.lease_until<=db_now OR ledger.deadline_at<=db_now
      OR (ledger.origin_type='MANUAL' AND NOT EXISTS (SELECT FROM public.sessions s WHERE s.session_id=actor_session AND s.expires_at>db_now))
      OR evidence.observed_ms>utc_ms OR utc_ms::numeric-evidence.observed_ms>=profile.max_age_ms
      OR evidence.uncertainty_ms>profile.max_uncertainty_ms
      OR utc_ms::numeric-evidence.observed_ms+evidence.device_utc_ms+evidence.uncertainty_ms>=deadline_ms
      OR NOT EXISTS (
        SELECT FROM public.device_runtime r JOIN public.device_boot_sessions b
          ON (b.workspace_id,b.device_id,b.boot_id)=(r.workspace_id,r.device_id,r.current_boot_id)
        WHERE (r.workspace_id,r.device_id)=(profile.workspace_id,profile.device_id)
          AND r.current_boot_id=evidence.boot_id::text AND b.retired_at IS NULL
          AND r.connection_generation=authority.connection_generation
          AND b.connection_generation=authority.connection_generation AND b.credential_generation=snapshot_generation
          AND r.presence_state='ONLINE' AND r.maintenance='NONE'
          AND r.last_seen_at BETWEEN db_now-interval '30 seconds' AND db_now
      ) THEN RETURN; END IF;
    PERFORM set_config('synchronous_commit','on',true);
    INSERT INTO public.command_final_attempts VALUES (
      ledger.workspace_id,ledger.command_id,ledger.device_id,ledger.stream_key,ledger.admission_order,allocated_attempt,
      gen_random_uuid(),slot.broker_slot,slot.term,slot.incarnation,(authority.binding->>'connectionId')::uuid,
      authority.connection_generation,authority.fence_revision,snapshot_credential,snapshot_generation,evidence.boot_id::text,db_now
    );
    UPDATE public.commands c SET state='DISPATCHING',dispatch_intent_at=db_now,revision=c.revision+1
    WHERE (c.workspace_id,c.command_id)=(ledger.workspace_id,ledger.command_id);
    UPDATE public.outbox_consumptions SET state='COMPLETED',completed_at=db_now,lease_generation=1,attempt_count=1
    WHERE outbox_event_id=event_id AND consumer_code='COMMAND_DISPATCH';
    RETURN QUERY SELECT allocated_attempt,ledger.workspace_id,ledger.device_id,ledger.command_id,ledger.stream_key,
        evidence.boot_id,snapshot_credential,snapshot_generation,(authority.binding->>'connectionId')::uuid,
        authority.connection_generation,authority.fence_revision,profile.issuer_id,profile.max_age_ms,profile.max_uncertainty_ms,
        evidence.observed_ms,evidence.device_utc_ms,evidence.device_monotonic_ms,evidence.uncertainty_ms,utc_ms,deadline_ms,
        ledger.admitted_at,ledger.deadline_at,
        coalesce(to_jsonb(ledger.numeric_value),to_jsonb(ledger.boolean_value),to_jsonb(ledger.text_value)),
        (job.payload->>'correlationId')::uuid;
END
$$;

/* Check the committed lineage again before simulated egress. The broker must make its own
 * per-connection check at delivery; this DB read is not a wire fence. */
CREATE FUNCTION command_lab.delivery_current(attempt_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    profile command_lab.profile%ROWTYPE;
    slot public.ingress_slots%ROWTYPE;
BEGIN
    SELECT * INTO STRICT profile FROM command_lab.profile
    WHERE claimant_login=session_user OR publisher_login=session_user;
    SELECT * INTO STRICT slot FROM public.ingress_slots WHERE broker_slot=profile.broker_slot FOR SHARE;
    RETURN EXISTS (
        SELECT FROM public.command_final_attempts a
        JOIN public.commands c USING(workspace_id,command_id,device_id,stream_key,admission_order)
        JOIN public.ingress_device_authority b USING(workspace_id,device_id)
        JOIN public.workspaces w USING(workspace_id)
        JOIN public.devices d USING(workspace_id,device_id)
        JOIN public.device_credentials cred
          ON (cred.workspace_id,cred.device_id,cred.credential_generation)=(a.workspace_id,a.device_id,a.credential_generation)
        JOIN public.device_runtime r ON (r.workspace_id,r.device_id)=(a.workspace_id,a.device_id)
        JOIN public.device_boot_sessions boot
          ON (boot.workspace_id,boot.device_id,boot.boot_id)=(a.workspace_id,a.device_id,a.boot_id)
        JOIN command_lab.clock_evidence e ON e.workspace_id=a.workspace_id AND e.binding=b.binding
        WHERE a.attempt_id=delivery_current.attempt_id AND a.workspace_id=profile.workspace_id AND a.device_id=profile.device_id
          AND (a.broker_slot,a.broker_term,a.broker_incarnation)=(slot.broker_slot,slot.term,slot.incarnation)
          AND (b.broker_slot,b.term,b.incarnation)=(slot.broker_slot,slot.term,slot.incarnation)
          AND (a.connection_generation,a.fence_revision)=(b.connection_generation,b.fence_revision)
          AND b.binding->>'connectionId'=a.connection_id::text AND b.binding->>'credentialId'=a.credential_id::text
          AND b.binding->>'credentialGeneration'=a.credential_generation::text
          AND r.current_boot_id=a.boot_id AND r.connection_generation=a.connection_generation
          AND boot.connection_generation=a.connection_generation AND boot.retired_at IS NULL
          AND cred.credential_state='ACTIVE' AND cred.revoked_at IS NULL
          AND e.connection_generation=a.connection_generation AND e.fence_revision=a.fence_revision
          AND e.uncertainty_ms<=profile.max_uncertainty_ms
          AND floor(extract(epoch FROM clock_timestamp())*1000)-e.observed_ms>=0
          AND floor(extract(epoch FROM clock_timestamp())*1000)-e.observed_ms<profile.max_age_ms
          AND floor(extract(epoch FROM clock_timestamp())*1000)-e.observed_ms+e.device_utc_ms+e.uncertainty_ms
              < floor(extract(epoch FROM c.deadline_at)*1000)
          AND w.status='ACTIVE' AND d.lifecycle_status='ACTIVE' AND r.maintenance='NONE'
          AND r.presence_state='ONLINE' AND r.last_seen_at BETWEEN clock_timestamp()-interval '30 seconds' AND clock_timestamp()
          AND (CASE WHEN c.origin_type='AUTOMATION' THEN
              command_lab.automation_delivery_current(c.workspace_id,c.command_id)
          ELSE EXISTS (
              SELECT FROM public.audit_events audit
              JOIN public.users actor ON actor.user_id=audit.actor_user_id
              JOIN public.sessions sess ON (sess.session_id,sess.user_id)=(audit.session_id,actor.user_id)
              JOIN public.memberships m ON (m.workspace_id,m.user_id)=(c.workspace_id,actor.user_id)
              JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
                  =(m.workspace_id,m.user_id,m.current_grant_generation)
              WHERE audit.workspace_id=c.workspace_id AND audit.resource_type='COMMAND'
                AND audit.resource_id=c.command_id::text AND audit.event_type='COMMAND_ADMITTED'
                AND audit.outcome='SUCCESS' AND actor.user_id=c.actor_user_id
                AND actor.account_status='ACTIVE' AND NOT actor.must_change_password
                AND NOT sess.limited AND sess.revoked_at IS NULL AND sess.expires_at>clock_timestamp()
                AND m.status='ACTIVE' AND g.revoked_at IS NULL
                AND (m.role='ADMIN' OR d.owner_user_id=actor.user_id)
          ) END)
          AND slot.lease_until>clock_timestamp() AND c.deadline_at>clock_timestamp() AND c.state='DISPATCHING'
    );
END
$$;
REVOKE ALL ON FUNCTION command_lab.observe(uuid,uuid,bigint,bigint,bigint),
    command_lab.claim_final(uuid),command_lab.delivery_current(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.observe(uuid,uuid,bigint,bigint,bigint) TO iot_command_lab_issuer;
GRANT EXECUTE ON FUNCTION command_lab.claim_final(uuid),command_lab.delivery_current(uuid) TO iot_command_lab_claim;
RESET ROLE;
COMMIT;
