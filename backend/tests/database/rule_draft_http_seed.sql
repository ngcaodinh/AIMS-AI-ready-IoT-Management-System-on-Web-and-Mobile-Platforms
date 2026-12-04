/* Draft/phiên bản/lịch synthetic sau fixture IAM hiện có; runner sinh session riêng. */
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO users(user_id,email_normalized,password_hash,account_status,activation_provenance)
VALUES (pg_temp.fixture_id(3),'owner-rule@example.invalid','invalid-test-verifier','ACTIVE','TEST_FIXTURE');
INSERT INTO memberships(workspace_id,user_id,role,current_grant_generation)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(3),'USER',1);
INSERT INTO membership_grants(workspace_id,user_id,grant_generation)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(3),1);
INSERT INTO rules(workspace_id,rule_id,owner_user_id,name,lifecycle_status,revision,draft_revision)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(701),pg_temp.fixture_id(3),'Rule detail','DISABLED',9,4),
       (pg_temp.fixture_id(101),pg_temp.fixture_id(702),pg_temp.fixture_id(3),'Rule archived','ARCHIVED',7,2);
INSERT INTO rule_drafts(workspace_id,rule_id,trigger_type,trigger_config,condition_ast,schema_version,cooldown_seconds,priority,on_failure)
SELECT workspace_id,rule_id,'MANUAL','{}','{"op":"AND","children":[]}',1,60,'NORMAL','STOP' FROM rules;
INSERT INTO rule_draft_actions(workspace_id,rule_id,action_position,action_type,wait_seconds,action_definition_id)
SELECT workspace_id,rule_id,0,'WAIT',5,pg_temp.fixture_id(900) FROM rules;
INSERT INTO rule_draft_actions(workspace_id,rule_id,action_position,action_type,notification_config,action_definition_id)
VALUES(pg_temp.fixture_id(101),pg_temp.fixture_id(701),1,'NOTIFY','{"message":"Synthetic message","internalMarker":true}',pg_temp.fixture_id(901));
INSERT INTO rule_versions(workspace_id,rule_version_id,rule_id,version_number,trigger_type,trigger_config,condition_ast,
  cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
VALUES
 (pg_temp.fixture_id(101),pg_temp.fixture_id(801),pg_temp.fixture_id(701),1,'SCHEDULE',
  '{"mode":"DAILY","timezone":"UTC","localTime":"09:00"}','{"op":"AND","children":[]}',60,'NORMAL','STOP',decode(repeat('11',32),'hex'),3),
 (pg_temp.fixture_id(101),pg_temp.fixture_id(802),pg_temp.fixture_id(701),2,'SCHEDULE',
  '{"mode":"DAILY","timezone":"UTC","localTime":"08:00"}','{"op":"AND","children":[]}',60,'NORMAL','STOP',decode(repeat('12',32),'hex'),4);
INSERT INTO rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
SELECT workspace_id,rule_version_id,0,'WAIT',5,pg_temp.fixture_id(900) FROM rule_versions;
UPDATE rules SET active_rule_version_id=pg_temp.fixture_id(801),published_rule_version_id=pg_temp.fixture_id(802),lifecycle_status='ENABLED'
WHERE rule_id=pg_temp.fixture_id(701);
INSERT INTO schedule_occurrences(workspace_id,rule_version_id,occurrence_key,scheduled_at,timezone_snapshot,state)
VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(801),'active','2099-01-01T09:00:00Z','UTC','PENDING'),
       (pg_temp.fixture_id(101),pg_temp.fixture_id(802),'published','2099-01-01T08:00:00Z','UTC','PENDING');
