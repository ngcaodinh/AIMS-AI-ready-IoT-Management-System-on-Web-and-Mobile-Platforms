/* Lưu revision của draft đã khóa lúc publish trong snapshot bất biến.
 * Cột nullable giữ nguyên bản ghi cũ và INSERT từ writer cũ, không backfill.
 * Áp trước writer mới. ALTER cần ACCESS EXCLUSIVE; tạo index trong cùng
 * transaction, nên thời gian khóa phụ thuộc kích thước bảng.
 */
ALTER TABLE public.template_versions ADD COLUMN source_revision bigint
 CONSTRAINT ck_template_version_source_revision_positive CHECK (source_revision > 0);

-- Một revision đã biết chỉ xuất bản một lần trong mỗi workspace và family.
CREATE UNIQUE INDEX ux_template_versions_source_revision
 ON public.template_versions (workspace_id, template_id, source_revision)
 WHERE source_revision IS NOT NULL;

COMMENT ON COLUMN public.template_versions.source_revision IS 'Revision draft đã khóa khi công bố snapshot; NULL khi writer cũ chưa lưu nguồn.';
