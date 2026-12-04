/* Device/template cùng tenant và khác tenant; Dashboard trùng UUID Rule để kiểm projection. */
INSERT INTO templates(workspace_id,template_id,name,model,created_by_user_id) VALUES
 (pg_temp.fixture_id(101),pg_temp.fixture_id(201),'Own template','ESP32',pg_temp.fixture_id(1)),
 (pg_temp.fixture_id(102),pg_temp.fixture_id(202),'Other template','ESP32',pg_temp.fixture_id(2));
INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest)
 SELECT workspace_id,pg_temp.fixture_id(210+row_number() OVER(ORDER BY workspace_id)::int),
 template_id,1,name,model,created_by_user_id,decode(repeat('01',32),'hex') FROM templates;
INSERT INTO datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,min_value,max_value)
 SELECT workspace_id,template_version_id,stream_key,stream_key,data_type,direction,channel_kind,min_value,max_value
 FROM template_versions CROSS JOIN
 (VALUES('fan','BOOLEAN','READ_WRITE','STATE',NULL::float8,NULL::float8),
        ('temperature','NUMBER','READ','TELEMETRY',-20::float8,100::float8))
 AS stream(stream_key,data_type,direction,channel_kind,min_value,max_value);
INSERT INTO datastream_capabilities SELECT workspace_id,template_version_id,'fan','SET_VALUE','false'::jsonb FROM template_versions;
INSERT INTO devices(device_id,workspace_id,serial_number,template_version_id,owner_user_id,name,model,hardware_revision,lifecycle_status)
VALUES (pg_temp.fixture_id(301),pg_temp.fixture_id(101),'SYNTHETIC-RULE-A',pg_temp.fixture_id(211),pg_temp.fixture_id(3),'Owned','ESP32','1','REGISTERED'),
       (pg_temp.fixture_id(323),pg_temp.fixture_id(102),'SYNTHETIC-RULE-B',pg_temp.fixture_id(212),pg_temp.fixture_id(2),'Foreign','ESP32','1','REGISTERED');
INSERT INTO dashboards(workspace_id,dashboard_id,owner_user_id,title)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(701),pg_temp.fixture_id(3),'Dashboard collision');
