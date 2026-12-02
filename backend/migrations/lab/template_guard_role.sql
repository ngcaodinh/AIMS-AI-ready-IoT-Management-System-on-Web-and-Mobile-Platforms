/* Chuẩn bị owner riêng cho guard template trong DB lab bằng quản trị viên cluster.
 * Role và membership được tạo nguyên tử; role trùng tên hoặc lệch quyền phải dừng.
 */
DO $$
DECLARE
    guard_owner oid;
    migrator oid := 'iot_migrator'::regrole;
    provenance constant text := 'IoT DB-08 template publication guard owner';
BEGIN
    IF current_database() <> 'iot_platform_lab'
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = current_user AND rolsuper) THEN
        RAISE EXCEPTION 'Template guard bootstrap requires the platform lab cluster administrator';
    END IF;

    -- Dùng cùng khóa độc quyền của runner trong DB này trước khi đọc role.
    -- Transaction bootstrap nhả khóa trước khi runner bắt đầu áp migration.
    PERFORM pg_catalog.pg_advisory_xact_lock(17001, 1);

    SELECT oid INTO guard_owner FROM pg_catalog.pg_roles WHERE rolname = 'iot_template_guard_owner';
    IF guard_owner IS NULL THEN
        CREATE ROLE iot_template_guard_owner NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
            NOCREATEROLE NOREPLICATION NOBYPASSRLS;
        COMMENT ON ROLE iot_template_guard_owner IS 'IoT DB-08 template publication guard owner';
        GRANT iot_template_guard_owner TO iot_migrator WITH SET TRUE, INHERIT FALSE, ADMIN FALSE;
        guard_owner := 'iot_template_guard_owner'::regrole;
    END IF;

    -- Chỉ tái sử dụng role đã được bootstrap, với một đường SET dành cho migrator.
    IF pg_catalog.shobj_description(guard_owner, 'pg_authid') IS DISTINCT FROM provenance
       OR EXISTS (SELECT FROM pg_catalog.pg_roles WHERE oid = guard_owner
                  AND (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole
                       OR rolreplication OR rolbypassrls))
       OR EXISTS (SELECT FROM pg_catalog.pg_db_role_setting WHERE setrole = guard_owner)
       OR (SELECT count(*) FROM pg_catalog.pg_auth_members WHERE roleid = guard_owner) <> 1
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE roleid = guard_owner
                      AND member = migrator AND set_option AND NOT inherit_option AND NOT admin_option)
       OR EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member = guard_owner) THEN
        RAISE EXCEPTION 'Unexpected template guard role provenance or membership';
    END IF;

    -- Không chấp nhận ownership hoặc grant ngoài ba đối tượng đã duyệt trong DB này.
    IF EXISTS (
        SELECT FROM pg_catalog.pg_shdepend AS dependency
        WHERE refclassid = 'pg_catalog.pg_authid'::regclass AND refobjid = guard_owner
          AND NOT coalesce(dbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
            AND ((classid = 'pg_catalog.pg_namespace'::regclass
                  AND objid = 'public'::regnamespace AND deptype = 'a')
              OR (classid = 'pg_catalog.pg_class'::regclass
                  AND objid = pg_catalog.to_regclass('public.template_versions')
                  AND objsubid > 0 AND deptype = 'a')
              OR (classid = 'pg_catalog.pg_proc'::regclass
                  AND objid = pg_catalog.to_regprocedure('public.enforce_template_published_child_insert()')
                  AND deptype IN ('o', 'a'))), false)
    ) OR pg_catalog.has_schema_privilege(guard_owner, 'public', 'CREATE')
      OR pg_catalog.has_schema_privilege(guard_owner, 'public', 'USAGE WITH GRANT OPTION') THEN
        RAISE EXCEPTION 'Unexpected template guard role privileges';
    END IF;

    -- pg_shdepend cho biết cột có ACL; kiểm từng grant để loại quyền ghi hoặc cấp lại.
    IF EXISTS (
        SELECT FROM pg_catalog.pg_attribute AS attribute
        CROSS JOIN LATERAL pg_catalog.aclexplode(attribute.attacl) AS acl
        WHERE attribute.attrelid = pg_catalog.to_regclass('public.template_versions')
          AND acl.grantee = guard_owner
          AND (attribute.attname NOT IN ('workspace_id', 'template_version_id',
               'publication_transaction_id', 'publication_cluster_id')
               OR acl.privilege_type <> 'SELECT' OR acl.is_grantable)
    ) OR EXISTS (
        SELECT FROM pg_catalog.pg_proc AS routine
        CROSS JOIN LATERAL pg_catalog.aclexplode(routine.proacl) AS acl
        WHERE routine.oid = pg_catalog.to_regprocedure('public.enforce_template_published_child_insert()')
          AND (routine.proowner <> guard_owner OR acl.grantee <> guard_owner)
    ) THEN
        RAISE EXCEPTION 'Unexpected template guard object ACL';
    END IF;
END $$;
