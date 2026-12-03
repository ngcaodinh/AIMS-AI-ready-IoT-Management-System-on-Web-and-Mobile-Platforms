/* Bổ sung metadata bản nháp và bản publish đã chốt trong FEAT-TN-022/023/030.
 * Giữ revision, digest, action_position và active pointer hiện hành.
 */
ALTER TABLE public.rules
    ADD COLUMN published_rule_version_id uuid,
    ADD CONSTRAINT fk_rules_published_version
        FOREIGN KEY (workspace_id, rule_id, published_rule_version_id)
        REFERENCES public.rule_versions (workspace_id, rule_id, rule_version_id)
        DEFERRABLE INITIALLY DEFERRED;

/* rule_versions chỉ lưu snapshot publish bất biến với published_at bắt buộc.
 * Version number unique trong rule; không nâng cấp hàng DRAFT có dữ liệu cũ bất nhất.
 * Không lấy active pointer vì version đang chạy có thể cũ hơn version vừa publish.
 */
UPDATE public.rules AS rule
SET published_rule_version_id = latest.rule_version_id
FROM (
    SELECT DISTINCT ON (workspace_id, rule_id) workspace_id, rule_id, rule_version_id
    FROM public.rule_versions
    ORDER BY workspace_id, rule_id, version_number DESC
) AS latest
WHERE (rule.workspace_id, rule.rule_id) = (latest.workspace_id, latest.rule_id)
  AND rule.lifecycle_status <> 'DRAFT';

/* Hàng cũ không có provenance này; để NULL thay vì suy từ draft hiện hành.
 * INSERT của provider v1 phải mang revision và ID đã kiểm từ draft.
 */
ALTER TABLE public.rule_versions
    ADD COLUMN source_draft_revision bigint,
    ADD CONSTRAINT ck_rule_versions_source_draft_revision CHECK (source_draft_revision > 0);
ALTER TABLE public.rule_draft_actions
    ADD COLUMN action_definition_id uuid,
    ADD CONSTRAINT uq_rule_draft_action_definition
        UNIQUE (workspace_id, rule_id, action_definition_id) DEFERRABLE INITIALLY IMMEDIATE;
ALTER TABLE public.rule_version_actions
    ADD COLUMN action_definition_id uuid,
    ADD CONSTRAINT uq_rule_version_action_definition
        UNIQUE (workspace_id, rule_version_id, action_definition_id);

COMMENT ON COLUMN public.rules.published_rule_version_id IS
    'Version publish gần nhất trong cùng rule và workspace; độc lập với version đang chạy.';
COMMENT ON COLUMN public.rule_versions.source_draft_revision IS
    'Draft revision đã pin khi publish; NULL khi lịch sử không ghi provenance này.';
COMMENT ON COLUMN public.rule_draft_actions.action_definition_id IS
    'UUID từ định nghĩa draft v1, ổn định khi đổi thứ tự; NULL khi hàng lịch sử không có UUID.';
COMMENT ON COLUMN public.rule_version_actions.action_definition_id IS
    'UUID định nghĩa đã pin theo version; tách biệt với action_execution_id và giữ NULL lịch sử.';
