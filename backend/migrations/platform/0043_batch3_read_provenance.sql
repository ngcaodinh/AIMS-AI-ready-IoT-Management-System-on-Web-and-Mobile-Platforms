/* Giữ projection có provenance riêng; hàng cũ để NULL, không suy diễn lịch sử.
 * ALTER thêm cột nullable không rewrite dữ liệu. Index hỗ trợ tenant/keyset và có thể mất thời gian trên bảng lớn.
 */
ALTER TABLE public.events
    ADD COLUMN wire_event_type text,
    ADD COLUMN wire_payload_digest bytea,
    ADD COLUMN wire_updated_at timestamptz,
    ADD COLUMN resolved_by_user_id uuid,
    ADD COLUMN resolution_reason text,
    ADD CONSTRAINT ck_events_wire_provenance CHECK (
        num_nonnulls(wire_event_type,wire_payload_digest,wire_updated_at) = 0 OR
        (num_nonnulls(wire_event_type,wire_payload_digest,wire_updated_at) = 3
         AND btrim(wire_event_type) <> '' AND octet_length(wire_payload_digest) = 32)
    ),
    ADD FOREIGN KEY (workspace_id,resolved_by_user_id) REFERENCES public.memberships(workspace_id,user_id);

ALTER TABLE public.push_deliveries
    ADD COLUMN diagnostic_revision bigint,
    ADD COLUMN diagnostic_updated_at timestamptz,
    ADD COLUMN diagnostic_reason_code text,
    ADD CONSTRAINT ck_push_delivery_diagnostic CHECK (
        num_nonnulls(diagnostic_revision,diagnostic_updated_at)=0 OR
        (num_nonnulls(diagnostic_revision,diagnostic_updated_at)=2 AND diagnostic_revision > 0)
    );

ALTER TABLE public.push_delivery_attempts
    ADD COLUMN diagnostic_http_status integer CHECK(diagnostic_http_status BETWEEN 100 AND 599),
    ADD COLUMN diagnostic_error_code text,
    ADD COLUMN diagnostic_latency_ms bigint CHECK(diagnostic_latency_ms >= 0);

-- Các index chỉ chứa hàng có bằng chứng projection, sắp thứ tự theo timestamp rồi ID trong đúng tenant.
CREATE INDEX ix_push_delivery_diagnostic_page ON public.push_deliveries(workspace_id,created_at DESC,push_delivery_id DESC)
    WHERE diagnostic_revision IS NOT NULL;
CREATE INDEX ix_audit_http_projection_page ON public.audit_events(workspace_id,created_at DESC,audit_event_id DESC)
    WHERE redacted_diff @> '{"http_projection_version":1}'::jsonb AND workspace_id IS NOT NULL;

COMMENT ON COLUMN public.events.wire_event_type IS 'Loại Event từ producer đã xác minh, không suy từ source_kind.';
COMMENT ON COLUMN public.events.wire_payload_digest IS 'Digest của intent bất biến từ producer Event đã xác minh.';
COMMENT ON COLUMN public.events.wire_updated_at IS 'Mốc transition Event mà writer ghi, không suy từ thời điểm đọc.';
COMMENT ON COLUMN public.events.resolved_by_user_id IS 'Actor resolve đã xác minh, null cho lịch sử chưa có bằng chứng.';
COMMENT ON COLUMN public.events.resolution_reason IS 'Lý do resolve đã validate trước commit, không dựng cho dữ liệu legacy.';
COMMENT ON COLUMN public.push_deliveries.diagnostic_revision IS 'Phiên bản projection từ delivery ledger; NULL khi thiếu provenance.';
COMMENT ON COLUMN public.push_deliveries.diagnostic_updated_at IS 'Mốc transition được delivery writer xác nhận.';
COMMENT ON COLUMN public.push_deliveries.diagnostic_reason_code IS 'Mã lý do hữu hạn, API chỉ đọc các mã đã được duyệt.';
COMMENT ON COLUMN public.push_delivery_attempts.diagnostic_http_status IS 'HTTP status provider đã quan sát, NULL khi chưa xác nhận.';
COMMENT ON COLUMN public.push_delivery_attempts.diagnostic_error_code IS 'Mã lỗi đã chuẩn hóa, API chỉ đọc các mã đã được duyệt.';
COMMENT ON COLUMN public.push_delivery_attempts.diagnostic_latency_ms IS 'Độ trễ provider đã đo thực, tính bằng mili giây.';
