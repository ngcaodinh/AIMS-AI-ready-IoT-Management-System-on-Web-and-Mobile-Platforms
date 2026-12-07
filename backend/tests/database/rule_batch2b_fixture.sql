/* Provision writer và một chuỗi WAIT/NOTIFY chỉ trên cluster disposable.
 * Quyền ghi cần cho UoW, quota trigger và outbox, không cấp quyền đọc verifier hoặc secret.
 */
GRANT SELECT ON public.rule_runtime,public.rule_execution_snapshots,public.rule_executions,
    public.rule_version_actions,public.action_executions,public.action_jobs,public.events,
    public.notifications,public.rule_rate_admissions,public.actuator_states,
    public.execution_actuator_snapshots,public.workspace_runtime_quotas,public.event_episode_clears
TO iot_runtime;
GRANT SELECT(workspace_id,rule_version_id,rule_id,schema_version,trigger_type,trigger_config,condition_ast,
    priority,cooldown_seconds,on_failure,name_snapshot,calendar_policy_version,tzdb_version,tzdb_artifact_sha256)
ON public.rule_versions TO iot_runtime;
GRANT SELECT ON public.execution_history_late_evidence TO iot_runtime;
GRANT SELECT(workspace_id,command_id,evidence_type,command_evidence_id,received_at)
ON public.command_evidence TO iot_runtime;
GRANT INSERT ON public.rule_runtime,public.rule_execution_snapshots,public.rule_executions,public.action_executions,
    public.action_jobs,public.events,public.notifications,public.event_occurrences,public.event_webhook_targets,
    public.rule_rate_admissions,public.execution_actuator_snapshots,public.workspace_runtime_quotas,
    public.outbox_consumptions,public.push_deliveries,public.execution_history_late_evidence,public.event_episode_clears
TO iot_runtime;
GRANT UPDATE(definition_snapshot,trigger_snapshot), DELETE ON public.rule_execution_snapshots TO iot_runtime;
GRANT UPDATE(active_generation,current_rule_version_id,cooldown_until,runtime_revision,cooldown_rule_version_id,
    cooldown_trigger_key,cooldown_generation,error_disabled_reason) ON public.rule_runtime TO iot_runtime;
GRANT UPDATE(revision,active_rule_version_id,lifecycle_status) ON public.rules TO iot_runtime;
GRANT UPDATE(active_execution_count,revision) ON public.workspace_runtime_quotas TO iot_runtime;
GRANT UPDATE(manual_epoch) ON public.actuator_states TO iot_runtime;
GRANT UPDATE(state,ended_at,next_action_position,owner_authorization_version,history_revision,history_updated_at,
    failure_reason,terminal_action_position) ON public.rule_executions TO iot_runtime;
GRANT UPDATE(state,started_at,ended_at,wait_due_at,reason_code,result_code,result_scope)
ON public.action_executions TO iot_runtime;
GRANT UPDATE(state,due_at,lease_until,lease_generation,attempt_count) ON public.action_jobs TO iot_runtime;
GRANT UPDATE(read_at) ON public.notifications TO iot_runtime;
GRANT UPDATE(status,revision,wire_updated_at,acknowledged_at,acknowledged_by_user_id,
    resolved_at,resolved_by_user_id,resolution_reason) ON public.events TO iot_runtime;
GRANT SELECT(workspace_id,user_id,route_key,key_digest,request_digest,sanitized_result,admitted_at,
    expires_at,state,response_status) ON public.workspace_idempotency_records TO iot_runtime;
GRANT INSERT(workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,
    admitted_at,expires_at,state,response_status,sanitized_result),
    UPDATE(request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
ON public.workspace_idempotency_records TO iot_runtime;
GRANT SELECT(outbox_event_id) ON public.outbox_events TO iot_runtime;
GRANT SELECT(workspace_id,push_delivery_id,notification_id,recipient_user_id,state,diagnostic_revision,
    diagnostic_updated_at,diagnostic_reason_code) ON public.push_deliveries TO iot_runtime;
GRANT SELECT(workspace_id,push_delivery_id) ON public.push_delivery_attempts TO iot_runtime;
GRANT SELECT(installation_id,binding_generation,active_session_id,active_user_id,permission_state,
    enabled,token_digest,token_invalidated_at) ON public.push_installations TO iot_runtime;
GRANT SELECT(workspace_id,user_id,enabled,minimum_severity) ON public.workspace_notification_preferences TO iot_runtime;
GRANT SELECT(workspace_id,webhook_subscription_id,owner_user_id,lifecycle_status,revision,endpoint_revision,
    verified_endpoint_revision,active_secret_version) ON public.webhook_subscriptions TO iot_runtime;
GRANT SELECT(workspace_id,webhook_subscription_id,event_type) ON public.webhook_subscription_events TO iot_runtime;
GRANT SELECT(workspace_id,webhook_subscription_id,device_id) ON public.webhook_subscription_devices TO iot_runtime;
GRANT EXECUTE ON FUNCTION public.can_read_batch2b_realtime_v1(uuid,uuid,text,text,uuid),
    public.read_batch2b_realtime_outbox_v1(uuid,uuid) TO iot_runtime;

/* Socket Batch 2B dùng chung listener và truy vấn quyền với resource legacy. */
GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT SELECT(workspace_id,dashboard_id,owner_user_id,lifecycle_status) ON public.dashboards TO iot_runtime;
GRANT SELECT(workspace_id,command_id,device_id) ON public.commands TO iot_runtime;

/* Khởi tạo runtime cho version synthetic đã publish. Giữ nguyên immutable action chain. */
INSERT INTO public.rule_runtime(workspace_id,rule_id,active_generation,current_rule_version_id)
SELECT workspace_id,rule_id,4,active_rule_version_id FROM public.rules
WHERE rule_id='00000000-0000-0000-0000-000000000701'
ON CONFLICT(workspace_id,rule_id) DO UPDATE SET active_generation=4,
    current_rule_version_id=EXCLUDED.current_rule_version_id,cooldown_until=NULL;
