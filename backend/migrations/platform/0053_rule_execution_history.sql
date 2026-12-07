/* Bổ sung provenance history cho decision và action của Batch 2B.
 * Cột nullable giữ nguyên hàng cũ chưa đủ snapshot, không backfill từ draft hoặc telemetry hiện tại.
 * ALTER kiểm constraint trên bảng hiện hữu; index phục vụ keyset theo thứ tự thống nhất của FEAT035.
 */
ALTER TABLE public.rule_executions
    DROP CONSTRAINT rule_executions_state_check,
    ADD CONSTRAINT rule_executions_state_check CHECK (state IN (
        'RUNNING','WAITING','SUCCEEDED','PARTIAL','FAILED','CANCELLED','NEEDS_ATTENTION','NO_MATCH','SKIPPED'
    )),
    ADD COLUMN history_revision bigint CHECK (history_revision > 0),
    ADD COLUMN history_updated_at timestamptz,
    ADD COLUMN terminal_action_position integer CHECK (terminal_action_position BETWEEN 0 AND 4),
    ADD CONSTRAINT ck_rule_execution_history_revision CHECK (
        (history_revision IS NULL AND history_updated_at IS NULL)
        OR (history_revision IS NOT NULL AND history_updated_at IS NOT NULL AND history_updated_at >= admitted_at)
    );

ALTER TABLE public.rule_execution_snapshots
    ADD COLUMN trigger_snapshot jsonb CHECK (jsonb_typeof(trigger_snapshot) = 'object');

ALTER TABLE public.action_executions
    ADD COLUMN stable_action_id text CHECK (stable_action_id ~ '^[0-9a-f]{64}$'),
    ADD COLUMN wait_due_at timestamptz,
    ADD COLUMN result_code text CHECK (result_code IN (
        'SUCCEEDED','FAILED_KNOWN','CANCELLED_GUARD','CANCELLED_DEADLINE','UNKNOWN'
    )),
    ADD CONSTRAINT uq_action_execution_stable_id UNIQUE (workspace_id,stable_action_id);

-- Hỗ trợ tuple giảm dần cả hai thành phần sau khi giới hạn theo workspace/rule.
CREATE INDEX ix_execution_history_keyset ON public.rule_executions (
    workspace_id,rule_id,admitted_at DESC,rule_execution_id DESC
) WHERE history_revision IS NOT NULL;

-- Tách late evidence chiếu ra history khỏi Command ledger để không đảo thứ tự Device/Execution lock.
CREATE TABLE public.execution_history_late_evidence (
    workspace_id uuid NOT NULL,
    rule_execution_id uuid NOT NULL,
    action_position integer NOT NULL,
    command_evidence_id uuid NOT NULL,
    received_at timestamptz NOT NULL,
    PRIMARY KEY (workspace_id,rule_execution_id,action_position,command_evidence_id),
    FOREIGN KEY (workspace_id,rule_execution_id,action_position) REFERENCES public.action_executions,
    FOREIGN KEY (workspace_id,rule_execution_id) REFERENCES public.rule_execution_snapshots ON DELETE CASCADE
);

COMMENT ON COLUMN public.rule_executions.history_revision IS
    'Revision projection từ writer có provenance; NULL không đủ dữ liệu để công bố history v1.';
COMMENT ON COLUMN public.rule_executions.history_updated_at IS
    'Giờ cập nhật snapshot/timeline cùng commit với revision, không suy ra từ giờ HTTP.';
COMMENT ON COLUMN public.rule_executions.terminal_action_position IS
    'Vị trí action gây kết quả terminal theo thứ tự ưu tiên FEAT034, bắt đầu từ 0.';
COMMENT ON COLUMN public.rule_execution_snapshots.trigger_snapshot IS
    'Intake đã xác minh và đóng băng khi quyết định, không đọc latest trigger config.';
COMMENT ON COLUMN public.action_executions.stable_action_id IS
    'SHA-256 identity theo action-runtime v1, dùng chung khi chạy lại hoặc khôi phục.';
COMMENT ON COLUMN public.action_executions.wait_due_at IS
    'Thời điểm WAIT đã ghi lúc bắt đầu, tồn tại cả sau khi job kết thúc.';
COMMENT ON COLUMN public.action_executions.result_code IS
    'Nhóm kết quả action FEAT034, không thay trạng thái Command hay ActionExecution.';
COMMENT ON TABLE public.execution_history_late_evidence IS
    'Chiếu ID và mốc evidence an toàn cùng revision history; purge snapshot không đụng Command ledger.';
COMMENT ON COLUMN public.execution_history_late_evidence.workspace_id IS
    'Workspace giữ phạm vi của action và evidence khi đọc lịch sử.';
COMMENT ON COLUMN public.execution_history_late_evidence.rule_execution_id IS
    'Execution sở hữu action và snapshot lịch sử đang giữ.';
COMMENT ON COLUMN public.execution_history_late_evidence.action_position IS
    'Vị trí từ 0 của action có Command nhận bằng chứng đến trễ.';
COMMENT ON COLUMN public.execution_history_late_evidence.command_evidence_id IS
    'Định danh từ Command ledger để replay không chiếu trùng bằng chứng.';
COMMENT ON COLUMN public.execution_history_late_evidence.received_at IS
    'Thời điểm backend nhận bằng chứng, dùng sắp lịch sử của action.';
