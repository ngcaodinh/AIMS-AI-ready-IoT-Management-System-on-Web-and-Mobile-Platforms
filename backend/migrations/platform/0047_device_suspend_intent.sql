/* Thêm fence lifecycle và ý định suspend bền vững cho FEAT039.
 * ALTER giữ khóa bảng trong transaction ngắn; default hằng số khởi tạo epoch
 * cho Device hiện có. Operation lịch sử giữ NULL vì thiếu provenance của writer mới.
 */
ALTER TABLE public.devices
    ADD COLUMN lifecycle_epoch bigint NOT NULL DEFAULT 1
        CONSTRAINT ck_devices_lifecycle_epoch CHECK (lifecycle_epoch > 0);

ALTER TABLE public.device_operations
    ADD COLUMN intent_lifecycle_epoch bigint CHECK (intent_lifecycle_epoch > 0),
    ADD COLUMN private_reason text,
    ADD COLUMN superseded_by_operation uuid,
    ADD COLUMN revoke_generations bigint[],
    ADD COLUMN cancellation_pending boolean,
    -- Suspend có thể thay RESUME ngay dưới fence Device; FK kiểm sau khi insert intent mới.
    ADD CONSTRAINT fk_device_operations_superseded
        FOREIGN KEY (workspace_id,superseded_by_operation,device_id)
        REFERENCES public.device_operations(workspace_id,device_operation_id,device_id)
        DEFERRABLE INITIALLY DEFERRED,
    ADD CONSTRAINT ck_device_operations_superseded CHECK (
        superseded_by_operation IS NULL OR
        (operation_type='RESUME' AND state='NEEDS_ATTENTION' AND settled_at IS NOT NULL)
    ),
    ADD CONSTRAINT ck_device_operations_suspend_intent CHECK (
        num_nonnulls(intent_lifecycle_epoch,private_reason,revoke_generations,cancellation_pending)=0
        OR (operation_type='SUSPEND'
            AND num_nonnulls(intent_lifecycle_epoch,private_reason,revoke_generations,cancellation_pending)=4
            AND char_length(private_reason) BETWEEN 1 AND 500
            AND array_position(revoke_generations,NULL) IS NULL
            AND 0 < ALL(revoke_generations))
    );

COMMENT ON COLUMN public.devices.lifecycle_epoch IS
    'Generation của lifecycle application; độc lập với generation credential và fence của phiên broker.';
COMMENT ON COLUMN public.device_operations.intent_lifecycle_epoch IS
    'Epoch Device tại admission suspend; worker kiểm lại trước khi nhận hoặc settle việc.';
COMMENT ON COLUMN public.device_operations.private_reason IS
    'Lý do Admin đã chuẩn hóa dùng cho custody vận hành; không chiếu qua API hoặc tài khoản inspection.';
COMMENT ON COLUMN public.device_operations.superseded_by_operation IS
    'Operation suspend cùng Device nhận nghĩa vụ cleanup khi thay RESUME đang chờ.';
COMMENT ON COLUMN public.device_operations.revoke_generations IS
    'Các generation cần đối soát thu hồi; mảng rỗng không tự xác nhận tình trạng broker.';
COMMENT ON COLUMN public.device_operations.cancellation_pending IS
    'Ý định dọn việc chưa dispatch đã commit; giữ true tới khi worker đối soát xong.';
