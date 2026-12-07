/* Publish version MANUAL riêng cho RunNow, với IF rỗng và chuỗi WAIT/NOTIFY được seal cùng transaction. */
INSERT INTO public.rule_versions(workspace_id,rule_version_id,rule_id,version_number,trigger_type,
    trigger_config,condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(803),pg_temp.fixture_id(701),3,'MANUAL',
    '{}','{"op":"AND","children":[]}',60,'NORMAL','STOP',decode(repeat('14',32),'hex'),4);

INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_definition_id,
    action_type,wait_seconds,notification_config)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(803),0,pg_temp.fixture_id(900),'WAIT',5,NULL),
    (pg_temp.fixture_id(101),pg_temp.fixture_id(803),1,pg_temp.fixture_id(902),'NOTIFY',NULL,
     '{"message":"Batch 2B fixture alert"}');

UPDATE public.rules SET active_rule_version_id=pg_temp.fixture_id(803),
    published_rule_version_id=pg_temp.fixture_id(803)
WHERE workspace_id=pg_temp.fixture_id(101) AND rule_id=pg_temp.fixture_id(701);
