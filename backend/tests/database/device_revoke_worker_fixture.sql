/* Candidate chưa đánh số. Hàm lab kiểm authority như 0033; không có đường nâng credential thành REVOKED. */
CREATE TABLE public.device_revoke_attempt_fixture (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    credential_generation bigint NOT NULL,
    attempt_number integer NOT NULL CHECK (attempt_number BETWEEN 1 AND 6),
    lifecycle_epoch bigint NOT NULL CHECK (lifecycle_epoch>0),
    slot_name text NOT NULL REFERENCES public.ingress_slots(broker_slot),
    slot_term bigint NOT NULL,
    incarnation uuid NOT NULL,
    credential_id uuid NOT NULL,
    connection_id uuid NOT NULL,
    close_fence bigint NOT NULL CHECK (close_fence>0),
    lease_until timestamptz NOT NULL,
    consumer_receipt jsonb,
    PRIMARY KEY(workspace_id,operation_id,credential_generation,attempt_number),
    FOREIGN KEY(workspace_id,operation_id,device_id)
        REFERENCES public.device_operations(workspace_id,device_operation_id,device_id),
    FOREIGN KEY(workspace_id,device_id,credential_generation)
        REFERENCES public.device_credentials(workspace_id,device_id,credential_generation)
);
REVOKE ALL ON public.device_revoke_attempt_fixture FROM PUBLIC,iot_runtime;

/* Chỉ caller đã khóa slot gọi helper; thứ tự còn lại là Workspace → Device → issuer. */
CREATE FUNCTION public.lock_device_revoke_scope_fixture_v1(w uuid,d uuid,o uuid,g bigint)
RETURNS public.device_operations LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE current_operation public.device_operations; device_epoch bigint;
BEGIN
    PERFORM 1 FROM public.workspaces WHERE workspace_id=w AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT lifecycle_epoch INTO device_epoch FROM public.devices
        WHERE workspace_id=w AND device_id=d AND lifecycle_status='SUSPENDED' FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT * INTO current_operation FROM public.device_operations
        WHERE workspace_id=w AND device_id=d AND device_operation_id=o AND operation_type='SUSPEND'
          AND state='PENDING' AND settled_at IS NULL AND intent_lifecycle_epoch=device_epoch
          AND g=ANY(revoke_generations) FOR UPDATE;
    RETURN current_operation;
END $$;
REVOKE ALL ON FUNCTION public.lock_device_revoke_scope_fixture_v1(uuid,uuid,uuid,bigint) FROM PUBLIC;

/* Claim theo schedule gốc. Reacquire tạo attempt mới, giữ proof lịch sử của attempt cũ. */
CREATE FUNCTION public.claim_device_revoke_fixture_v1(
    s text,t bigint,i uuid,w uuid,d uuid,o uuid,g bigint
) RETURNS public.device_revoke_attempt_fixture
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    slot public.ingress_slots; op public.device_operations;
    issuer public.ingress_issuer_bindings; auth public.ingress_device_authority;
    prior public.device_revoke_attempt_fixture; issued public.device_revoke_attempt_fixture;
    now_at timestamptz; attempt integer; connection uuid; target_fence bigint;
    offsets constant integer[] := ARRAY[0,30,120,600,1800,3600];
BEGIN
    SELECT * INTO slot FROM public.ingress_slots WHERE broker_slot=s AND term=t AND incarnation=i
        AND control_role=session_user FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    op := public.lock_device_revoke_scope_fixture_v1(w,d,o,g);
    IF op.device_operation_id IS NULL THEN RETURN NULL; END IF;
    SELECT * INTO issuer FROM public.ingress_issuer_bindings
        WHERE workspace_id=w AND device_id=d AND credential_generation=g AND broker_slot=s FOR SHARE;
    IF NOT FOUND OR NOT EXISTS (SELECT FROM public.device_credentials
        WHERE workspace_id=w AND device_id=d AND credential_generation=g AND revoked_at IS NULL
          AND credential_identifier=issuer.principal AND credential_state='REVOCATION_PENDING' FOR SHARE) THEN
        RETURN NULL;
    END IF;
    SELECT * INTO auth FROM public.ingress_device_authority
        WHERE workspace_id=w AND device_id=d AND broker_slot=s AND term=t AND incarnation=i FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT * INTO prior FROM public.device_revoke_attempt_fixture
        WHERE workspace_id=w AND operation_id=o AND credential_generation=g
        ORDER BY attempt_number DESC LIMIT 1 FOR UPDATE;
    now_at := clock_timestamp();
    attempt := coalesce(prior.attempt_number,0)+1;
    IF slot.lease_until<=now_at OR prior.lease_until>now_at OR prior.consumer_receipt IS NOT NULL
       OR attempt>6 OR now_at<op.intent_at+make_interval(secs=>offsets[attempt]) THEN
        RETURN NULL;
    END IF;
    IF auth.binding IS NOT NULL THEN
        connection := (auth.binding->>'connectionId')::uuid;
        IF connection IS NULL OR auth.binding IS DISTINCT FROM jsonb_build_object(
             'workspaceId',w,'deviceId',d,'credentialId',issuer.credential_id,'credentialGeneration',g::text,
             'principal',issuer.principal,'clientId',issuer.client_id,'connectionId',connection)
           OR auth.fence_revision=9223372036854775807 THEN RETURN NULL; END IF;
        target_fence := auth.fence_revision+1;
    ELSIF prior.slot_name=s AND prior.slot_term=t AND prior.incarnation=i
        AND prior.close_fence=auth.fence_revision AND prior.credential_id=issuer.credential_id THEN
        connection := prior.connection_id;
        target_fence := prior.close_fence;
    ELSE
        RETURN NULL;
    END IF;
    INSERT INTO public.device_revoke_attempt_fixture(workspace_id,device_id,operation_id,credential_generation,
        attempt_number,lifecycle_epoch,slot_name,slot_term,incarnation,credential_id,connection_id,close_fence,lease_until)
    VALUES(w,d,o,g,attempt,op.intent_lifecycle_epoch,s,t,i,issuer.credential_id,connection,target_fence,slot.lease_until)
    RETURNING * INTO issued;
    RETURN issued;
END $$;
REVOKE ALL ON FUNCTION public.claim_device_revoke_fixture_v1(text,bigint,uuid,uuid,uuid,uuid,bigint) FROM PUBLIC;

/* Consumer ghi receipt typed sau khi xác nhận fence đóng; replay exact không ghi lại. */
CREATE FUNCTION public.record_device_revoke_receipt_fixture_v1(
    s text,t bigint,i uuid,w uuid,d uuid,o uuid,g bigint,n integer,receipt jsonb
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    slot public.ingress_slots; op public.device_operations;
    issuer public.ingress_issuer_bindings; auth public.ingress_device_authority;
    issued public.device_revoke_attempt_fixture; now_at timestamptz;
BEGIN
    SELECT * INTO slot FROM public.ingress_slots WHERE broker_slot=s AND term=t AND incarnation=i
        AND consumer_role=session_user FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    op := public.lock_device_revoke_scope_fixture_v1(w,d,o,g);
    IF op.device_operation_id IS NULL THEN RETURN false; END IF;
    SELECT * INTO issuer FROM public.ingress_issuer_bindings
        WHERE workspace_id=w AND device_id=d AND credential_generation=g AND broker_slot=s FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT * INTO auth FROM public.ingress_device_authority
        WHERE workspace_id=w AND device_id=d AND broker_slot=s AND term=t AND incarnation=i FOR UPDATE;
    IF NOT FOUND OR auth.binding IS NOT NULL THEN RETURN false; END IF;
    SELECT * INTO issued FROM public.device_revoke_attempt_fixture
        WHERE workspace_id=w AND operation_id=o AND credential_generation=g
        ORDER BY attempt_number DESC LIMIT 1 FOR UPDATE;
    now_at := clock_timestamp();
    IF NOT FOUND OR issued.attempt_number<>n OR issued.slot_name<>s OR issued.slot_term<>t OR issued.incarnation<>i
       OR issued.lifecycle_epoch<>op.intent_lifecycle_epoch OR issued.credential_id<>issuer.credential_id
       OR issued.close_fence<>auth.fence_revision OR slot.lease_until<=now_at OR issued.lease_until<=now_at
       OR receipt IS DISTINCT FROM jsonb_build_object('schemaVersion',1,'type','CONSUMER_REVOKE_RECEIPT',
            'consumerId',slot.consumer_id,'operationId',o,'workspaceId',w,'deviceId',d,
            'credentialId',issuer.credential_id,'credentialGeneration',g::text,'fenceRevision',issued.close_fence::text)
    THEN RETURN false; END IF;
    IF issued.consumer_receipt IS NOT NULL THEN RETURN issued.consumer_receipt=receipt; END IF;
    UPDATE public.device_revoke_attempt_fixture SET consumer_receipt=receipt
        WHERE workspace_id=w AND operation_id=o AND credential_generation=g AND attempt_number=n;
    RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.record_device_revoke_receipt_fixture_v1(text,bigint,uuid,uuid,uuid,uuid,bigint,integer,jsonb) FROM PUBLIC;
