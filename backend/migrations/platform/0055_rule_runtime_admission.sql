/* Thêm ledger rate và provenance guard cho execution 2B; không mở job cũ chưa có fence.
 * Phụ thuộc 0053 và trạng thái runtime đã publish ở 0035–0038; không sửa dữ liệu legacy.
 */
CREATE TABLE public.rule_rate_admissions (
    workspace_id uuid NOT NULL,
    rule_id uuid NOT NULL,
    rule_version_id uuid NOT NULL,
    kind text NOT NULL CHECK (kind IN ('EXECUTION','COMMAND')),
    stable_intent_id text NOT NULL CHECK (btrim(stable_intent_id) <> ''),
    episode_generation bigint NOT NULL CHECK (episode_generation > 0),
    admitted_at timestamptz NOT NULL,
    PRIMARY KEY (workspace_id,rule_id,kind,stable_intent_id),
    FOREIGN KEY (workspace_id,rule_id,rule_version_id) REFERENCES public.rule_versions(workspace_id,rule_id,rule_version_id)
);

-- Range (t−60s,t] đếm theo rule, kể cả admission từ bản publish trước đó.
CREATE INDEX ix_rule_rate_admissions_window ON public.rule_rate_admissions(workspace_id,rule_id,kind,admitted_at);
-- Lấy mốc clock chống lùi của cả hai loại dưới cùng khóa RuleRuntime.
CREATE INDEX ix_rule_rate_admissions_clock ON public.rule_rate_admissions(workspace_id,rule_id,admitted_at DESC);

ALTER TABLE public.rule_executions
    ADD COLUMN rule_generation_snapshot bigint CHECK (rule_generation_snapshot > 0),
    ADD COLUMN owner_grant_generation_snapshot bigint CHECK (owner_grant_generation_snapshot > 0),
    ADD COLUMN owner_authorization_version bigint CHECK (owner_authorization_version > 0),
    ADD CONSTRAINT fk_rule_execution_owner_grant FOREIGN KEY
        (workspace_id,owner_user_id_snapshot,owner_grant_generation_snapshot) REFERENCES public.membership_grants,
    ADD CONSTRAINT ck_rule_execution_guard_provenance CHECK (
        num_nonnulls(rule_generation_snapshot,owner_grant_generation_snapshot,owner_authorization_version) IN (0,3)
    );

ALTER TABLE public.action_executions
    ADD COLUMN result_scope text CHECK (result_scope IN ('NONE','TARGET','ACTION','EXECUTION','POLICY_PROPAGATION'));

COMMENT ON TABLE public.rule_rate_admissions IS
    'Admission ổn định theo rule và loại trong cửa sổ trượt; DB clock được giữ không lùi theo ledger.';
COMMENT ON COLUMN public.rule_rate_admissions.workspace_id IS 'Tenant của Rule và ngân sách rate.';
COMMENT ON COLUMN public.rule_rate_admissions.rule_id IS 'Rule được đếm qua mọi phiên bản trong cùng cửa sổ.';
COMMENT ON COLUMN public.rule_rate_admissions.rule_version_id IS 'Version bất biến đã tạo admission.';
COMMENT ON COLUMN public.rule_rate_admissions.kind IS 'Loại EXECUTION hoặc COMMAND chọn cap riêng.';
COMMENT ON COLUMN public.rule_rate_admissions.stable_intent_id IS 'Identity ổn định của trigger hoặc action để replay không tốn thêm rate.';
COMMENT ON COLUMN public.rule_rate_admissions.episode_generation IS 'Generation runtime tạo admission và liên kết chẩn đoán.';
COMMENT ON COLUMN public.rule_rate_admissions.admitted_at IS 'Clock DB sau lock và clamp, dùng cửa sổ trượt 60 giây.';
COMMENT ON COLUMN public.rule_executions.rule_generation_snapshot IS
    'Runtime generation pin khi admission, không cấp quyền cho draft hoặc version đã thay.';
COMMENT ON COLUMN public.rule_executions.owner_grant_generation_snapshot IS
    'Grant owner lúc admission để tránh dùng job cũ sau remove và cấp lại quyền.';
COMMENT ON COLUMN public.rule_executions.owner_authorization_version IS
    'Mốc quyền đã re-evaluate, chỉ cập nhật dưới live lease bằng current DB policy.';
COMMENT ON COLUMN public.action_executions.result_scope IS
    'Phạm vi chặn successor theo FEAT034; tách từ result_code và trạng thái hiển thị.';
