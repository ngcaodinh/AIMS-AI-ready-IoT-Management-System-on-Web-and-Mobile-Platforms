/* Thêm NOTIFY sau WAIT trong transaction tạo version, trước khi gắn pointer publish. */
INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_definition_id,
    action_type,notification_config)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(801),1,pg_temp.fixture_id(902),'NOTIFY',
    '{"message":"Batch 2B fixture alert"}');
