/* Chốt đích webhook cùng occurrence Event và lưu quyết định clear trước khi NOTIFY được chạy.
 * Phụ thuộc provenance Event của 0043. Không backfill target hay requeue Event lịch sử.
 */
CREATE TABLE public.event_webhook_targets (
    workspace_id uuid NOT NULL,
    occurrence_id uuid NOT NULL,
    webhook_subscription_id uuid NOT NULL,
    subscription_revision bigint NOT NULL CHECK (subscription_revision > 0),
    endpoint_revision bigint NOT NULL CHECK (endpoint_revision > 0),
    secret_version bigint NOT NULL CHECK (secret_version > 0),
    owner_grant_generation bigint NOT NULL CHECK (owner_grant_generation > 0),
    owner_authorization_version bigint NOT NULL CHECK (owner_authorization_version > 0),
    PRIMARY KEY (workspace_id,occurrence_id,webhook_subscription_id),
    FOREIGN KEY (workspace_id,occurrence_id) REFERENCES public.event_occurrences,
    FOREIGN KEY (workspace_id,webhook_subscription_id,secret_version)
        REFERENCES public.webhook_secret_versions
);

CREATE TABLE public.event_episode_clears (
    workspace_id uuid NOT NULL REFERENCES public.workspaces,
    episode_key text NOT NULL CHECK (btrim(episode_key) <> ''),
    cleared_at timestamptz NOT NULL,
    PRIMARY KEY (workspace_id,episode_key)
);

ALTER TABLE public.events
    ADD COLUMN recipient_decision text CHECK (recipient_decision IN ('INBOX_COMMITTED','SUPPRESSED_PERMISSION')),
    ADD COLUMN notify_execution_id uuid,
    ADD COLUMN notify_action_id uuid,
    ADD CONSTRAINT ck_event_notify_action_pair CHECK ((notify_execution_id IS NULL)=(notify_action_id IS NULL));

-- Chặn một action tạo hai episode, giữ identity riêng với unique workspace/episode ở dưới.
CREATE UNIQUE INDEX uq_events_notify_action ON public.events(workspace_id,notify_execution_id,notify_action_id)
    WHERE notify_action_id IS NOT NULL;

-- Mỗi episode key đã mang workspace và nguồn; constraint hỗ trợ đối chiếu conflict cùng scope.
CREATE UNIQUE INDEX uq_events_workspace_episode ON public.events(workspace_id,episode_key)
    WHERE wire_payload_digest IS NOT NULL;

COMMENT ON TABLE public.event_webhook_targets IS
    'Đích webhook đóng băng lúc commit occurrence; worker chỉ được thu hẹp quyền của snapshot này.';
COMMENT ON TABLE public.event_episode_clears IS
    'Quyết định clear từ nguồn đã xác minh; ACK, read và resolve thủ công không được ghi bảng này.';
COMMENT ON COLUMN public.event_episode_clears.workspace_id IS 'Tenant sở hữu episode đã clear.';
COMMENT ON COLUMN public.event_episode_clears.episode_key IS 'Khóa nguồn bất biến dùng lại khi NOTIFY chạy sau clear.';
COMMENT ON COLUMN public.event_episode_clears.cleared_at IS 'Mốc clear ghi lần đầu từ nguồn đã xác minh.';
COMMENT ON COLUMN public.event_webhook_targets.workspace_id IS 'Tenant chung của occurrence và đích nhận.';
COMMENT ON COLUMN public.event_webhook_targets.occurrence_id IS 'Occurrence đã commit làm nguồn của đích nhận.';
COMMENT ON COLUMN public.event_webhook_targets.webhook_subscription_id IS 'Subscription đủ điều kiện tại thời điểm commit.';
COMMENT ON COLUMN public.event_webhook_targets.subscription_revision IS 'Revision subscription đã kiểm lúc khóa đích.';
COMMENT ON COLUMN public.event_webhook_targets.endpoint_revision IS 'Revision endpoint đã xác minh để worker giữ đúng authority.';
COMMENT ON COLUMN public.event_webhook_targets.secret_version IS 'Version ký đã chọn, chỉ giữ tham chiếu ở bảng này.';
COMMENT ON COLUMN public.event_webhook_targets.owner_grant_generation IS 'Generation quyền của chủ subscription lúc tạo đích.';
COMMENT ON COLUMN public.event_webhook_targets.owner_authorization_version IS 'Revision quyền của chủ subscription khi khóa đích nhận.';
COMMENT ON COLUMN public.events.recipient_decision IS
    'Quyết định recipient đóng băng lần đầu, NULL chỉ cho Event không có provenance từ writer 037.';
COMMENT ON COLUMN public.events.notify_execution_id IS
    'Execution ID của receipt NOTIFY, tách biệt episode key và vẫn giữ khi history hết hạn.';
COMMENT ON COLUMN public.events.notify_action_id IS
    'Action ID của receipt NOTIFY; không được dùng thay trigger episode của producer.';

-- Dùng cùng wake channel của 0031; chỉ gửi ID sau commit, consumer vẫn kiểm scope khi đọc.
CREATE TRIGGER notify_batch2b_realtime_outbox
AFTER INSERT ON public.outbox_events
FOR EACH ROW
WHEN (NEW.workspace_id IS NOT NULL AND NEW.payload_schema_version=1
    AND NEW.event_type IN ('event.updated','notification.created','NOTIFICATION_READ','execution.updated'))
EXECUTE FUNCTION public.notify_realtime_outbox();
