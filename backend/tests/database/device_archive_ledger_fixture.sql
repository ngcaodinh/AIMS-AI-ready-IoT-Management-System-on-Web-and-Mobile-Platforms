/* Dữ kiện synthetic của FEAT039, không tạo xác nhận broker hoặc ghi archive. */
INSERT INTO public.actuator_states (workspace_id,device_id,stream_key,pinned_template_version_id)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'fan',pg_temp.fixture_id(211));

INSERT INTO public.commands (workspace_id,command_id,device_id,stream_key,origin_type,actor_user_id,
    value_type,boolean_value,admitted_at,deadline_at,manual_epoch_snapshot)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(501),pg_temp.fixture_id(301),'fan','MANUAL',pg_temp.fixture_id(1),
    'BOOLEAN',true,now()-interval '20 seconds',now()-interval '10 seconds',0);
UPDATE public.commands SET state='DISPATCHING',dispatch_intent_at=admitted_at+interval '1 second',revision=revision+1
WHERE workspace_id=pg_temp.fixture_id(101) AND command_id=pg_temp.fixture_id(501);
UPDATE public.commands SET state='TIMED_OUT',outcome='UNKNOWN',terminal_at=deadline_at,revision=revision+1
WHERE workspace_id=pg_temp.fixture_id(101) AND command_id=pg_temp.fixture_id(501);

INSERT INTO public.device_operations(workspace_id,device_operation_id,device_id,operation_type,state,
    requested_revision,actor_user_id,intent_at)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(601),pg_temp.fixture_id(301),'REVOKE_CREDENTIAL','NEEDS_ATTENTION',
    1,pg_temp.fixture_id(1),now());

INSERT INTO public.firmware_packages(workspace_id,firmware_package_id,artifact_digest,raw_manifest,signature,
    artifact_reference,artifact_size_bytes,signing_key_fingerprint,signing_key_identifier,manifest_schema_version,
    board_model,hardware_revision,firmware_version,build_identifier,validation_state,created_at)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(1401),decode(repeat('13',32),'hex'),decode('00','hex'),
    decode('00','hex'),'SYNTHETIC-ARCHIVE-ARTIFACT',1,decode(repeat('14',32),'hex'),'SYNTHETIC-KEY',
    1,'ESP32','1','1.0','test','VERIFIED',now());
INSERT INTO public.firmware_package_templates VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(1401),pg_temp.fixture_id(211));

/* Chỉ cấp cột dùng trong query blocker, không đọc payload, bí mật và receipt thô. */
GRANT SELECT (workspace_id,device_id,lifecycle_status,revision) ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,device_id,command_id,state,outcome) ON public.commands TO iot_runtime;
GRANT SELECT (workspace_id,command_id,resolution_status) ON public.command_resolutions TO iot_runtime;
GRANT SELECT (workspace_id,device_id,settled_at,state) ON public.ota_jobs TO iot_runtime;
GRANT SELECT (workspace_id,device_id,settled_at) ON public.device_operations,public.enrollment_cleanup_operations TO iot_runtime;
GRANT SELECT (workspace_id,device_id) ON public.device_enrollment_guards TO iot_runtime;
GRANT SELECT (workspace_id,device_id,state) ON public.enrollment_sessions,public.provisioning_operations TO iot_runtime;
