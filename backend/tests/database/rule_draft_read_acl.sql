/* Quyền SELECT chỉ cho fixture 023 trên PostgreSQL do phiên sở hữu.
 * Các cột gồm projection, predicate, khóa join và sort của query thật.
 */
GRANT SELECT (workspace_id,rule_id,owner_user_id,name,lifecycle_status,published_rule_version_id,
              active_rule_version_id,revision,draft_revision,created_at,updated_at) ON public.rules TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,schema_version,trigger_type,trigger_config,condition_ast,
              priority,cooldown_seconds,on_failure) ON public.rule_drafts TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,action_position,action_definition_id,action_type,wait_seconds,
              target_device_id,target_stream_key,target_value,notification_config) ON public.rule_draft_actions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,trigger_type) ON public.rule_versions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,scheduled_at,state) ON public.schedule_occurrences TO iot_runtime;
