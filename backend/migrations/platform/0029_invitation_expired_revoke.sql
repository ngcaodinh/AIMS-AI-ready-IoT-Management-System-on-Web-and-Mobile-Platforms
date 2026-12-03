/*
 * WF066 M2 cho phép Admin thu hồi lời mời chưa dùng dù expiry đã được ghi.
 * Thay CHECK trong một ALTER TABLE dưới transaction ledger; kiểm hàng hiện có,
 * không backfill hoặc sửa bất kỳ timestamp, revision, grant hay membership nào.
 * Trigger 0011 giữ nguyên mốc đã ghi. Trigger 0016 vẫn quản lý revision.
 * Rollback DDL trước commit giữ CHECK cũ; sau khi đã có hàng vừa expired vừa
 * revoked, rollback ứng dụng không xóa bằng chứng hoặc áp ngược CHECK 0016.
 */
ALTER TABLE public.workspace_invitations
    DROP CONSTRAINT ck_invitation_terminal_shape,
    ADD CONSTRAINT ck_invitation_terminal_shape CHECK (
        (used_at IS NULL OR (
            revoked_at IS NULL AND expired_at IS NULL
            AND used_at >= issued_at AND used_at < expires_at
        ))
        AND (revoked_at IS NULL OR (
            revoked_at >= issued_at AND (expired_at IS NULL OR revoked_at >= expired_at)
        ))
        AND (expired_at IS NULL OR expired_at >= expires_at)
    );
