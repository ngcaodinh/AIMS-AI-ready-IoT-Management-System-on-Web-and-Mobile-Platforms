/* Dùng routine canonical 0038; chỉ cấp quyền cho role fixture đã cô lập. */
GRANT EXECUTE ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT SELECT (workspace_id,rule_id,owner_user_id) ON public.rules TO iot_runtime;
REVOKE SELECT ON public.outbox_events FROM iot_runtime;
GRANT EXECUTE ON FUNCTION public.read_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT SELECT (workspace_id,dashboard_id,owner_user_id,lifecycle_status) ON public.dashboards TO iot_runtime;
/* Cùng truy vấn batch legacy còn đối chiếu COMMAND, dù request hiện chỉ có RULE. */
GRANT SELECT (workspace_id,command_id,device_id) ON public.commands TO iot_runtime;
