/* DB-08: cho writer hạn chế thêm child khi công bố template trong cùng transaction.
 * Yêu cầu bootstrap owner trước. Thay ba trigger lấy khóa DDL có timeout từ runner,
 * không backfill hoặc sửa marker, hàng đã công bố, hay seal của các domain khác.
 */
DO $$
DECLARE
    guard_owner oid := pg_catalog.to_regrole('iot_template_guard_owner');
BEGIN
    -- Phải có SET để chuyển ownership, nhưng migrator không kế thừa quyền của guard.
    IF current_user <> 'iot_migrator' OR guard_owner IS NULL
       OR EXISTS (SELECT FROM pg_catalog.pg_roles WHERE oid = guard_owner
                  AND (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole
                       OR rolreplication OR rolbypassrls))
       OR (SELECT count(*) FROM pg_catalog.pg_auth_members WHERE roleid = guard_owner) <> 1
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE roleid = guard_owner
                      AND member = 'iot_migrator'::regrole
                      AND set_option AND NOT inherit_option AND NOT admin_option)
       OR EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member = guard_owner)
       OR pg_catalog.pg_has_role('iot_runtime', guard_owner, 'MEMBER')
       OR pg_catalog.has_schema_privilege(guard_owner, 'public', 'CREATE')
       OR NOT pg_catalog.has_function_privilege(guard_owner, 'pg_catalog.pg_control_system()', 'EXECUTE') THEN
        RAISE EXCEPTION 'Template guard owner must be provisioned before migration';
    END IF;
END $$;

GRANT USAGE ON SCHEMA public TO iot_template_guard_owner;
GRANT SELECT (workspace_id, template_version_id, publication_transaction_id, publication_cluster_id)
    ON public.template_versions TO iot_template_guard_owner;

/* Xác nhận child thuộc đúng workspace/version được tạo trong transaction và cluster hiện tại.
 * Input: NEW của ba bảng child template. Output: NEW nếu provenance khớp;
 * lỗi 23514 với seal hiện có nếu thiếu parent, marker NULL hoặc marker không khớp.
 */
CREATE FUNCTION public.enforce_template_published_child_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    -- Tra khóa ghép tĩnh; XID cấp cao nhất vẫn giữ nguyên qua SAVEPOINT.
    IF NOT EXISTS (
        SELECT FROM public.template_versions AS parent
        WHERE parent.workspace_id = NEW.workspace_id
          AND parent.template_version_id = NEW.template_version_id
          AND parent.publication_transaction_id = pg_catalog.pg_current_xact_id()
          AND parent.publication_cluster_id = (SELECT system_identifier FROM pg_catalog.pg_control_system())
    ) THEN
        RAISE EXCEPTION 'Published content cannot be extended'
            USING ERRCODE = '23514', CONSTRAINT = 'ck_published_child_sealed';
    END IF;
    RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION public.enforce_template_published_child_insert() FROM PUBLIC, iot_runtime;

DROP TRIGGER tr_published_child ON public.datastream_definitions;
CREATE TRIGGER tr_published_child BEFORE INSERT ON public.datastream_definitions
    FOR EACH ROW EXECUTE FUNCTION public.enforce_template_published_child_insert();
DROP TRIGGER tr_published_child ON public.datastream_enum_values;
CREATE TRIGGER tr_published_child BEFORE INSERT ON public.datastream_enum_values
    FOR EACH ROW EXECUTE FUNCTION public.enforce_template_published_child_insert();
DROP TRIGGER tr_published_child ON public.datastream_capabilities;
CREATE TRIGGER tr_published_child BEFORE INSERT ON public.datastream_capabilities
    FOR EACH ROW EXECUTE FUNCTION public.enforce_template_published_child_insert();

-- PostgreSQL yêu cầu CREATE lúc đổi owner; thu hồi trong cùng transaction.
GRANT CREATE ON SCHEMA public TO iot_template_guard_owner;
ALTER FUNCTION public.enforce_template_published_child_insert() OWNER TO iot_template_guard_owner;
REVOKE CREATE ON SCHEMA public FROM iot_template_guard_owner;

DO $template_guard_function_acl$
BEGIN
    -- Default ACL tùy môi trường không được để lại EXECUTE cho role thứ ba.
    IF NOT EXISTS (
        SELECT FROM pg_catalog.pg_proc AS routine
        CROSS JOIN LATERAL pg_catalog.aclexplode(routine.proacl) AS acl
        WHERE routine.oid = 'public.enforce_template_published_child_insert()'::regprocedure
          AND routine.proowner = 'iot_template_guard_owner'::regrole
        GROUP BY routine.proowner
        HAVING count(*) = 1 AND bool_and(acl.grantee = routine.proowner
            AND acl.grantor = routine.proowner AND acl.privilege_type = 'EXECUTE' AND NOT acl.is_grantable)
    ) OR pg_catalog.has_schema_privilege('iot_template_guard_owner', 'public', 'CREATE')
      OR pg_catalog.has_function_privilege('iot_runtime', 'public.enforce_template_published_child_insert()', 'EXECUTE') THEN
        RAISE EXCEPTION 'Template publication guard has unexpected privileges';
    END IF;
END $template_guard_function_acl$;

DO $template_guard_parent_acl$
BEGIN
    -- Kiểm quyền hiệu lực vì ACL của PUBLIC cũng áp dụng cho owner dù role có NOINHERIT.
    IF (SELECT array_agg(attname::text ORDER BY attname)
        FROM pg_catalog.pg_attribute
        WHERE attrelid = 'public.template_versions'::regclass AND attnum > 0 AND NOT attisdropped
          AND pg_catalog.has_column_privilege('iot_template_guard_owner', attrelid, attnum, 'SELECT'))
        IS DISTINCT FROM ARRAY['publication_cluster_id', 'publication_transaction_id',
                               'template_version_id', 'workspace_id'] THEN
        RAISE EXCEPTION 'Template publication guard has unexpected readable parent columns';
    END IF;
END $template_guard_parent_acl$;
