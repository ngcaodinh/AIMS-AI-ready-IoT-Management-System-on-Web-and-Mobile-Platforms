/* Bootstrap candidate chỉ trong cluster lab để chuyển ownership hai trigger Rule. */
DO $bootstrap$
BEGIN
    IF current_database()<>'iot_platform_lab' OR NOT EXISTS(
        SELECT FROM pg_catalog.pg_roles WHERE rolname=current_user AND rolsuper
    ) THEN RAISE EXCEPTION 'Rule publication guard requires owned lab administrator'; END IF;
    CREATE ROLE iot_rule_publication_guard_owner NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
        NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    GRANT iot_rule_publication_guard_owner TO iot_migrator WITH SET TRUE, INHERIT FALSE, ADMIN FALSE;
    GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO iot_rule_publication_guard_owner;
END $bootstrap$;
