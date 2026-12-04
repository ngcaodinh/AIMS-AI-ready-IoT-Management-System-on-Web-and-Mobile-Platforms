/* Version immutable và Device pin cho IF latest marker. Nối sau seed synthetic của FEAT023. */
INSERT INTO rule_versions(workspace_id,rule_version_id,rule_id,version_number,trigger_type,trigger_config,condition_ast,
                          cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(810),pg_temp.fixture_id(701),3,'MANUAL','{}',
       '{"op":"AND","children":[{"type":"VALUE","deviceId":"00000000-0000-0000-0000-000000000301","stream":"temperature","operator":"GT","value":32}]}',
       60,'NORMAL','STOP',decode(repeat('13',32),'hex'),4);
INSERT INTO rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(810),0,'WAIT',5,pg_temp.fixture_id(901));
INSERT INTO rule_version_references(workspace_id,rule_version_id,reference_path,device_id,template_version_id,stream_key,reference_kind)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(810),'/conditions/children/0',pg_temp.fixture_id(301),
       pg_temp.fixture_id(211),'temperature','CONDITION');
UPDATE rules SET active_rule_version_id=pg_temp.fixture_id(810),published_rule_version_id=pg_temp.fixture_id(810)
WHERE workspace_id=pg_temp.fixture_id(101) AND rule_id=pg_temp.fixture_id(701);
INSERT INTO rule_runtime(workspace_id,rule_id,active_generation,current_rule_version_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(701),2,pg_temp.fixture_id(810));
INSERT INTO device_credentials(workspace_id,device_id,credential_generation,credential_identifier,verifier_digest,credential_state)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,'synthetic-rule-024',decode(repeat('01',32),'hex'),'ACTIVE');
INSERT INTO device_boot_sessions(workspace_id,device_id,boot_id,credential_generation,connection_generation,started_at)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(301),'synthetic-rule-boot',1,1,clock_timestamp());
INSERT INTO device_runtime(workspace_id,device_id,connection_generation,presence_state,current_boot_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(301),1,'ONLINE','synthetic-rule-boot');
