/* Cấp đúng cột lifecycle cho role disposable; không mở quyền ở launcher dùng chung. */
-- Trigger quota cập nhật counter dưới workspace fence khi execution kết thúc.
GRANT SELECT(workspace_id,active_execution_count,revision), INSERT(workspace_id,active_execution_count),
      UPDATE(active_execution_count,revision) ON public.workspace_runtime_quotas TO iot_runtime;
GRANT UPDATE(authorization_version) ON public.workspaces TO iot_runtime;
GRANT UPDATE(active_rule_version_id) ON public.rules TO iot_runtime;
GRANT SELECT(workspace_id,rule_id,active_generation,runtime_revision,current_rule_version_id),
      UPDATE(active_generation,runtime_revision,current_rule_version_id,error_disabled_reason)
ON public.rule_runtime TO iot_runtime;
GRANT SELECT(workspace_id,rule_version_id,state), UPDATE(state) ON public.schedule_occurrences TO iot_runtime;
GRANT SELECT(workspace_id,rule_execution_id,rule_id,rule_version_id,state),
      UPDATE(state,failure_reason,ended_at) ON public.rule_executions TO iot_runtime;
GRANT SELECT(workspace_id,rule_execution_id,action_position,state,command_id),
      UPDATE(state,reason_code,ended_at) ON public.action_executions TO iot_runtime;
GRANT SELECT(workspace_id,rule_execution_id,action_position,state),
      UPDATE(state,lease_until) ON public.action_jobs TO iot_runtime;

/* Dùng Rule enabled sẵn có; một WAIT đang chạy đủ để kiểm quota và generation fence. */
INSERT INTO public.rule_runtime(workspace_id,rule_id,active_generation,cooldown_until,current_rule_version_id)
SELECT workspace_id,rule_id,4,TIMESTAMPTZ '2099-01-01T09:05:00Z',active_rule_version_id
FROM public.rules WHERE rule_id='00000000-0000-0000-0000-000000000701';
INSERT INTO public.rule_executions(workspace_id,rule_execution_id,rule_id,rule_version_id,trigger_key,
                                  state,admitted_at,deadline_at,owner_user_id_snapshot)
SELECT workspace_id,'00000000-0000-0000-0000-000000000990',rule_id,active_rule_version_id,
       'lifecycle-wait-fixture','WAITING',statement_timestamp(),statement_timestamp()+interval '15 minutes',owner_user_id
FROM public.rules WHERE rule_id='00000000-0000-0000-0000-000000000701';
INSERT INTO public.action_executions(workspace_id,rule_execution_id,action_position,action_execution_id,
                                    rule_version_id,state,started_at)
SELECT workspace_id,rule_execution_id,0,'00000000-0000-0000-0000-000000000991',rule_version_id,'WAITING',admitted_at
FROM public.rule_executions WHERE rule_execution_id='00000000-0000-0000-0000-000000000990';
INSERT INTO public.action_jobs(workspace_id,rule_execution_id,action_position,state,due_at)
SELECT workspace_id,rule_execution_id,action_position,'WAITING',started_at+interval '5 seconds'
FROM public.action_executions WHERE action_execution_id='00000000-0000-0000-0000-000000000991';
