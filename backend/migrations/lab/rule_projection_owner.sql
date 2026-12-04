/* Bootstrap lab trước candidate 0038 hoặc restore; chỉ migrator có SET để handoff owner. */
DO $rule_projection_bootstrap$
DECLARE
    owner_role oid;
    migrator oid := 'iot_migrator'::regrole;
BEGIN
    IF current_database() <> 'iot_platform_lab'
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname=current_user AND rolsuper) THEN
        RAISE EXCEPTION 'Rule projection bootstrap requires the platform lab administrator';
    END IF;
    PERFORM pg_catalog.pg_advisory_xact_lock(17001,1);
    owner_role := pg_catalog.to_regrole('iot_rule_projection_owner');
    IF owner_role IS NULL THEN
        CREATE ROLE iot_rule_projection_owner NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
            NOCREATEROLE NOREPLICATION NOBYPASSRLS;
        COMMENT ON ROLE iot_rule_projection_owner IS 'IoT FEAT023 rule invalidation projection owner';
        GRANT iot_rule_projection_owner TO iot_migrator WITH SET TRUE, INHERIT FALSE, ADMIN FALSE;
        owner_role := 'iot_rule_projection_owner'::regrole;
    END IF;
    IF pg_catalog.shobj_description(owner_role,'pg_authid')
            IS DISTINCT FROM 'IoT FEAT023 rule invalidation projection owner'
       OR EXISTS (SELECT FROM pg_catalog.pg_roles WHERE oid=owner_role
                  AND (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole
                       OR rolreplication OR rolbypassrls))
       OR EXISTS (SELECT FROM pg_catalog.pg_db_role_setting WHERE setrole=owner_role)
       OR (SELECT count(*) FROM pg_catalog.pg_auth_members WHERE roleid=owner_role) <> 1
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE roleid=owner_role AND member=migrator
                      AND set_option AND NOT inherit_option AND NOT admin_option)
       OR EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member=owner_role)
       OR pg_catalog.has_schema_privilege(owner_role,'public','CREATE') THEN
        RAISE EXCEPTION 'Unexpected rule projection owner privileges or provenance';
    END IF;
END $rule_projection_bootstrap$;
