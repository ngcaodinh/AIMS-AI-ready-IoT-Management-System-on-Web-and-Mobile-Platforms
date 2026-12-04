/* Bổ sung snapshot phiên và bằng chứng intent cho delivery v1; các hàng legacy giữ NULL.
 * Chỉ worker dùng snapshot có provenance từ lần admission; không nối phiên hiện hành để backfill.
 * ALTER khóa catalog ngắn, còn index recovery quét delivery đang SENDING.
 */
ALTER TABLE public.push_deliveries
    ADD COLUMN active_session_id_snapshot uuid,
    ADD FOREIGN KEY (recipient_user_id,active_session_id_snapshot) REFERENCES public.sessions(user_id,session_id);

ALTER TABLE public.push_delivery_attempts
    ADD COLUMN dispatch_lease_generation bigint CHECK(dispatch_lease_generation > 0),
    ADD COLUMN dispatch_token_digest bytea CHECK(octet_length(dispatch_token_digest)=32),
    ADD COLUMN late_accepted_at timestamptz,
    ADD CONSTRAINT ck_push_dispatch_attempt_fence CHECK (
        (dispatch_lease_generation IS NULL)=(dispatch_token_digest IS NULL)
    );

-- Recovery tìm intent hết lease theo timestamp, vẫn cập nhật đúng khóa workspace/delivery sau guard.
CREATE INDEX ix_push_delivery_expired_leases
    ON public.push_deliveries(lease_until,workspace_id,push_delivery_id)
    WHERE state='SENDING' AND active_session_id_snapshot IS NOT NULL;

-- Cap PUSH_TEST theo account qua nhiều tenant, trong khi namespace idempotency vẫn có workspace.
CREATE INDEX ix_push_test_account_cap
    ON public.workspace_idempotency_records(user_id,admitted_at DESC)
    WHERE route_key='PUSH_TEST_ADMIT_V1' AND state='COMPLETED' AND user_id IS NOT NULL;

COMMENT ON COLUMN public.push_deliveries.active_session_id_snapshot IS 'Phiên của recipient tại fanout admission; rebind không retarget delivery.';
COMMENT ON COLUMN public.push_delivery_attempts.dispatch_lease_generation IS 'Lease epoch đã commit khi tạo send intent; response cũ không thay parent.';
COMMENT ON COLUMN public.push_delivery_attempts.dispatch_token_digest IS 'Digest equality tại intent để callback UNREGISTERED không hạ token khác.';
COMMENT ON COLUMN public.push_delivery_attempts.late_accepted_at IS 'Quan sát provider ACCEPTED tới sau khi lease mất; không ghi đè outcome đã settle hoặc xác nhận banner/read.';
