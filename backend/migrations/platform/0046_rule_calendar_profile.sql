/* Ghi provenance lịch của RuleVersion mới; ALTER lấy khóa ngắn, không backfill version
 * lịch sử vì không có bằng chứng về artifact dùng lúc publish.
 */
ALTER TABLE public.rule_versions
    ADD COLUMN calendar_policy_version integer,
    ADD COLUMN tzdb_version text,
    ADD COLUMN tzdb_artifact_sha256 text,
    ADD CONSTRAINT ck_rule_versions_calendar_profile CHECK (
        num_nonnulls(calendar_policy_version,tzdb_version,tzdb_artifact_sha256)=0
        OR (num_nonnulls(calendar_policy_version,tzdb_version,tzdb_artifact_sha256)=3
            AND calendar_policy_version>0
            AND tzdb_version ~ '^[0-9]{4}[a-z]+$'
            AND tzdb_artifact_sha256 ~ '^[0-9a-f]{64}$'
            AND (trigger_type='SCHEDULE'
                OR jsonb_path_exists(condition_ast,'$.** ? (@.type == "TIME_WINDOW")')))
    );

COMMENT ON COLUMN public.rule_versions.calendar_policy_version IS
    'Phiên bản chính sách lịch đã pin khi publish; NULL nếu không có thời gian hoặc chưa ghi provenance lịch sử.';
COMMENT ON COLUMN public.rule_versions.tzdb_version IS
    'Phiên bản IANA của artifact lịch đã pin khi publish; NULL nếu không có profile đã xác minh.';
COMMENT ON COLUMN public.rule_versions.tzdb_artifact_sha256 IS
    'SHA-256 hex lowercase của byte artifact lịch đã pin khi publish; NULL nếu không có profile đã xác minh.';
