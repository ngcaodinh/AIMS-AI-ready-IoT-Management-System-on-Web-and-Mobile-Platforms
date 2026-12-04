/* Overlay 039 chưa đánh số; tách worker DB local khỏi role có quyền ingress/broker. */
CREATE TABLE public.device_local_worker_scope_fixture (
    worker_role name NOT NULL,
    workspace_id uuid NOT NULL REFERENCES public.workspaces,
    job_kind text NOT NULL CHECK (job_kind IN ('COMMAND_CANCEL','C2_TIMEOUT')),
    PRIMARY KEY(worker_role,workspace_id,job_kind)
);

CREATE TABLE public.device_suspend_command_cancel_fixture (
    workspace_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    device_id uuid NOT NULL,
    lifecycle_epoch bigint NOT NULL CHECK (lifecycle_epoch>0),
    cancelled_count bigint NOT NULL CHECK(cancelled_count>=0),
    materialized_at timestamptz NOT NULL,
    PRIMARY KEY(workspace_id,operation_id),
    FOREIGN KEY(workspace_id,operation_id,device_id)
        REFERENCES public.device_operations(workspace_id,device_operation_id,device_id)
);

ALTER TABLE public.device_operations
    ADD COLUMN resume_epoch bigint CHECK(resume_epoch>0),
    ADD COLUMN resume_deadline timestamptz,
    ADD COLUMN resume_generation bigint,
    ADD CHECK ((resume_epoch IS NULL AND resume_deadline IS NULL AND resume_generation IS NULL)
        OR (operation_type='RESUME' AND resume_epoch IS NOT NULL
            AND resume_deadline IS NOT NULL AND resume_generation IS NOT NULL
            AND resume_deadline=intent_at+interval '10 minutes')),
    ADD FOREIGN KEY(workspace_id,device_id,resume_generation)
        REFERENCES public.device_credentials(workspace_id,device_id,credential_generation);

CREATE TABLE public.device_resume_timeout_fixture (
    workspace_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    device_id uuid NOT NULL,
    lifecycle_epoch bigint NOT NULL CHECK(lifecycle_epoch>0),
    credential_generation bigint NOT NULL,
    recorded_at timestamptz NOT NULL,
    PRIMARY KEY(workspace_id,operation_id),
    FOREIGN KEY(workspace_id,operation_id,device_id)
        REFERENCES public.device_operations(workspace_id,device_operation_id,device_id),
    FOREIGN KEY(workspace_id,device_id,credential_generation)
        REFERENCES public.device_credentials(workspace_id,device_id,credential_generation)
);

REVOKE ALL ON public.device_local_worker_scope_fixture,public.device_suspend_command_cancel_fixture,
    public.device_resume_timeout_fixture FROM PUBLIC,iot_runtime;

/* Materialize phần Command độc lập từ operation hiện hành; trả receipt cũ khi cùng fence.
 * Input: w/d/o/epoch là tuple từ ledger, quyền lấy từ session_user và grant scope.
 * Output: số Command đã hủy, NULL nếu không có authority hay operation đã bị thay.
 * Side effects: cancellation và outbox cùng commit; giữ riêng nghĩa vụ action/OTA/broker.
 */
CREATE FUNCTION public.materialize_suspend_commands_fixture_v1(w uuid,d uuid,o uuid,epoch bigint)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE op public.device_operations; at_time timestamptz; affected bigint;
BEGIN
    PERFORM 1 FROM public.workspaces WHERE workspace_id=w AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM 1 FROM public.device_local_worker_scope_fixture
      WHERE worker_role=session_user AND workspace_id=w AND job_kind='COMMAND_CANCEL' FOR SHARE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM 1 FROM public.devices WHERE workspace_id=w AND device_id=d
        AND lifecycle_status='SUSPENDED' AND lifecycle_epoch=epoch FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT * INTO op FROM public.device_operations WHERE workspace_id=w AND device_id=d AND device_operation_id=o
        AND operation_type='SUSPEND' AND state='PENDING' AND settled_at IS NULL
        AND intent_lifecycle_epoch=epoch AND cancellation_pending FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT cancelled_count INTO affected FROM public.device_suspend_command_cancel_fixture
        WHERE workspace_id=w AND device_id=d AND operation_id=o AND lifecycle_epoch=epoch;
    IF FOUND THEN RETURN affected; END IF;

    -- Giữ thứ tự khóa actuator của các writer dispatch; lấy giờ DB sau khi giữ fence.
    PERFORM a.stream_key FROM public.actuator_states a WHERE a.workspace_id=w AND a.device_id=d
        ORDER BY a.stream_key FOR UPDATE;
    at_time := clock_timestamp();
    WITH cancelled AS (
        UPDATE public.commands c SET state='CANCELLED',outcome='FAILED',terminal_at=at_time,revision=c.revision+1
         WHERE c.workspace_id=w AND c.device_id=d AND c.admitted_at<=op.intent_at
           AND c.origin_type IN ('MANUAL','INTEGRATION') AND c.state='ADMITTED'
           AND c.outcome='PENDING' AND c.dispatch_intent_at IS NULL
        RETURNING c.command_id,c.revision
    ), occurrence AS (
        INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
        SELECT gen_random_uuid(),w,'command.updated:'||command_id::text||':'||revision::text,'command.updated',1,
            jsonb_build_object('resourceId',command_id,'revision',revision,
                'occurredAt',to_char(at_time AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                'data',jsonb_build_object('deviceId',d))
        FROM cancelled
    )
    SELECT count(*) INTO affected FROM cancelled;
    INSERT INTO public.device_suspend_command_cancel_fixture
        (workspace_id,device_id,operation_id,lifecycle_epoch,cancelled_count,materialized_at)
    VALUES(w,d,o,epoch,affected,at_time);
    RETURN affected;
END $$;
REVOKE ALL ON FUNCTION public.materialize_suspend_commands_fixture_v1(uuid,uuid,uuid,bigint) FROM PUBLIC;

/* Timer dùng parent/generation/epoch pin sẵn; exact replay trả lại job cũ.
 * Input: w/d/o/epoch/g là định danh timer; thời gian có thẩm quyền lấy sau lock.
 * Output: QUEUED, EARLY hoặc NO_OP cho timer không còn quyền.
 * Side effects: ghi job cleanup, chặn C2 pending và ngăn HELLO CAS vào parent đã hết hạn.
 */
CREATE FUNCTION public.expire_resume_fixture_v1(w uuid,d uuid,o uuid,epoch bigint,g bigint)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE op public.device_operations; at_time timestamptz;
BEGIN
    PERFORM 1 FROM public.workspaces WHERE workspace_id=w AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND THEN RETURN 'NO_OP'; END IF;
    PERFORM 1 FROM public.device_local_worker_scope_fixture
      WHERE worker_role=session_user AND workspace_id=w AND job_kind='C2_TIMEOUT' FOR SHARE;
    IF NOT FOUND THEN RETURN 'NO_OP'; END IF;
    PERFORM 1 FROM public.devices WHERE workspace_id=w AND device_id=d
        AND lifecycle_status='SUSPENDED' AND lifecycle_epoch=epoch FOR UPDATE;
    IF NOT FOUND THEN RETURN 'NO_OP'; END IF;
    SELECT * INTO op FROM public.device_operations WHERE workspace_id=w AND device_id=d AND device_operation_id=o
        AND operation_type='RESUME' AND settled_at IS NULL AND superseded_by_operation IS NULL
        AND resume_epoch=epoch AND resume_generation=g FOR UPDATE;
    IF NOT FOUND THEN RETURN 'NO_OP'; END IF;
    IF EXISTS(SELECT FROM public.device_resume_timeout_fixture WHERE workspace_id=w AND device_id=d
        AND operation_id=o AND lifecycle_epoch=epoch AND credential_generation=g) THEN RETURN 'QUEUED'; END IF;
    IF op.state<>'PENDING' THEN RETURN 'NO_OP'; END IF;

    -- Không đổi credential của generation khác và không ghi REVOKED từ timer.
    PERFORM 1 FROM public.device_credentials WHERE workspace_id=w AND device_id=d AND credential_generation=g
        AND credential_state IN ('PROVISIONING','ACTIVE','REVOCATION_PENDING') AND revoked_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN RETURN 'NO_OP'; END IF;
    at_time := clock_timestamp();
    IF at_time<op.resume_deadline THEN RETURN 'EARLY'; END IF;
    UPDATE public.device_credentials SET credential_state='REVOCATION_PENDING'
        WHERE workspace_id=w AND device_id=d AND credential_generation=g;
    UPDATE public.device_operations SET state='NEEDS_ATTENTION'
        WHERE workspace_id=w AND device_id=d AND device_operation_id=o;
    INSERT INTO public.device_resume_timeout_fixture
        (workspace_id,device_id,operation_id,lifecycle_epoch,credential_generation,recorded_at)
    VALUES(w,d,o,epoch,g,at_time);
    RETURN 'QUEUED';
END $$;
REVOKE ALL ON FUNCTION public.expire_resume_fixture_v1(uuid,uuid,uuid,bigint,bigint) FROM PUBLIC;
