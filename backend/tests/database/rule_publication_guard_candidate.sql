/* Forward candidate Rule-only. Giữ name lịch sử NULL; ALTER TABLE cần ACCESS EXCLUSIVE ngắn. */
BEGIN;
DO $owner$
DECLARE owner_id oid:=pg_catalog.to_regrole('iot_rule_publication_guard_owner');
BEGIN
    IF current_user<>'iot_migrator' OR owner_id IS NULL
       OR EXISTS (SELECT FROM pg_catalog.pg_roles WHERE oid=owner_id AND
          (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls))
       OR (SELECT count(*) FROM pg_catalog.pg_auth_members WHERE roleid=owner_id)<>1
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE roleid=owner_id AND member='iot_migrator'::regrole
                      AND set_option AND NOT inherit_option AND NOT admin_option)
       OR EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member=owner_id)
       OR pg_catalog.has_schema_privilege(owner_id,'public','CREATE')
       OR NOT pg_catalog.has_function_privilege(owner_id,'pg_catalog.pg_control_system()','EXECUTE')
    THEN RAISE EXCEPTION 'Rule publication guard owner not provisioned'; END IF;
END $owner$;

ALTER TABLE public.rule_versions ADD COLUMN name_snapshot text;
GRANT USAGE ON SCHEMA public TO iot_rule_publication_guard_owner;
GRANT SELECT (workspace_id,rule_version_id,publication_transaction_id,publication_cluster_id)
    ON public.rule_versions TO iot_rule_publication_guard_owner;

/* Gán XID/cluster thật cho parent mới và yêu cầu name snapshot của draft đã khóa. */
CREATE FUNCTION public.stamp_rule_publication_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.name_snapshot IS NULL OR NEW.name_snapshot<>btrim(NEW.name_snapshot)
       OR NOT (NEW.name_snapshot IS NFC NORMALIZED)
       OR char_length(NEW.name_snapshot) NOT BETWEEN 1 AND 100
    THEN RAISE EXCEPTION 'Rule version name snapshot required' USING ERRCODE='23514',
        CONSTRAINT='ck_rule_publication_name_snapshot'; END IF;
    NEW.publication_transaction_id:=pg_catalog.pg_current_xact_id();
    SELECT system_identifier INTO NEW.publication_cluster_id FROM pg_catalog.pg_control_system();
    RETURN NEW;
END $$;

/* Chỉ mở hai Rule child cho đúng parent cùng tenant, XID hiện hành và cluster thật. */
CREATE FUNCTION public.seal_rule_publication_child_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM public.rule_versions p
        WHERE (p.workspace_id,p.rule_version_id)=(NEW.workspace_id,NEW.rule_version_id)
          AND p.publication_transaction_id=pg_catalog.pg_current_xact_id()
          AND p.publication_cluster_id=(SELECT system_identifier FROM pg_catalog.pg_control_system()))
    THEN RAISE EXCEPTION 'Published content cannot be extended' USING ERRCODE='23514',
        CONSTRAINT='ck_published_child_sealed'; END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.stamp_rule_publication_guard(), public.seal_rule_publication_child_guard()
    FROM PUBLIC,iot_runtime;

-- Trigger immutable hiện hành của rule_versions giữ UPDATE/DELETE; đổi đúng insert provenance.
DROP TRIGGER tr_publication_origin ON public.rule_versions;
CREATE TRIGGER tr_publication_origin BEFORE INSERT ON public.rule_versions
    FOR EACH ROW EXECUTE FUNCTION public.stamp_rule_publication_guard();
DROP TRIGGER tr_published_child ON public.rule_version_actions;
CREATE TRIGGER tr_published_child BEFORE INSERT ON public.rule_version_actions
    FOR EACH ROW EXECUTE FUNCTION public.seal_rule_publication_child_guard();
DROP TRIGGER tr_published_child ON public.rule_version_references;
CREATE TRIGGER tr_published_child BEFORE INSERT ON public.rule_version_references
    FOR EACH ROW EXECUTE FUNCTION public.seal_rule_publication_child_guard();

-- CREATE chỉ tồn tại trong transaction chuyển owner, giống protocol 0026.
GRANT CREATE ON SCHEMA public TO iot_rule_publication_guard_owner;
ALTER FUNCTION public.stamp_rule_publication_guard() OWNER TO iot_rule_publication_guard_owner;
ALTER FUNCTION public.seal_rule_publication_child_guard() OWNER TO iot_rule_publication_guard_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_publication_guard_owner;
COMMIT;
