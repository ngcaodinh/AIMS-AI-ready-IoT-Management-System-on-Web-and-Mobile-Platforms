/* Mở hook final claim automation cho broker fixture 2B; role gọi claim không đọc bảng trực tiếp. */
BEGIN;
GRANT SELECT ON public.rules,public.rule_runtime,public.workspace_runtime_quotas,public.rule_executions,
    public.action_executions,public.action_jobs,public.rule_version_actions,public.execution_actuator_snapshots
    TO iot_command_lab_owner;
-- PostgreSQL cần UPDATE trên ít nhất một cột để giữ row lock; không cấp quyền cho claimant.
GRANT UPDATE (revision) ON public.rules,public.workspace_runtime_quotas TO iot_command_lab_owner;
GRANT UPDATE (active_generation) ON public.rule_runtime TO iot_command_lab_owner;
GRANT UPDATE (owner_authorization_version) ON public.rule_executions TO iot_command_lab_owner;
GRANT UPDATE (command_job_generation) ON public.action_executions TO iot_command_lab_owner;
GRANT UPDATE (lease_generation) ON public.action_jobs TO iot_command_lab_owner;

SET ROLE iot_command_lab_owner;

/* Tra owner để bắt đầu thứ tự khóa; query này không phải authorization. */
CREATE OR REPLACE FUNCTION command_lab.automation_action_owner(w uuid,c uuid) RETURNS uuid
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT e.owner_user_id_snapshot FROM public.commands l
    JOIN public.action_executions a ON (a.workspace_id,a.command_id,a.action_execution_id)
        =(l.workspace_id,l.command_id,l.action_execution_id)
    JOIN public.rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id)
        =(a.workspace_id,a.rule_execution_id,a.rule_version_id)
    WHERE l.workspace_id=w AND l.command_id=c AND l.origin_type='AUTOMATION'
$$;

/* Đọc tất cả pin của command ở cả final claim và trước delivery; chỉ caller đã giữ authority làm claim. */
CREATE OR REPLACE FUNCTION command_lab.automation_delivery_current(w uuid,c uuid) RETURNS boolean
LANGUAGE sql VOLATILE SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM public.commands l
        JOIN public.action_executions a ON (a.workspace_id,a.command_id,a.action_execution_id)
            =(l.workspace_id,l.command_id,l.action_execution_id)
        JOIN public.rule_executions e ON (e.workspace_id,e.rule_execution_id,e.rule_version_id)
            =(a.workspace_id,a.rule_execution_id,a.rule_version_id)
        JOIN public.action_jobs j ON (j.workspace_id,j.rule_execution_id,j.action_position)
            =(a.workspace_id,a.rule_execution_id,a.action_position)
        JOIN public.rule_version_actions def ON (def.workspace_id,def.rule_version_id,def.action_position)
            =(a.workspace_id,a.rule_version_id,a.action_position)
        JOIN public.rules r ON (r.workspace_id,r.rule_id,r.owner_user_id)
            =(e.workspace_id,e.rule_id,e.owner_user_id_snapshot)
        JOIN public.rule_runtime rt ON (rt.workspace_id,rt.rule_id)=(e.workspace_id,e.rule_id)
        JOIN public.users u ON u.user_id=r.owner_user_id
        JOIN public.memberships m ON (m.workspace_id,m.user_id)=(e.workspace_id,r.owner_user_id)
        JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
            =(m.workspace_id,m.user_id,m.current_grant_generation)
        JOIN public.devices d ON (d.workspace_id,d.device_id)=(l.workspace_id,l.device_id)
        JOIN public.actuator_states s ON (s.workspace_id,s.device_id,s.stream_key)=(l.workspace_id,l.device_id,l.stream_key)
        JOIN public.execution_actuator_snapshots epoch ON (epoch.workspace_id,epoch.rule_execution_id,epoch.device_id,epoch.stream_key)
            =(e.workspace_id,e.rule_execution_id,l.device_id,l.stream_key)
        WHERE l.workspace_id=w AND l.command_id=c AND l.origin_type='AUTOMATION'
          AND l.state IN ('ADMITTED','DISPATCHING') AND l.deadline_at>clock_timestamp()
          AND def.action_type='SET_VALUE' AND (def.target_device_id,def.target_stream_key)=(l.device_id,l.stream_key)
          AND e.state='RUNNING' AND e.next_action_position=a.action_position AND e.deadline_at>clock_timestamp()
          AND a.state='AWAITING_RESULT' AND j.state='AWAITING_RESULT' AND a.stable_action_id IS NOT NULL
          AND a.command_job_generation=j.lease_generation
          AND r.lifecycle_status='ENABLED' AND r.active_rule_version_id=e.rule_version_id
          AND (rt.current_rule_version_id,rt.active_generation)=(e.rule_version_id,e.rule_generation_snapshot)
          AND u.account_status='ACTIVE' AND NOT u.must_change_password AND m.status='ACTIVE' AND g.revoked_at IS NULL
          AND m.current_grant_generation=e.owner_grant_generation_snapshot
          AND (m.role='ADMIN' OR d.owner_user_id=u.user_id)
          AND epoch.manual_epoch_at_start=l.manual_epoch_snapshot AND s.manual_epoch=l.manual_epoch_snapshot
    )
$$;

/* Đã giữ slot/User/Workspace/Membership. Giữ quota, RuleRuntime và action trước Device/Actuator. */
CREATE OR REPLACE FUNCTION command_lab.lock_automation_action(w uuid,c uuid,owner uuid) RETURNS boolean
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE execution_id uuid; rule uuid; generation bigint;
BEGIN
    SELECT e.rule_execution_id,e.rule_id,e.rule_generation_snapshot INTO execution_id,rule,generation
    FROM public.commands l JOIN public.action_executions a
      ON (a.workspace_id,a.command_id,a.action_execution_id)=(l.workspace_id,l.command_id,l.action_execution_id)
    JOIN public.rule_executions e ON (e.workspace_id,e.rule_execution_id)=(a.workspace_id,a.rule_execution_id)
    WHERE l.workspace_id=w AND l.command_id=c AND l.origin_type='AUTOMATION' AND e.owner_user_id_snapshot=owner;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.workspace_runtime_quotas WHERE workspace_id=w FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.rules WHERE workspace_id=w AND rule_id=rule AND owner_user_id=owner FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.rule_runtime WHERE workspace_id=w AND rule_id=rule AND active_generation=generation FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM public.rule_executions e JOIN public.action_executions a USING(workspace_id,rule_execution_id,rule_version_id)
    JOIN public.action_jobs j USING(workspace_id,rule_execution_id,action_position)
    WHERE e.workspace_id=w AND e.rule_execution_id=execution_id AND a.command_id=c AND a.command_job_generation=j.lease_generation
    FOR UPDATE OF e,a,j;
    IF NOT FOUND OR NOT command_lab.automation_delivery_current(w,c) THEN RETURN false; END IF;
    RETURN true;
END $$;

REVOKE ALL ON FUNCTION command_lab.automation_action_owner(uuid,uuid),
    command_lab.automation_delivery_current(uuid,uuid),command_lab.lock_automation_action(uuid,uuid,uuid) FROM PUBLIC;
RESET ROLE;
COMMIT;
