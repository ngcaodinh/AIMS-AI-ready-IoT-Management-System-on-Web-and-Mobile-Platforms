/* Chỉ test role disposable được EXECUTE; bảng scope không cấp trực tiếp cho role. */
CREATE ROLE iot_device_local_fixture NOLOGIN;
CREATE ROLE iot_device_local_sibling_fixture NOLOGIN;
GRANT EXECUTE ON FUNCTION public.materialize_suspend_commands_fixture_v1(uuid,uuid,uuid,bigint),
    public.expire_resume_fixture_v1(uuid,uuid,uuid,bigint,bigint)
    TO iot_device_local_fixture,iot_device_local_sibling_fixture;

\set w 00000000-0000-0000-0000-000000000101
\set d 00000000-0000-0000-0000-000000000301
\set c2 00000000-0000-0000-0000-000000000303
\set old 00000000-0000-0000-0000-000000000933
SELECT device_operation_id AS op FROM public.device_operations WHERE device_id=:'d' \gset
SELECT device_operation_id AS c2op FROM public.device_operations WHERE device_id=:'c2' AND operation_type='SUSPEND' \gset
INSERT INTO public.device_local_worker_scope_fixture VALUES
    ('iot_device_local_fixture',:'w','COMMAND_CANCEL'),('iot_device_local_fixture',:'w','C2_TIMEOUT'),
    ('iot_device_local_sibling_fixture','00000000-0000-0000-0000-000000000102','COMMAND_CANCEL');

INSERT INTO public.actuator_states(workspace_id,device_id,stream_key,pinned_template_version_id)
    SELECT workspace_id,device_id,'fan',template_version_id FROM public.devices WHERE device_id IN (:'d',:'c2');
INSERT INTO public.commands(workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
SELECT workspace_id,
    CASE WHEN device_id=:'d' THEN '00000000-0000-4000-8000-000000000301'::uuid
        ELSE '00000000-0000-4000-8000-000000000303'::uuid END,device_id,'fan','MANUAL',actor_user_id,
    'BOOLEAN',true,intent_at-interval '1 second',intent_at+interval '9 seconds',0
FROM public.device_operations WHERE device_operation_id IN (:'op',:'c2op');
UPDATE public.commands SET state='DISPATCHING',dispatch_intent_at=admitted_at,revision=2 WHERE device_id=:'c2';

/* Fault probe chặn đúng occurrence cuối transaction để xác nhận rollback command/job. */
ALTER TABLE public.outbox_events ADD CONSTRAINT fixture_cancel_outbox_failure CHECK(event_type<>'command.updated');
SELECT set_config('aims.fixture_suspend_operation',:'op',false);
SET SESSION AUTHORIZATION iot_device_local_fixture;
DO $fault$
DECLARE operation uuid;
BEGIN
    -- Dùng ID synthetic do test chuẩn bị, không cần cấp SELECT operation cho worker.
    operation := current_setting('aims.fixture_suspend_operation')::uuid;
    PERFORM public.materialize_suspend_commands_fixture_v1(
        '00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000301',operation,2);
    RAISE EXCEPTION 'Expected outbox rollback';
EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE '%fixture_cancel_outbox_failure%' THEN RAISE; END IF;
END $fault$;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT state='ADMITTED' AND revision=1 FROM public.commands WHERE device_id=:'d')
    AND NOT EXISTS(SELECT FROM public.device_suspend_command_cancel_fixture)
    AND NOT EXISTS(SELECT FROM public.outbox_events)
    THEN 'PASS:cancel_outbox_fault_rollback' ELSE 'FAIL:cancel_outbox_fault_rollback' END;
ALTER TABLE public.outbox_events DROP CONSTRAINT fixture_cancel_outbox_failure;

SET SESSION AUTHORIZATION iot_device_local_sibling_fixture;
SELECT CASE WHEN public.materialize_suspend_commands_fixture_v1(:'w',:'d',:'op',2) IS NULL
    THEN 'PASS:cancel_sibling_scope_denied' ELSE 'FAIL:cancel_sibling_scope_denied' END;
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION iot_device_local_fixture;
SELECT CASE WHEN public.materialize_suspend_commands_fixture_v1(:'w',:'d',:'op',1) IS NULL
    THEN 'PASS:cancel_stale_epoch_denied' ELSE 'FAIL:cancel_stale_epoch_denied' END;
SELECT CASE WHEN public.materialize_suspend_commands_fixture_v1(:'w',:'d',:'op',2)=1
    THEN 'PASS:cancel_unclaimed_command' ELSE 'FAIL:cancel_unclaimed_command' END;
SELECT CASE WHEN public.materialize_suspend_commands_fixture_v1(:'w',:'d',:'op',2)=1
    THEN 'PASS:cancel_replay_same_receipt' ELSE 'FAIL:cancel_replay_same_receipt' END;
SELECT CASE WHEN public.materialize_suspend_commands_fixture_v1(:'w',:'c2',:'c2op',2)=0
    THEN 'PASS:cancel_preserve_dispatched' ELSE 'FAIL:cancel_preserve_dispatched' END;
RESET SESSION AUTHORIZATION;

SELECT CASE WHEN (SELECT count(*)=1 AND bool_and(
       payload_schema_version=1 AND payload=jsonb_build_object('resourceId',c.command_id,'revision',2,
       'occurredAt',to_char(c.terminal_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
       'data',jsonb_build_object('deviceId',c.device_id)))
       FROM public.outbox_events e JOIN public.commands c ON e.workspace_id=c.workspace_id
             AND e.event_key='command.updated:'||c.command_id||':'||c.revision
       WHERE e.event_type='command.updated' AND c.state='CANCELLED' AND c.outcome='FAILED'
             AND c.dispatch_intent_at IS NULL)
    AND (SELECT state='DISPATCHING' AND outcome='PENDING' AND revision=2 FROM public.commands WHERE device_id=:'c2')
    AND (SELECT count(*)=2 FROM public.device_suspend_command_cancel_fixture)
    AND NOT EXISTS(SELECT FROM public.device_operations WHERE operation_type='SUSPEND' AND NOT cancellation_pending)
    THEN 'PASS:cancel_exact_effects_and_preserved_obligations' ELSE 'FAIL:cancel_exact_effects_and_preserved_obligations' END;

-- Ba parent tổng hợp: hết hạn, chưa hết hạn, và đã SUCCEEDED (HELLO đã thắng CAS).
INSERT INTO public.devices(workspace_id,device_id,serial_number,template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status)
SELECT workspace_id,k.device_id,'SYNTHETIC-TIMER-'||k.device_id,template_version_id,owner_user_id,name,model,hardware_revision,k.lifecycle
FROM public.devices CROSS JOIN (VALUES
    ('00000000-0000-0000-0000-000000000304'::uuid,'SUSPENDED'),
    ('00000000-0000-0000-0000-000000000305'::uuid,'SUSPENDED'),
    ('00000000-0000-0000-0000-000000000306'::uuid,'ACTIVE')
) AS k(device_id,lifecycle) WHERE devices.device_id=:'d';
INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
SELECT workspace_id,device_id,2,'synthetic-timer-'||device_id,decode(repeat('ce',32),'hex'),
    CASE WHEN lifecycle_status='ACTIVE' THEN 'ACTIVE' ELSE 'PROVISIONING' END
FROM public.devices WHERE device_id IN
    ('00000000-0000-0000-0000-000000000304','00000000-0000-0000-0000-000000000305','00000000-0000-0000-0000-000000000306');
INSERT INTO public.device_operations(workspace_id,device_id,device_operation_id,operation_type,state,requested_revision,
    actor_user_id,intent_at,settled_at,resume_epoch,resume_deadline,resume_generation)
SELECT :'w',v.device_id,v.operation_id,'RESUME',v.state,1,'00000000-0000-0000-0000-000000000001',
    statement_timestamp()+v.offset_time,CASE WHEN v.state='SUCCEEDED' THEN statement_timestamp()+v.offset_time+interval '1 second' END,
    1,statement_timestamp()+v.offset_time+interval '10 minutes',2
FROM (VALUES
    ('00000000-0000-0000-0000-000000000304'::uuid,'00000000-0000-0000-0000-000000000934'::uuid,'PENDING',interval '-11 minutes'),
    ('00000000-0000-0000-0000-000000000305'::uuid,'00000000-0000-0000-0000-000000000935'::uuid,'PENDING',interval '-1 minute'),
    ('00000000-0000-0000-0000-000000000306'::uuid,'00000000-0000-0000-0000-000000000936'::uuid,'SUCCEEDED',interval '-11 minutes')
) AS v(device_id,operation_id,state,offset_time);
\set due_device 00000000-0000-0000-0000-000000000304
\set due 00000000-0000-0000-0000-000000000934
ALTER TABLE public.device_resume_timeout_fixture ADD CONSTRAINT fixture_timer_job_failure CHECK(false);
SET SESSION AUTHORIZATION iot_device_local_fixture;
DO $fault$
BEGIN
    PERFORM public.expire_resume_fixture_v1('00000000-0000-0000-0000-000000000101',
        '00000000-0000-0000-0000-000000000304','00000000-0000-0000-0000-000000000934',1,2);
    RAISE EXCEPTION 'Expected cleanup job rollback';
EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE '%fixture_timer_job_failure%' THEN RAISE; END IF;
END $fault$;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT state='PENDING' AND settled_at IS NULL FROM public.device_operations WHERE device_operation_id=:'due')
    AND (SELECT credential_state='PROVISIONING' AND revoked_at IS NULL FROM public.device_credentials WHERE device_id=:'due_device')
    AND NOT EXISTS(SELECT FROM public.device_resume_timeout_fixture)
    THEN 'PASS:timer_job_fault_rollback' ELSE 'FAIL:timer_job_fault_rollback' END;
ALTER TABLE public.device_resume_timeout_fixture DROP CONSTRAINT fixture_timer_job_failure;
SET SESSION AUTHORIZATION iot_device_local_fixture;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w',:'due_device',:'due',1,1)='NO_OP'
    THEN 'PASS:timer_stale_generation' ELSE 'FAIL:timer_stale_generation' END;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w',:'c2',:'old',1,2)='NO_OP'
    THEN 'PASS:timer_after_resuspend' ELSE 'FAIL:timer_after_resuspend' END;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w','00000000-0000-0000-0000-000000000306',
    '00000000-0000-0000-0000-000000000936',1,2)='NO_OP'
    THEN 'PASS:timer_after_success' ELSE 'FAIL:timer_after_success' END;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w','00000000-0000-0000-0000-000000000305',
    '00000000-0000-0000-0000-000000000935',1,2)='EARLY'
    THEN 'PASS:timer_early' ELSE 'FAIL:timer_early' END;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w',:'due_device',:'due',1,2)='QUEUED'
    THEN 'PASS:timer_due_job' ELSE 'FAIL:timer_due_job' END;
SELECT CASE WHEN public.expire_resume_fixture_v1(:'w',:'due_device',:'due',1,2)='QUEUED'
    THEN 'PASS:timer_duplicate' ELSE 'FAIL:timer_duplicate' END;
RESET SESSION AUTHORIZATION;
SELECT CASE WHEN (SELECT count(*)=1 AND bool_and(op.state='NEEDS_ATTENTION' AND op.settled_at IS NULL
        AND j.recorded_at>=op.resume_deadline AND c.credential_state='REVOCATION_PENDING' AND c.revoked_at IS NULL)
    FROM public.device_resume_timeout_fixture j JOIN public.device_operations op
        ON (op.workspace_id,op.device_id,op.device_operation_id)=(j.workspace_id,j.device_id,j.operation_id)
    JOIN public.device_credentials c ON (c.workspace_id,c.device_id,c.credential_generation)
                                     =(j.workspace_id,j.device_id,j.credential_generation))
    AND (SELECT credential_state='ACTIVE' FROM public.device_credentials
         WHERE device_id='00000000-0000-0000-0000-000000000306')
    THEN 'PASS:timer_exact_cleanup_and_active_unchanged' ELSE 'FAIL:timer_exact_cleanup_and_active_unchanged' END;
