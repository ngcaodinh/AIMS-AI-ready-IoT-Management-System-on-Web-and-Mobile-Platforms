/* Binding synthetic của vector THRESHOLD; seal parent và stream trong cùng seed transaction. */
INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
VALUES (pg_temp.fixture_id(101),'00000000-0000-4000-8000-000000000010',pg_temp.fixture_id(201),
    2,'Threshold vector','ESP32',pg_temp.fixture_id(1),decode(repeat('a1',32),'hex'));
INSERT INTO datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,min_value,max_value)
VALUES (pg_temp.fixture_id(101),'00000000-0000-4000-8000-000000000010',
    'temperature','Temperature','NUMBER','READ','TELEMETRY',-20,100);
INSERT INTO devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status)
VALUES ('00000000-0000-4000-8000-000000000005',pg_temp.fixture_id(101),'SYNTHETIC-PUBLICATION-THRESHOLD',
    '00000000-0000-4000-8000-000000000010',pg_temp.fixture_id(3),'Threshold vector','ESP32','1','REGISTERED');

-- Bản draft thay thế dùng múi giờ khác version đang ENABLED để kiểm không đổi lịch live.
UPDATE rule_drafts SET trigger_type='SCHEDULE',
    trigger_config='{"mode":"DAILY","timezone":"America/Coyhaique","localTime":"09:00"}'
WHERE workspace_id=pg_temp.fixture_id(101) AND rule_id=pg_temp.fixture_id(701);
