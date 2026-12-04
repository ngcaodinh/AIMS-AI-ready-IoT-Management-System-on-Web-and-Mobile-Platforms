/* Lưu identity client và receipt của registration 045 bên cạnh khóa server hiện hành.
 * ALTER khóa bảng ngắn để thêm cột nullable; không backfill giả proof, client UUID hay lịch sử.
 * Hàng legacy không có client_installation_id tiếp tục dùng cho revoke nhưng không được nhận làm registration mới.
 */
ALTER TABLE public.push_installations
    ADD COLUMN client_installation_id uuid,
    ADD COLUMN last_request_digest bytea,
    ADD COLUMN last_registered_at timestamptz,
    ADD COLUMN token_invalidated_at timestamptz,
    ADD COLUMN registration_disabled boolean NOT NULL DEFAULT false,
    ADD CONSTRAINT ck_push_installation_registration CHECK (
        (client_installation_id IS NULL AND last_request_digest IS NULL AND last_registered_at IS NULL)
        OR (client_installation_id IS NOT NULL AND client_installation_id <> installation_id
            AND last_request_digest IS NOT NULL AND octet_length(last_request_digest)=32
            AND last_registered_at IS NOT NULL AND app_version IS NOT NULL AND permission_state <> 'UNKNOWN'
            AND client_sequence BETWEEN 1 AND 9007199254740991)
    );

-- Tìm đúng installation toàn cục khi POST/rebind mà không đổi khóa server đang được delivery tham chiếu.
CREATE UNIQUE INDEX uq_push_installations_client_id
    ON public.push_installations(client_installation_id) WHERE client_installation_id IS NOT NULL;

COMMENT ON COLUMN public.push_installations.client_installation_id IS 'UUID client giữ trong cài đặt Android, khác khóa server và không tự cấp quyền.';
COMMENT ON COLUMN public.push_installations.last_request_digest IS 'HMAC của intent chuẩn hóa gồm actor/session và payload; chỉ đối chiếu replay cùng sequence.';
COMMENT ON COLUMN public.push_installations.last_registered_at IS 'Thời điểm server chấp nhận lần đăng ký/đồng bộ mới nhất.';
COMMENT ON COLUMN public.push_installations.token_invalidated_at IS 'Mốc token hiện hành bị provider đánh dấu không đăng ký; giữ digest để chặn hồi sinh cùng token.';
COMMENT ON COLUMN public.push_installations.registration_disabled IS 'DELETE chính chủ tắt cài đặt cho binding hiện hành; replay cùng sequence không bật lại.';
