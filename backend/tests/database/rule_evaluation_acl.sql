/* ACL của role kiểm thử 024, chỉ trong engine disposable.
 * UPDATE trên một cột chỉ để kiểm protocol FOR SHARE, chưa phải authority writer cho production.
 */
GRANT UPDATE (updated_at) ON public.rules,public.devices TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,active_generation,current_rule_version_id),
      UPDATE (active_generation) ON public.rule_runtime TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,rule_id,trigger_config,condition_ast,
              calendar_policy_version,tzdb_version,tzdb_artifact_sha256)
ON public.rule_versions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,action_position,action_type,target_device_id,target_template_version_id,target_stream_key)
ON public.rule_version_actions TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,reference_path,reference_kind,device_id,template_version_id,stream_key)
ON public.rule_version_references TO iot_runtime;
GRANT SELECT (workspace_id,device_id,template_version_id,lifecycle_status,owner_user_id)
ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,device_id,maintenance,presence_state,last_seen_at),
      UPDATE (last_seen_at) ON public.device_runtime TO iot_runtime;
GRANT SELECT (workspace_id,device_id,transition_sequence) ON public.connectivity_transitions TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,data_type,direction)
ON public.datastream_definitions TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,command_type)
ON public.datastream_capabilities TO iot_runtime;
GRANT SELECT (workspace_id,device_id,stream_key,template_version_id,latest_marker_sequence,
              rule_eligible_marker_sequence,latest_received_at,eligibility_reason) ON public.device_latest_values TO iot_runtime;
GRANT SELECT (workspace_id,device_id,envelope_id,ingestion_sequence,observed_at,received_at,time_basis)
ON public.telemetry_envelopes TO iot_runtime;
GRANT SELECT (workspace_id,device_id,envelope_id,stream_key,point_index,quality,value_type,numeric_value,boolean_value,text_value)
ON public.telemetry_points TO iot_runtime;
GRANT SELECT (workspace_id,rule_version_id,trigger_key,decision,rule_execution_id),
      INSERT (workspace_id,rule_version_id,trigger_key,decision,decided_at,rule_execution_id)
ON public.rule_trigger_receipts TO iot_runtime;
GRANT INSERT (workspace_id,rule_execution_id,rule_id,rule_version_id,trigger_key,state,admitted_at,deadline_at,ended_at,owner_user_id_snapshot)
ON public.rule_executions TO iot_runtime;
GRANT SELECT (workspace_id,rule_execution_id,rule_version_id,trigger_key,state) ON public.rule_executions TO iot_runtime;
GRANT INSERT (workspace_id,rule_execution_id,input_snapshot,condition_trace)
ON public.rule_execution_snapshots TO iot_runtime;
