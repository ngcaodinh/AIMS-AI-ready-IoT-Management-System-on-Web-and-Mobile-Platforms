-- Lưu cấu hình wire theo aggregate để giữ ID ASCII và mobileOrder thưa.
-- Không tạo giả dữ liệu từ widget UUID legacy; GET/PATCH tiếp tục chặn row legacy chưa có codec.
ALTER TABLE public.dashboards
    ADD COLUMN widget_config jsonb NOT NULL DEFAULT '[]'::jsonb,
    ADD CONSTRAINT ck_dashboards_widget_config CHECK (
        CASE WHEN jsonb_typeof(widget_config) = 'array'
             THEN jsonb_array_length(widget_config) <= 20 ELSE false END
    ),
    ADD CONSTRAINT ck_dashboards_safe_revision CHECK (revision <= 9007199254740991);

COMMENT ON COLUMN public.dashboards.widget_config IS
    'Mảng widget canonical của DashboardDTO, lưu nguyên tử cùng revision; không chứa credential hoặc authority.';

-- Chỉ mở cột cần cho create/read/CAS và giao dịch outbox, không cấp DELETE hay quyền đổi owner.
GRANT SELECT (workspace_id,dashboard_id,owner_user_id,title,schema_version,revision,lifecycle_status,created_at,updated_at,widget_config),
      INSERT (workspace_id,dashboard_id,owner_user_id,title,created_at,updated_at),
      UPDATE (title,revision,lifecycle_status,updated_at,widget_config)
ON public.dashboards TO iot_runtime;
GRANT SELECT (workspace_id,dashboard_id) ON public.dashboard_widgets TO iot_runtime;
GRANT SELECT (workspace_id,device_id,owner_user_id,template_version_id,lifecycle_status),
      UPDATE (updated_at) ON public.devices TO iot_runtime;
GRANT SELECT (workspace_id,template_version_id,stream_key,direction)
ON public.datastream_definitions TO iot_runtime;
GRANT INSERT (outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
ON public.outbox_events TO iot_runtime;
