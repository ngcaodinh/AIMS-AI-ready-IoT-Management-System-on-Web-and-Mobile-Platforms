/* Niêm phong RuleVersion và chiếu publication v2. ALTER giữ khóa ACCESS EXCLUSIVE ngắn,
 * giữ tên snapshot NULL cho version cũ và không đổi active pointer hoặc execution.
 */
DO $rule_publication_owner$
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
END $rule_publication_owner$;

ALTER TABLE public.rule_versions ADD COLUMN name_snapshot text;
COMMENT ON COLUMN public.rule_versions.name_snapshot IS
    'Tên bất biến từ draft đã pin khi publish; NULL nếu phiên bản lịch sử thiếu provenance.';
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

/* Chiếu occurrence publication v2 đã validate thành hình dạng refetch owner-only của RULE.
 * Input: target_workspace/target_event từ pipeline; query không tự cấp quyền subscribe/send.
 * Output: metadata đích dùng để reauthorize trước khi gửi, không trả payload/correlation.
 */
CREATE FUNCTION public.read_rule_publication_outbox_v2(target_workspace uuid,target_event uuid)
RETURNS TABLE(event_id uuid,rule_id uuid,revision bigint,occurred_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH candidate AS (
        SELECT e.workspace_id,e.outbox_event_id,e.event_key,e.payload,e.created_at,
            CASE WHEN e.payload->>'resourceId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->>'resourceId')::uuid END AS rule_id,
            CASE WHEN e.payload->>'revision' ~ '^[1-9][0-9]{0,15}$'
                 THEN (e.payload->>'revision')::bigint END AS revision,
            CASE WHEN e.payload->>'correlationId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->>'correlationId')::uuid END AS correlation,
            CASE WHEN e.payload->'data'->>'publishedVersionId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->'data'->>'publishedVersionId')::uuid END AS published,
            CASE WHEN e.payload->'data'->>'activeVersionId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->'data'->>'activeVersionId')::uuid END AS active,
            e.payload->'data'->>'status' AS status
        FROM public.outbox_events e
        WHERE e.workspace_id=target_workspace AND e.outbox_event_id=target_event
          AND e.event_type='config.updated' AND e.payload_schema_version=2
    )
    SELECT outbox_event_id,rule_id,revision,created_at FROM candidate
    WHERE rule_id<>'00000000-0000-0000-0000-000000000000'
      AND correlation<>'00000000-0000-0000-0000-000000000000'
      AND published<>'00000000-0000-0000-0000-000000000000'
      AND revision BETWEEN 1 AND 9007199254740991
      AND ((status='ENABLED' AND active<>'00000000-0000-0000-0000-000000000000')
        OR (status IN ('DISABLED','ERROR_DISABLED') AND active IS NULL))
      AND event_key='rule:'||rule_id::text||':'||revision::text
      AND payload=jsonb_build_object('eventId',outbox_event_id,'type','config.updated','workspaceId',workspace_id,
          'resourceId',rule_id,'revision',revision,'correlationId',correlation,
          'occurredAt',to_char(created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED','operation','PUBLISHED',
              'status',status,'publishedVersionId',published,'activeVersionId',active))
$$;
REVOKE ALL ON FUNCTION public.read_rule_publication_outbox_v2(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_rule_publication_outbox_v2(uuid,uuid) TO iot_runtime;

/* Gửi notice chỉ có UUID qua kênh riêng và cùng commit; consumer vẫn phải đọc typed projection. */
CREATE FUNCTION public.notify_rule_publication_v2() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM pg_notify('iot_rule_publication_outbox_v2',NEW.outbox_event_id::text);
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.notify_rule_publication_v2() FROM PUBLIC;
CREATE TRIGGER notify_rule_publication_v2 AFTER INSERT ON public.outbox_events
FOR EACH ROW WHEN (NEW.workspace_id IS NOT NULL AND NEW.event_type='config.updated'
    AND NEW.payload_schema_version=2 AND NEW.payload->'data'->>'resourceType'='RULE'
    AND NEW.payload->'data'->>'operation'='PUBLISHED')
EXECUTE FUNCTION public.notify_rule_publication_v2();

/* D?ng owner read-only c?a draft feed; runtime ch? g?i projection, kh?ng ??c outbox th?. */
GRANT CREATE ON SCHEMA public TO iot_rule_projection_owner;
ALTER FUNCTION public.read_rule_publication_outbox_v2(uuid,uuid) OWNER TO iot_rule_projection_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_projection_owner;

/* Kiểm quyền hiệu lực cả khi quyền cột hay EXECUTE bị cấp gián tiếp qua PUBLIC. */
DO $rule_publication_acl$
DECLARE
    guard oid := 'iot_rule_publication_guard_owner'::regrole;
    reader oid := 'iot_rule_projection_owner'::regrole;
    runtime oid := 'iot_runtime'::regrole;
BEGIN
    IF pg_catalog.has_schema_privilege(guard,'public','CREATE')
       OR pg_catalog.has_schema_privilege(reader,'public','CREATE')
       OR pg_catalog.pg_has_role(runtime,guard,'MEMBER')
       OR (SELECT array_agg(attname::text ORDER BY attname) FROM pg_catalog.pg_attribute
           WHERE attrelid='public.rule_versions'::regclass AND attnum>0 AND NOT attisdropped
             AND pg_catalog.has_column_privilege(guard,attrelid,attnum,'SELECT'))
          IS DISTINCT FROM ARRAY['publication_cluster_id','publication_transaction_id','rule_version_id','workspace_id']
       OR pg_catalog.has_any_column_privilege(guard,'public.rule_versions','INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
       OR pg_catalog.has_table_privilege(guard,'public.rule_versions','DELETE,TRUNCATE,TRIGGER')
       OR EXISTS (SELECT FROM pg_catalog.pg_proc p
           WHERE p.oid IN ('public.stamp_rule_publication_guard()'::regprocedure,
                           'public.seal_rule_publication_child_guard()'::regprocedure)
             AND (p.proowner<>guard OR NOT p.prosecdef OR
                  p.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp'] OR
                  pg_catalog.has_function_privilege(runtime,p.oid,'EXECUTE')))
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_proc p
           WHERE p.oid='public.read_rule_publication_outbox_v2(uuid,uuid)'::regprocedure
             AND p.proowner=reader AND p.prosecdef AND p.provolatile='s'
             AND p.proconfig=ARRAY['search_path=pg_catalog, pg_temp']
             AND pg_catalog.has_function_privilege(runtime,p.oid,'EXECUTE')
             AND NOT pg_catalog.has_function_privilege(runtime,p.oid,'EXECUTE WITH GRANT OPTION'))
    THEN RAISE EXCEPTION 'Rule publication privileges do not match the allowlist'; END IF;
END $rule_publication_acl$;
