/* Kiểm nguồn revision bất biến trong graph fixture hai workspace, rollback sau test. */
DO $$ BEGIN
 IF (SELECT count(*) FROM template_versions WHERE version_number=1 AND source_revision IS NULL) <> 2 THEN
  RAISE EXCEPTION 'Legacy template versions must keep unknown provenance';
 END IF;
END $$;
SELECT 'PASS:legacy_template_versions_keep_unknown_source_revision';

/* Cùng revision có thể được dùng một lần trong mỗi family ở hai workspace. */
INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest,source_revision)
SELECT workspace_id,pg_temp.fixture_id(230+row_number() OVER(ORDER BY workspace_id)::int),
 template_id,2,name,model,created_by_user_id,decode(repeat('02',32),'hex'),1
FROM templates;
SELECT 'PASS:template_source_revision_is_scoped_to_family';

SELECT pg_temp.rejects('template_source_revision_duplicate_rejected',
 $$INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest,source_revision)
 SELECT workspace_id,pg_temp.fixture_id(233),template_id,3,name,model,created_by_user_id,decode(repeat('03',32),'hex'),1
 FROM templates WHERE workspace_id=pg_temp.fixture_id(101)$$,
 '23505','ux_template_versions_source_revision');

SELECT pg_temp.rejects('template_source_revision_zero_rejected',
 $$INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_by_user_id,content_digest,source_revision)
 SELECT workspace_id,pg_temp.fixture_id(233),template_id,3,name,model,created_by_user_id,decode(repeat('03',32),'hex'),0
 FROM templates WHERE workspace_id=pg_temp.fixture_id(101)$$,
 '23514','ck_template_version_source_revision_positive');

SELECT pg_temp.rejects('template_source_revision_update_rejected',
 $$UPDATE template_versions SET source_revision=2
 WHERE workspace_id=pg_temp.fixture_id(101) AND version_number=2$$,
 '23514','ck_record_immutable');
