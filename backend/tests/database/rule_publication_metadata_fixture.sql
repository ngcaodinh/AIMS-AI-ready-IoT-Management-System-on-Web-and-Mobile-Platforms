/* Fixture FEAT-TN-023/030 cho DB riêng đã áp đến 0034; rollback cả seed và 0035.
 * Caller đặt các file fixture và migration cùng thư mục trong container của phiên.
 */
\set ON_ERROR_STOP on
\ir fixture.sql
SET CONSTRAINTS ALL DEFERRED;

/* Tạo hai rule có cùng ID local để kiểm backfill và FK theo đúng workspace. */
INSERT INTO public.rules (workspace_id, rule_id, owner_user_id, name, lifecycle_status, revision, draft_revision)
VALUES
    (pg_temp.fixture_id(101), pg_temp.fixture_id(701), pg_temp.fixture_id(1), 'Synthetic A', 'DISABLED', 9, 4),
    (pg_temp.fixture_id(102), pg_temp.fixture_id(701), pg_temp.fixture_id(2), 'Synthetic B', 'DISABLED', 3, 2),
    (pg_temp.fixture_id(101), pg_temp.fixture_id(702), pg_temp.fixture_id(1), 'Unpublished', 'DRAFT', 1, 1),
    (pg_temp.fixture_id(101), pg_temp.fixture_id(703), pg_temp.fixture_id(1), 'Archived', 'ARCHIVED', 6, 3);

INSERT INTO public.rule_versions
    (workspace_id, rule_version_id, rule_id, version_number, trigger_type, trigger_config, condition_ast,
     cooldown_seconds, priority, on_failure, content_digest)
SELECT pg_temp.fixture_id(workspace_key), pg_temp.fixture_id(version_key), pg_temp.fixture_id(rule_key),
       version_number, 'MANUAL', '{}', '{"op":"AND","children":[]}', 60, 'NORMAL', 'STOP', decode(repeat('03', 32), 'hex')
FROM (VALUES (101, 701, 801, 1), (101, 701, 802, 2), (102, 701, 803, 1),
             (101, 702, 804, 1), (101, 703, 805, 1)) AS seed(workspace_key, rule_key, version_key, version_number);
INSERT INTO public.rule_version_actions (workspace_id, rule_version_id, action_position, action_type, wait_seconds)
SELECT workspace_id, rule_version_id, 0, 'WAIT', 5 FROM public.rule_versions;
UPDATE public.rules
SET lifecycle_status = 'ENABLED', active_rule_version_id = pg_temp.fixture_id(801)
WHERE workspace_id = pg_temp.fixture_id(101) AND rule_id = pg_temp.fixture_id(701);

INSERT INTO public.rule_drafts
    (workspace_id, rule_id, trigger_type, trigger_config, condition_ast, schema_version, cooldown_seconds, priority, on_failure)
SELECT workspace_id, rule_id, 'MANUAL', '{}', '{"op":"AND","children":[]}', 1, 60, 'NORMAL', 'STOP' FROM public.rules;
INSERT INTO public.rule_draft_actions (workspace_id, rule_id, action_position, action_type, wait_seconds)
SELECT workspace_id, rule_id, 0, 'WAIT', 5 FROM public.rule_drafts;
SET CONSTRAINTS ALL IMMEDIATE;

\ir 0035_rule_publication_metadata.sql
SET CONSTRAINTS ALL IMMEDIATE;

/* Dừng fixture khi backfill đổi active/concurrency state hoặc bịa provenance cũ. */
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM public.rules WHERE workspace_id = pg_temp.fixture_id(101) AND rule_id = pg_temp.fixture_id(701)
            AND published_rule_version_id = pg_temp.fixture_id(802) AND active_rule_version_id = pg_temp.fixture_id(801)
            AND lifecycle_status = 'ENABLED' AND revision = 9 AND draft_revision = 4
    ) OR NOT EXISTS (
        SELECT FROM public.rules WHERE workspace_id = pg_temp.fixture_id(102) AND rule_id = pg_temp.fixture_id(701)
            AND published_rule_version_id = pg_temp.fixture_id(803) AND active_rule_version_id IS NULL
    ) OR NOT EXISTS (
        SELECT FROM public.rules WHERE rule_id = pg_temp.fixture_id(702) AND published_rule_version_id IS NULL
    ) OR NOT EXISTS (
        SELECT FROM public.rules WHERE rule_id = pg_temp.fixture_id(703)
            AND lifecycle_status = 'ARCHIVED' AND published_rule_version_id = pg_temp.fixture_id(805)
            AND active_rule_version_id IS NULL AND revision = 6 AND draft_revision = 3
    ) THEN
        RAISE EXCEPTION 'Incorrect published pointer or altered live revision';
    END IF;
    IF EXISTS (SELECT FROM public.rule_versions WHERE source_draft_revision IS NOT NULL)
        OR EXISTS (SELECT FROM public.rule_draft_actions WHERE action_definition_id IS NOT NULL)
        OR EXISTS (SELECT FROM public.rule_version_actions WHERE action_definition_id IS NOT NULL) THEN
        RAISE EXCEPTION 'Legacy provenance was fabricated';
    END IF;
END $$;
SELECT 'PASS:legacy_publication_metadata_upgrade';

SELECT pg_temp.rejects('foreign_published_pointer', $case$
    UPDATE public.rules SET published_rule_version_id = pg_temp.fixture_id(803)
    WHERE workspace_id = pg_temp.fixture_id(101) AND rule_id = pg_temp.fixture_id(701)
    $case$, '23503', 'fk_rules_published_version');

SELECT pg_temp.rejects('invalid_source_draft_revision', $case$
    INSERT INTO public.rule_versions
        (workspace_id, rule_version_id, rule_id, version_number, trigger_type, trigger_config, condition_ast,
         cooldown_seconds, priority, on_failure, content_digest, source_draft_revision)
    VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(810), pg_temp.fixture_id(701), 3,
        'MANUAL', '{}', '{"op":"AND","children":[]}', 60, 'NORMAL', 'STOP', decode(repeat('04', 32), 'hex'), 0)
    $case$, '23514', 'ck_rule_versions_source_draft_revision');

/* Giữ cùng definition ID khi persist draft/version, kể cả hai workspace khác nhau. */
UPDATE public.rule_draft_actions SET action_definition_id = pg_temp.fixture_id(900);
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO public.rule_versions
    (workspace_id, rule_version_id, rule_id, version_number, trigger_type, trigger_config, condition_ast,
     cooldown_seconds, priority, on_failure, content_digest, source_draft_revision)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(810), pg_temp.fixture_id(701), 3, 'MANUAL', '{}',
    '{"op":"AND","children":[]}', 60, 'NORMAL', 'STOP', decode(repeat('04', 32), 'hex'), 4);
INSERT INTO public.rule_version_actions
    (workspace_id, rule_version_id, action_position, action_type, wait_seconds, action_definition_id)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(810), 0, 'WAIT', 5, pg_temp.fixture_id(900));
SET CONSTRAINTS ALL IMMEDIATE;
SELECT 'PASS:scoped_definition_identity_and_revision';

SELECT pg_temp.rejects('duplicate_draft_definition', $case$
    INSERT INTO public.rule_draft_actions
        (workspace_id,rule_id,action_position,action_type,wait_seconds,action_definition_id)
    VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(701),1,'WAIT',5,pg_temp.fixture_id(900))
    $case$, '23505', 'uq_rule_draft_action_definition');
SELECT pg_temp.rejects('duplicate_version_definition', $case$
    INSERT INTO public.rule_version_actions
        (workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
    VALUES (pg_temp.fixture_id(101),pg_temp.fixture_id(810),1,'WAIT',5,pg_temp.fixture_id(900))
    $case$, '23505', 'uq_rule_version_action_definition');
SELECT pg_temp.rejects('sealed_definition_identity', $case$
    UPDATE public.rule_version_actions SET action_definition_id = pg_temp.fixture_id(901)
    WHERE workspace_id = pg_temp.fixture_id(101) AND rule_version_id = pg_temp.fixture_id(810)
    $case$, '23514', 'ck_record_immutable');
SELECT pg_temp.rejects('sealed_legacy_revision_provenance', $case$
    UPDATE public.rule_versions SET source_draft_revision = 9
    WHERE workspace_id = pg_temp.fixture_id(101) AND rule_version_id = pg_temp.fixture_id(802)
    $case$, '23514', 'ck_record_immutable');
ROLLBACK;
