/* Rebind đúng hai owner sau pg_dump --no-owner. Không sửa ACL của pg_catalog. */
BEGIN;
GRANT CREATE ON SCHEMA public TO iot_rule_publication_guard_owner;
ALTER FUNCTION public.stamp_rule_publication_guard() OWNER TO iot_rule_publication_guard_owner;
ALTER FUNCTION public.seal_rule_publication_child_guard() OWNER TO iot_rule_publication_guard_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_publication_guard_owner;
COMMIT;
