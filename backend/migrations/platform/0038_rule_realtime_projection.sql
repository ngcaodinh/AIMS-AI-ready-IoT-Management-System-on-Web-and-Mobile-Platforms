/* Candidate 023 sau 0036 Command và 0037 threshold. Bootstrap role tách riêng trước khi apply. */
DO $rule_projection_owner$
DECLARE
    projection_owner oid := pg_catalog.to_regrole('iot_rule_projection_owner');
BEGIN
    IF current_user <> 'iot_migrator' OR projection_owner IS NULL
       OR EXISTS (SELECT FROM pg_catalog.pg_roles WHERE oid=projection_owner
                  AND (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole
                       OR rolreplication OR rolbypassrls))
       OR EXISTS (SELECT FROM pg_catalog.pg_db_role_setting WHERE setrole=projection_owner)
       OR (SELECT count(*) FROM pg_catalog.pg_auth_members WHERE roleid=projection_owner) <> 1
       OR NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE roleid=projection_owner
                      AND member='iot_migrator'::regrole AND set_option AND NOT inherit_option AND NOT admin_option)
       OR EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member=projection_owner)
       OR pg_catalog.pg_has_role('iot_runtime',projection_owner,'MEMBER')
       OR pg_catalog.has_schema_privilege(projection_owner,'public','CREATE') THEN
        RAISE EXCEPTION 'Rule projection owner is missing or has unexpected authority';
    END IF;
END $rule_projection_owner$;

GRANT USAGE ON SCHEMA public TO iot_rule_projection_owner;
GRANT SELECT (workspace_id,outbox_event_id,event_type,payload_schema_version,event_key,payload,created_at)
    ON public.outbox_events TO iot_rule_projection_owner;

CREATE FUNCTION public.read_rule_realtime_outbox_v1(target_workspace uuid, target_event uuid)
RETURNS TABLE(event_id uuid, rule_id uuid, revision bigint, occurred_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH candidate AS (
        SELECT e.workspace_id,e.outbox_event_id,e.event_key,e.payload,e.created_at,
            CASE WHEN (e.payload->>'resourceId') ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                        THEN (e.payload->>'resourceId')::uuid END AS rule_id,
            CASE WHEN (e.payload->>'revision') ~ '^[1-9][0-9]{0,15}$' THEN (e.payload->>'revision')::bigint END AS revision,
            CASE WHEN (e.payload->>'correlationId') ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                 THEN (e.payload->>'correlationId')::uuid END AS correlation
        FROM public.outbox_events e
        WHERE e.workspace_id=target_workspace AND e.outbox_event_id=target_event
          AND e.event_type='config.updated' AND e.payload_schema_version=1
    )
    SELECT outbox_event_id, rule_id, revision, created_at FROM candidate
    WHERE rule_id <> '00000000-0000-0000-0000-000000000000'
      AND correlation <> '00000000-0000-0000-0000-000000000000'
      AND revision BETWEEN 1 AND 9007199254740991
      AND event_key='rule:' || rule_id::text || ':' || revision::text
      AND payload=jsonb_build_object('eventId',outbox_event_id,'type','config.updated','workspaceId',workspace_id,
        'resourceId',rule_id,'revision',revision,
        'occurredAt',to_char(created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED'),'correlationId',correlation)
$$;

-- Cấp CREATE chỉ trong transaction đổi owner như 0026, không giữ quyền sau migration.
REVOKE ALL ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) TO iot_runtime;
GRANT CREATE ON SCHEMA public TO iot_rule_projection_owner;
ALTER FUNCTION public.read_rule_realtime_outbox_v1(uuid,uuid) OWNER TO iot_rule_projection_owner;
REVOKE CREATE ON SCHEMA public FROM iot_rule_projection_owner;

GRANT SELECT (workspace_id,rule_id,owner_user_id) ON public.rules TO iot_runtime;

DO $rule_projection_acl$
DECLARE
    owner_role oid := 'iot_rule_projection_owner'::regrole;
    runtime_role oid := 'iot_runtime'::regrole;
BEGIN
    IF pg_catalog.has_schema_privilege(owner_role,'public','CREATE')
       OR pg_catalog.has_schema_privilege(owner_role,'public','USAGE WITH GRANT OPTION')
       OR NOT EXISTS (
           SELECT FROM pg_catalog.pg_proc p
           CROSS JOIN LATERAL pg_catalog.aclexplode(p.proacl) a
           WHERE p.oid='public.read_rule_realtime_outbox_v1(uuid,uuid)'::regprocedure
             AND p.proowner=owner_role AND p.prosecdef AND p.provolatile='s'
             AND p.proconfig=ARRAY['search_path=pg_catalog, pg_temp']
           GROUP BY p.oid
           HAVING count(*)=2 AND bool_and(a.grantee IN (owner_role,runtime_role)
               AND a.grantor=owner_role AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
       ) OR (
           SELECT array_agg(attname::text ORDER BY attname) FROM pg_catalog.pg_attribute
           WHERE attrelid='public.outbox_events'::regclass AND attnum>0 AND NOT attisdropped
             AND pg_catalog.has_column_privilege(owner_role,attrelid,attnum,'SELECT')
       ) IS DISTINCT FROM ARRAY['created_at','event_key','event_type','outbox_event_id',
                                'payload','payload_schema_version','workspace_id']
       OR EXISTS (
           SELECT FROM pg_catalog.pg_attribute
           WHERE attrelid='public.outbox_events'::regclass AND attnum>0 AND NOT attisdropped
             AND (pg_catalog.has_column_privilege(runtime_role,attrelid,attnum,'SELECT')
                  OR pg_catalog.has_column_privilege(owner_role,attrelid,attnum,
                       'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION'))
       ) THEN
        RAISE EXCEPTION 'Rule projection privileges do not match the allowlist';
    END IF;
END $rule_projection_acl$;
