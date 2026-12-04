/* ACL của fixture riêng cho 023; overlay đọc chạy trước. Quyền DELETE cấp cho fixture
 * để kiểm giao dịch adapter; chưa là ACL production hoặc giới hạn row theo tenant.
 */
GRANT INSERT (workspace_id,rule_id,owner_user_id,name,created_at,updated_at),
      UPDATE (name,revision,draft_revision,updated_at) ON public.rules TO iot_runtime;
GRANT INSERT (workspace_id,rule_id,schema_version,trigger_type,trigger_config,condition_ast,
              priority,cooldown_seconds,on_failure),
      UPDATE (schema_version,trigger_type,trigger_config,condition_ast,priority,cooldown_seconds,on_failure)
ON public.rule_drafts TO iot_runtime;
GRANT INSERT (workspace_id,rule_id,action_position,action_definition_id,action_type,wait_seconds,
              target_device_id,target_template_version_id,target_stream_key,target_value,notification_config)
ON public.rule_draft_actions TO iot_runtime;
GRANT SELECT (workspace_id,rule_id),
      INSERT (workspace_id,rule_id,reference_path,device_id,template_version_id,stream_key,reference_kind)
ON public.rule_draft_references TO iot_runtime;
GRANT DELETE ON public.rule_draft_actions,public.rule_draft_references TO iot_runtime;
GRANT SELECT (workspace_id,device_id,owner_user_id,template_version_id,lifecycle_status),
      UPDATE (updated_at) ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,data_type,direction,min_value,max_value)
ON public.datastream_definitions TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,enum_value)
ON public.datastream_enum_values TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,command_type)
ON public.datastream_capabilities TO iot_runtime;
/* Khớp writer column ACL hiện có: tước quyền insert cấp ở role IAM fixture trước đó. */
REVOKE INSERT ON public.audit_events,public.outbox_events FROM iot_runtime;
/* Chỉ các cột projection và exact filter FEAT040; writer fixture không đọc diff hoặc session. */
REVOKE SELECT ON public.audit_events FROM iot_runtime;
GRANT SELECT (audit_event_id,workspace_id,actor_user_id,event_type,outcome,occurred_at,created_at,
              resource_type,resource_id,correlation_id) ON public.audit_events TO iot_runtime;
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,resource_type,resource_id,
              correlation_id,occurred_at,reason_code,redacted_diff,client_type) ON public.audit_events TO iot_runtime;
GRANT INSERT (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
ON public.outbox_events TO iot_runtime;
