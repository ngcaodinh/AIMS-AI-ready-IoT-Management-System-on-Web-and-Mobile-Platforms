/* Overlay disposable cho 030-B; 0035 giữ nguyên và chưa cấp quyền production. */
GRANT UPDATE (published_rule_version_id,lifecycle_status) ON public.rules TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,rule_version_id,version_number,published_at),
      INSERT (workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,condition_ast,
              schema_version,cooldown_seconds,priority,on_failure,content_digest,published_at,
              source_draft_revision,name_snapshot,calendar_policy_version,tzdb_version,tzdb_artifact_sha256)
ON public.rule_versions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,action_position,wait_seconds),
      INSERT (workspace_id,rule_version_id,action_position,action_definition_id,action_type,wait_seconds,
              target_device_id,target_template_version_id,target_stream_key,target_value,notification_config)
ON public.rule_version_actions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,reference_path,template_version_id),
      INSERT (workspace_id,rule_version_id,reference_path,device_id,template_version_id,stream_key,reference_kind)
ON public.rule_version_references TO iot_runtime;
