/* Tất cả object dùng role disposable. Không cấp quyền deployment. */
INSERT INTO templates(workspace_id,template_id,name,model,created_by_user_id)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(201),'Threshold input','ESP32',pg_temp.fixture_id(1));
INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(211),pg_temp.fixture_id(201),1,'Threshold input','ESP32',pg_temp.fixture_id(1),
    decode('b5b23f8c26b66e5ee36cace05e77b22aab07636202affd5cf31078cbdc38ee88','hex'));
INSERT INTO datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,min_value,max_value)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(211),'temperature','Temperature','NUMBER','READ','TELEMETRY',-20,100);
INSERT INTO devices(workspace_id,device_id,serial_number,template_version_id,owner_user_id,name,model,lifecycle_status)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'SYNTHETIC-025',pg_temp.fixture_id(211),pg_temp.fixture_id(1),'Threshold sensor','ESP32','ACTIVE');
INSERT INTO device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,'threshold-synthetic',decode(repeat('02',32),'hex'),'ACTIVE');
INSERT INTO device_boot_sessions(workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'00000000-0000-4000-8000-000000000001',1,1,now());
INSERT INTO device_runtime(workspace_id,device_id,current_boot_id,connection_generation,presence_state)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(301),'00000000-0000-4000-8000-000000000001',1,'UNKNOWN');

ALTER TABLE public.outbox_events ADD CONSTRAINT fixture_deny_one_event
    CHECK (payload->>'messageId' IS DISTINCT FROM '00000000-0000-4000-8000-000000000002');

GRANT SELECT (workspace_id,device_id,template_version_id,lifecycle_status),
    UPDATE (updated_at) ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,device_id,current_boot_id,connection_generation,ingestion_sequence),
    UPDATE (ingestion_sequence) ON public.device_runtime TO iot_runtime;
GRANT SELECT (workspace_id,device_id,credential_generation,credential_state,revoked_at),
    UPDATE (revoked_at) ON public.device_credentials TO iot_runtime;
GRANT SELECT (workspace_id,device_id,credential_generation,boot_id,connection_generation,retired_at,
    source_sequence_floor,last_source_sequence), UPDATE (last_source_sequence)
    ON public.device_boot_sessions TO iot_runtime;
GRANT SELECT (workspace_id,template_id,template_version_id,version_number,source_revision,name,model,
    published_at,published_by_user_id,content_digest) ON public.template_versions TO iot_runtime;
/* Trigger 0007 hydrate composite datastream_definitions. */
GRANT SELECT ON public.datastream_definitions,public.datastream_enum_values,public.datastream_capabilities TO iot_runtime;
GRANT EXECUTE ON FUNCTION public.assert_stream_value(public.datastream_definitions,jsonb,boolean) TO iot_runtime;
GRANT SELECT,INSERT ON public.telemetry_receipts,public.telemetry_envelopes,public.telemetry_points TO iot_runtime;
GRANT SELECT,INSERT,UPDATE ON public.device_latest_values TO iot_runtime;
GRANT SELECT (workspace_id,device_id,envelope_id,point_index,schema_version,classification),
    INSERT (workspace_id,device_id,envelope_id,point_index,schema_version,classification)
    ON public.rule_threshold_point_provenance TO iot_runtime;
