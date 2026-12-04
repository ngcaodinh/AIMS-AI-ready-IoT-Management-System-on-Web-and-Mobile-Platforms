/* Overlay FEAT039 chưa đánh số. Epoch ứng dụng tách khỏi ingress fence/connection generation. */
ALTER TABLE public.devices ADD COLUMN lifecycle_epoch bigint NOT NULL DEFAULT 1 CHECK (lifecycle_epoch>0);
ALTER TABLE public.device_operations
    ADD COLUMN intent_lifecycle_epoch bigint CHECK (intent_lifecycle_epoch>0),
    ADD COLUMN private_reason text,
    ADD COLUMN superseded_by_operation uuid,
    ADD COLUMN revoke_generations bigint[],
    ADD COLUMN cancellation_pending boolean,
    ADD FOREIGN KEY(workspace_id,superseded_by_operation,device_id)
        REFERENCES public.device_operations(workspace_id,device_operation_id,device_id) DEFERRABLE INITIALLY DEFERRED,
    ADD CHECK(superseded_by_operation IS NULL OR
        (operation_type='RESUME' AND state='NEEDS_ATTENTION' AND settled_at IS NOT NULL)),
    ADD CONSTRAINT fixture_device_suspend_intent CHECK (
        (intent_lifecycle_epoch IS NULL AND private_reason IS NULL AND revoke_generations IS NULL AND cancellation_pending IS NULL)
        OR (operation_type='SUSPEND' AND intent_lifecycle_epoch IS NOT NULL AND private_reason IS NOT NULL
            AND char_length(private_reason) BETWEEN 1 AND 500 AND revoke_generations IS NOT NULL AND cancellation_pending IS NOT NULL)
    );
GRANT SELECT (workspace_id,device_id,lifecycle_status,revision,lifecycle_epoch,authorization_version),
    UPDATE (lifecycle_status,revision,lifecycle_epoch,authorization_version,updated_at) ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,device_id,credential_state,credential_generation),
    UPDATE (credential_state) ON public.device_credentials TO iot_runtime;
GRANT SELECT (workspace_id,device_id,device_operation_id,operation_type,settled_at,intent_lifecycle_epoch),
    UPDATE (state,settled_at,superseded_by_operation),
    INSERT (workspace_id,device_id,device_operation_id,operation_type,state,requested_revision,actor_user_id,intent_at,
        intent_lifecycle_epoch,private_reason,revoke_generations,cancellation_pending)
    ON public.device_operations TO iot_runtime;

UPDATE public.devices SET lifecycle_status='ACTIVE' WHERE device_id=pg_temp.fixture_id(301);
INSERT INTO public.devices(workspace_id,device_id,serial_number,template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status)
SELECT workspace_id,pg_temp.fixture_id(302),'SYNTHETIC-SUSPEND-ROLLBACK',
    template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status
FROM public.devices WHERE device_id=pg_temp.fixture_id(301);
INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
SELECT workspace_id,device_id,1,'suspend-fixture-'||device_id,decode(repeat('ab',32),'hex'),'ACTIVE'
FROM public.devices WHERE device_id IN (pg_temp.fixture_id(301),pg_temp.fixture_id(302));
ALTER TABLE public.audit_events ADD CONSTRAINT fixture_suspend_audit_failure
    CHECK (event_type<>'DEVICE_SUSPEND_ADMITTED' OR resource_id IS DISTINCT FROM
        '00000000-0000-0000-0000-000000000302');

INSERT INTO public.devices(workspace_id,device_id,serial_number,template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status)
SELECT workspace_id,pg_temp.fixture_id(303),'SYNTHETIC-C2-RESUSPEND',template_version_id,owner_user_id,
    name,model,hardware_revision,'SUSPENDED' FROM public.devices WHERE device_id=pg_temp.fixture_id(301);
INSERT INTO public.device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(303),2,'suspend-fixture-c2',decode(repeat('ac',32),'hex'),'PROVISIONING');
INSERT INTO public.device_operations(workspace_id,device_id,device_operation_id,operation_type,
    state,requested_revision,actor_user_id,intent_at)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(303),pg_temp.fixture_id(933),'RESUME','PENDING',1,pg_temp.fixture_id(1),now());
