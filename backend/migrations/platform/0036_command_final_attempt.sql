/* Cột nullable giữ nguyên lịch sử chưa có lineage. Writer mới cấp thứ tự dưới khóa actuator. */
ALTER TABLE public.actuator_states
    ADD COLUMN last_admission_order bigint NOT NULL DEFAULT 0 CHECK (last_admission_order >= 0);
ALTER TABLE public.commands
    ADD COLUMN admission_order bigint CHECK (admission_order > 0),
    ADD CONSTRAINT uq_command_admission_order UNIQUE (workspace_id, device_id, stream_key, admission_order),
    ADD CONSTRAINT uq_command_attempt_scope UNIQUE (workspace_id, device_id, stream_key, command_id, admission_order);

/* Giữ tuple issuer của attempt xuyên rotate/revoke; không nối tới connection authority mutable. */
ALTER TABLE public.ingress_issuer_bindings
    ADD CONSTRAINT uq_ingress_issuer_attempt_scope
    UNIQUE (workspace_id, device_id, credential_generation, credential_id, broker_slot);

/* Một final claim cho mỗi Command; nối đúng target, admission order và boot đã xác thực. */
CREATE TABLE public.command_final_attempts (
    workspace_id uuid NOT NULL,
    command_id uuid NOT NULL,
    device_id uuid NOT NULL,
    stream_key text NOT NULL,
    admission_order bigint NOT NULL CHECK (admission_order > 0),
    attempt_id uuid NOT NULL UNIQUE,
    lease_id uuid NOT NULL,
    broker_slot text NOT NULL REFERENCES public.ingress_slots (broker_slot),
    broker_term bigint NOT NULL CHECK (broker_term > 0),
    broker_incarnation uuid NOT NULL,
    connection_id uuid NOT NULL,
    connection_generation bigint NOT NULL CHECK (connection_generation > 0),
    fence_revision bigint NOT NULL CHECK (fence_revision > 0),
    credential_id uuid NOT NULL,
    credential_generation bigint NOT NULL,
    boot_id text NOT NULL,
    claimed_at timestamptz NOT NULL,
    PRIMARY KEY (workspace_id, command_id),
    FOREIGN KEY (workspace_id, device_id, stream_key, command_id, admission_order)
        REFERENCES public.commands (workspace_id, device_id, stream_key, command_id, admission_order),
    FOREIGN KEY (workspace_id, device_id, boot_id, credential_generation)
        REFERENCES public.device_boot_sessions (workspace_id, device_id, boot_id, credential_generation),
    CONSTRAINT fk_command_attempt_issuer_scope
        FOREIGN KEY (workspace_id, device_id, credential_generation, credential_id, broker_slot)
        REFERENCES public.ingress_issuer_bindings (workspace_id, device_id, credential_generation, credential_id, broker_slot)
);
REVOKE ALL ON TABLE public.command_final_attempts FROM PUBLIC, iot_runtime;

/* Lý do manual ACK nằm cùng resolution, tách khỏi reason_code máy đọc. */
ALTER TABLE public.command_resolutions
    ADD COLUMN resolution_reason text,
    ADD CONSTRAINT ck_command_resolution_manual_reason CHECK (
        resolution_reason IS NULL OR (
            char_length(resolution_reason) >= 1 AND char_length(resolution_reason) <= 1000
            AND resolved_by_user_id IS NOT NULL AND resolved_at IS NOT NULL
        )
    );

COMMENT ON COLUMN public.actuator_states.last_admission_order IS 'Thứ tự admission gần nhất trên cùng actuator, dùng chung cho mọi nguồn lệnh.';
COMMENT ON COLUMN public.commands.admission_order IS 'Thứ tự ghi lúc admission mới và giữ bất biến. NULL cho lệnh lịch sử chưa có lineage.';
COMMENT ON TABLE public.command_final_attempts IS 'Lineage final claim theo workspace và Command; gắn thứ tự actuator, lease và binding đã xác minh trước khi gửi mạng.';
COMMENT ON COLUMN public.command_final_attempts.workspace_id IS 'Workspace của Command và boot được nối bằng khóa ghép.';
COMMENT ON COLUMN public.command_final_attempts.command_id IS 'Command duy nhất có final claim.';
COMMENT ON COLUMN public.command_final_attempts.device_id IS 'Thiết bị đích của Command và boot.';
COMMENT ON COLUMN public.command_final_attempts.stream_key IS 'Khóa actuator đích từ Command đã pin theo workspace và thiết bị.';
COMMENT ON COLUMN public.command_final_attempts.admission_order IS 'Thứ tự admission của Command trên actuator.';
COMMENT ON COLUMN public.command_final_attempts.attempt_id IS 'UUID duy nhất của final claim đã thắng.';
COMMENT ON COLUMN public.command_final_attempts.lease_id IS 'UUID lease của worker final claim.';
COMMENT ON COLUMN public.command_final_attempts.broker_slot IS 'Slot broker đã đối chiếu với issuer khi ghi final claim của Command.';
COMMENT ON COLUMN public.command_final_attempts.broker_term IS 'Term của slot tại claim, dùng với incarnation để giữ lineage của lần gửi.';
COMMENT ON COLUMN public.command_final_attempts.broker_incarnation IS 'Incarnation của broker tại claim.';
COMMENT ON COLUMN public.command_final_attempts.connection_id IS 'Connection UUID đã xác thực tại claim.';
COMMENT ON COLUMN public.command_final_attempts.connection_generation IS 'Generation của OPEN tại claim, dùng để so phiên điều khiển đã xác thực.';
COMMENT ON COLUMN public.command_final_attempts.fence_revision IS 'Revision binding đã kiểm tại claim.';
COMMENT ON COLUMN public.command_final_attempts.credential_id IS 'Credential ID do issuer xác nhận tại claim.';
COMMENT ON COLUMN public.command_final_attempts.credential_generation IS 'Generation credential của boot đã xác minh.';
COMMENT ON COLUMN public.command_final_attempts.boot_id IS 'Boot được phép cung cấp result cho attempt.';
COMMENT ON COLUMN public.command_final_attempts.claimed_at IS 'Mốc PostgreSQL ghi final claim trước khi gửi mạng.';
COMMENT ON COLUMN public.command_resolutions.resolution_reason IS 'Lý do chuẩn hóa do người dùng nhập khi ACK UNKNOWN; tách khỏi reason_code và cần quyền đọc đã kiểm.';
