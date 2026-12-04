/* Oracle cho apply/restore canonical 0038. Không bootstrap hoặc thay đổi quyền trong test. */
SELECT p.proowner='iot_rule_projection_owner'::regrole
    AND p.prosecdef AND p.provolatile='s' AND p.proconfig=ARRAY['search_path=pg_catalog, pg_temp']
    AND NOT pg_catalog.has_schema_privilege(p.proowner,'public','CREATE')
    AND NOT pg_catalog.pg_has_role('iot_runtime',p.proowner,'MEMBER')
    AND pg_catalog.has_function_privilege('iot_runtime',p.oid,'EXECUTE')
    AND NOT pg_catalog.has_function_privilege('iot_runtime',p.oid,'EXECUTE WITH GRANT OPTION')
    AND (SELECT count(*)=2 AND bool_and(a.grantee IN (p.proowner,'iot_runtime'::regrole)
            AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
        FROM pg_catalog.aclexplode(p.proacl) AS a)
    AND NOT pg_catalog.has_any_column_privilege('iot_runtime','public.outbox_events','SELECT')
    AND NOT pg_catalog.has_any_column_privilege('iot_rule_projection_owner','public.rules','SELECT')
    AND NOT pg_catalog.has_any_column_privilege('iot_rule_projection_owner','public.audit_events','SELECT')
    AND NOT pg_catalog.has_any_column_privilege('iot_rule_projection_owner','public.rule_drafts','SELECT')
    AND NOT pg_catalog.has_any_column_privilege('iot_rule_projection_owner','public.rule_versions','SELECT')
    AND (SELECT bool_and(pg_catalog.has_column_privilege('iot_runtime','public.rules',name,'SELECT'))
         FROM unnest(ARRAY['workspace_id','rule_id','owner_user_id']) AS columns(name))
    AND (SELECT array_agg(attname::text ORDER BY attname) FROM pg_catalog.pg_attribute
        WHERE attrelid='public.outbox_events'::regclass AND attnum>0 AND NOT attisdropped
          AND pg_catalog.has_column_privilege(p.proowner,attrelid,attnum,'SELECT'))
        = ARRAY['created_at','event_key','event_type','outbox_event_id','payload','payload_schema_version','workspace_id']
FROM pg_catalog.pg_proc p
WHERE p.oid='public.read_rule_realtime_outbox_v1(uuid,uuid)'::regprocedure;
