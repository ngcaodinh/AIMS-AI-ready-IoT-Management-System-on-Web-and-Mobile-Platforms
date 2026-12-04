/* FEAT-TN-025: lưu watermark, provenance episode và reservation trong scope RuleRuntime.
 * Giữ receipt lịch sử với phase NULL. Không cấp quyền hoặc công bố event mới.
 */
ALTER TABLE public.rule_trigger_states
    ADD COLUMN first_sample_envelope_id uuid,
    ADD COLUMN first_sample_point_index integer,
    ADD COLUMN last_sample_received_at timestamptz,
    ADD COLUMN last_sample_envelope_id uuid,
    ADD COLUMN last_sample_point_index integer,
    ADD CONSTRAINT ck_rule_trigger_watermark CHECK (
        num_nonnulls(last_sample_received_at, last_sample_envelope_id, last_sample_point_index) IN (0, 3)
        AND (last_sample_point_index IS NULL OR last_sample_point_index BETWEEN 0 AND 9)
    ),
    ADD CONSTRAINT ck_rule_trigger_first_point CHECK (
        num_nonnulls(first_sample_envelope_id, first_sample_point_index) = 0
        OR (num_nonnulls(first_sample_envelope_id, first_sample_point_index) = 2
            AND first_sample_point_index BETWEEN 0 AND 9 AND is_armed AND hold_started_at IS NOT NULL
            AND last_sample_received_at IS NOT NULL
            AND (hold_started_at, first_sample_envelope_id, first_sample_point_index)
                <= (last_sample_received_at, last_sample_envelope_id, last_sample_point_index))
    );

ALTER TABLE public.rule_trigger_receipts
    ALTER COLUMN decision DROP NOT NULL,
    ALTER COLUMN decided_at DROP NOT NULL,
    ADD COLUMN phase text,
    ADD COLUMN episode_id uuid,
    ADD COLUMN source_device_id uuid,
    ADD COLUMN source_stream_key text,
    ADD COLUMN first_sample_received_at timestamptz,
    ADD COLUMN first_sample_envelope_id uuid,
    ADD COLUMN first_sample_point_index integer,
    ADD COLUMN last_sample_received_at timestamptz,
    ADD COLUMN last_sample_envelope_id uuid,
    ADD COLUMN last_sample_point_index integer,
    ADD COLUMN triggered_at timestamptz,
    ADD COLUMN runtime_revision bigint,
    ADD COLUMN generation bigint,
    ADD COLUMN cooldown_until timestamptz,
    ADD COLUMN reason_code text,
    ADD CONSTRAINT uq_rule_trigger_receipt_episode UNIQUE (workspace_id, episode_id),
    ADD CONSTRAINT uq_rule_trigger_receipt_fence UNIQUE (workspace_id, rule_version_id, trigger_key, generation),
    ADD CONSTRAINT ck_rule_trigger_receipt_phase CHECK (
        CASE phase
            WHEN 'PENDING' THEN decision IS NULL AND decided_at IS NULL AND rule_execution_id IS NULL
            WHEN 'FINAL' THEN decision IS NOT NULL AND decided_at IS NOT NULL
                AND decided_at >= triggered_at
                AND ((decision IN ('ADMITTED', 'NO_MATCH')) = (rule_execution_id IS NOT NULL))
            ELSE phase IS NULL AND decision IS NOT NULL AND decided_at IS NOT NULL
        END
    ),
    ADD CONSTRAINT ck_rule_trigger_receipt_episode CHECK (
        CASE WHEN phase IS NULL THEN
            num_nonnulls(episode_id, source_device_id, source_stream_key, first_sample_received_at,
                first_sample_envelope_id, first_sample_point_index, last_sample_received_at, last_sample_envelope_id,
                last_sample_point_index, triggered_at, runtime_revision, generation, cooldown_until, reason_code) = 0
            AND trigger_key NOT LIKE 'threshold:v1:%'
        ELSE
            num_nonnulls(episode_id, source_device_id, source_stream_key, first_sample_received_at,
                first_sample_envelope_id, first_sample_point_index, last_sample_received_at, last_sample_envelope_id,
                last_sample_point_index, triggered_at, runtime_revision, generation, cooldown_until, reason_code) = 14
            AND length(source_stream_key) BETWEEN 1 AND 128 AND length(reason_code) BETWEEN 1 AND 64
            AND first_sample_point_index BETWEEN 0 AND 9 AND last_sample_point_index BETWEEN 0 AND 9
            AND runtime_revision > 0 AND generation > 0
            AND (first_sample_received_at, first_sample_envelope_id, first_sample_point_index)
                <= (last_sample_received_at, last_sample_envelope_id, last_sample_point_index)
            AND last_sample_received_at <= triggered_at
            AND trigger_key = 'threshold:v1:' || rule_version_id::text || ':' || last_sample_envelope_id::text
                || ':' || last_sample_point_index::text
            AND (phase <> 'PENDING' OR (reason_code = 'FIRED' AND cooldown_until > triggered_at))
        END
    );

ALTER TABLE public.rule_runtime
    ADD COLUMN runtime_revision bigint NOT NULL DEFAULT 1 CHECK (runtime_revision > 0),
    ADD COLUMN cooldown_rule_version_id uuid,
    ADD COLUMN cooldown_trigger_key text,
    ADD COLUMN cooldown_generation bigint,
    ADD CONSTRAINT ck_rule_runtime_cooldown_owner CHECK (
        num_nonnulls(cooldown_rule_version_id, cooldown_trigger_key, cooldown_generation) = 0
        OR (num_nonnulls(cooldown_rule_version_id, cooldown_trigger_key, cooldown_generation) = 3
            AND cooldown_until IS NOT NULL AND cooldown_generation BETWEEN 1 AND active_generation)
    ),
    ADD CONSTRAINT fk_rule_runtime_cooldown_version FOREIGN KEY (workspace_id, rule_id, cooldown_rule_version_id)
        REFERENCES public.rule_versions (workspace_id, rule_id, rule_version_id),
    ADD CONSTRAINT fk_rule_runtime_cooldown_episode
        FOREIGN KEY (workspace_id, cooldown_rule_version_id, cooldown_trigger_key, cooldown_generation)
        REFERENCES public.rule_trigger_receipts (workspace_id, rule_version_id, trigger_key, generation);

COMMENT ON COLUMN public.rule_trigger_states.first_sample_envelope_id IS
    'Envelope của mẫu mở đầu hold đang theo dõi; NULL khi chưa có hold có provenance.';
COMMENT ON COLUMN public.rule_trigger_states.first_sample_point_index IS
    'Vị trí từ 0 đến 9 của mẫu mở đầu hold trong envelope.';
COMMENT ON COLUMN public.rule_trigger_states.last_sample_received_at IS
    'Thời điểm server nhận mẫu gần nhất đã đưa vào watermark của trigger.';
COMMENT ON COLUMN public.rule_trigger_states.last_sample_envelope_id IS
    'Envelope của mẫu gần nhất đã đưa vào watermark của trigger.';
COMMENT ON COLUMN public.rule_trigger_states.last_sample_point_index IS
    'Vị trí từ 0 đến 9 của mẫu cuối trong watermark.';
COMMENT ON COLUMN public.rule_trigger_receipts.phase IS
    'NULL cho quyết định lịch sử, PENDING cho episode threshold chưa quyết định, FINAL cho kết quả bền vững.';
COMMENT ON COLUMN public.rule_trigger_receipts.episode_id IS
    'Định danh episode threshold duy nhất trong workspace; NULL với receipt lịch sử.';
COMMENT ON COLUMN public.rule_trigger_receipts.source_device_id IS
    'Thiết bị của điểm nguồn đã xác nhận khi mở episode threshold.';
COMMENT ON COLUMN public.rule_trigger_receipts.source_stream_key IS
    'Khóa stream nguồn đã xác nhận cho episode threshold.';
COMMENT ON COLUMN public.rule_trigger_receipts.first_sample_received_at IS
    'Thời điểm server nhận mẫu mở đầu hold của episode này.';
COMMENT ON COLUMN public.rule_trigger_receipts.first_sample_envelope_id IS
    'Envelope của mẫu mở đầu hold đã ghim vào receipt.';
COMMENT ON COLUMN public.rule_trigger_receipts.first_sample_point_index IS
    'Vị trí từ 0 đến 9 của mẫu mở đầu hold trong envelope đã ghim.';
COMMENT ON COLUMN public.rule_trigger_receipts.last_sample_received_at IS
    'Thời điểm server nhận mẫu chốt episode, khác thời điểm trigger.';
COMMENT ON COLUMN public.rule_trigger_receipts.last_sample_envelope_id IS
    'Envelope chứa mẫu chốt episode, tham gia khóa chống replay.';
COMMENT ON COLUMN public.rule_trigger_receipts.last_sample_point_index IS
    'Vị trí từ 0 đến 9 của mẫu chốt episode trong envelope.';
COMMENT ON COLUMN public.rule_trigger_receipts.triggered_at IS
    'Thời điểm trigger được ghi nhận sau mẫu chốt episode.';
COMMENT ON COLUMN public.rule_trigger_receipts.runtime_revision IS
    'Revision runtime tại lúc giữ episode, dùng để đối soát quyết định.';
COMMENT ON COLUMN public.rule_trigger_receipts.generation IS
    'Thế hệ runtime đã giữ episode, tham gia khóa nhận diện fence.';
COMMENT ON COLUMN public.rule_trigger_receipts.cooldown_until IS
    'Deadline cooldown của episode tại thời điểm giữ chỗ.';
COMMENT ON COLUMN public.rule_trigger_receipts.reason_code IS
    'Mã nguyên nhân hữu hạn của trạng thái threshold, không chứa dữ liệu thô.';
COMMENT ON COLUMN public.rule_runtime.runtime_revision IS
    'Revision dương dùng CAS khi cập nhật runtime của rule.';
COMMENT ON COLUMN public.rule_runtime.cooldown_rule_version_id IS
    'Phiên bản rule đã giữ khoảng nghỉ, giữ nguyên khi active version đổi.';
COMMENT ON COLUMN public.rule_runtime.cooldown_trigger_key IS
    'Khóa receipt của episode đã giữ khoảng nghỉ.';
COMMENT ON COLUMN public.rule_runtime.cooldown_generation IS
    'Generation của episode đã giữ khoảng nghỉ, có thể cũ hơn active_generation sau restart hoặc publish.';
