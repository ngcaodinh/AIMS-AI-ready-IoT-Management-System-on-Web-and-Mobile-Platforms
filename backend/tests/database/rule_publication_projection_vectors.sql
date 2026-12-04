/* Kiểm projection với occurrence thật và biến thể lỗi trong transaction rollback. */
BEGIN;
SELECT e.outbox_event_id AS pub_event,p.rule_id AS pub_rule,e.workspace_id AS pub_workspace,
    p.revision AS pub_revision,p.occurred_at AS pub_at
FROM public.outbox_events e CROSS JOIN LATERAL public.read_rule_publication_outbox_fixture_v2(e.workspace_id,e.outbox_event_id) p
WHERE p.rule_id='00000000-0000-0000-0000-000000000701' \gset
SELECT outbox_event_id AS draft_event FROM public.outbox_events
WHERE event_type='config.updated' AND payload_schema_version=1 AND payload->'data'->>'resourceType'='RULE' LIMIT 1
\gset
WITH variants AS (
    SELECT source.*,m.event_id,m.revision,m.kind,m.edits FROM public.outbox_events source
    CROSS JOIN (VALUES
        ('00000000-0000-4000-8000-000000000091'::uuid,300,'WRONG_KEY','{}'::jsonb),
        ('00000000-0000-4000-8000-000000000092'::uuid,301,'PRIVATE_EXTRA','{"draft":{}}'::jsonb),
        ('00000000-0000-4000-8000-000000000093'::uuid,302,'NIL_POINTER','{"publishedVersionId":"00000000-0000-0000-0000-000000000000"}'::jsonb),
        ('00000000-0000-4000-8000-000000000094'::uuid,303,'DASHBOARD_COLLISION','{"resourceType":"DASHBOARD"}'::jsonb),
        ('00000000-0000-4000-8000-000000000095'::uuid,304,'MISSING_NULL','{"status":"DISABLED"}'::jsonb)
    ) m(event_id,revision,kind,edits) WHERE source.outbox_event_id=:'pub_event'
)
INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
SELECT event_id,workspace_id,CASE WHEN kind='WRONG_KEY' THEN 'fixture:wrong' ELSE 'rule:'||:'pub_rule'||':'||revision END,
    'config.updated',2,payload||jsonb_build_object('eventId',event_id,'revision',revision,'data',
        CASE WHEN kind='MISSING_NULL' THEN (payload->'data')-'activeVersionId' ELSE payload->'data' END||edits),created_at
FROM variants;

SET LOCAL ROLE iot_runtime;
SELECT CASE WHEN (SELECT count(*)=1 AND bool_and(to_jsonb(p)=jsonb_build_object(
        'event_id',:'pub_event'::uuid,'rule_id',:'pub_rule'::uuid,
        'revision',:'pub_revision'::bigint,'occurred_at',:'pub_at'::timestamptz))
      FROM public.read_rule_publication_outbox_fixture_v2(:'pub_workspace',:'pub_event') p)
    THEN 'PASS:publication_projection_exact_metadata' ELSE 'FAIL:publication_projection_exact_metadata' END;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.read_rule_publication_outbox_fixture_v2(
    '00000000-0000-0000-0000-000000000102',:'pub_event'))
    AND NOT has_any_column_privilege(current_user,'public.outbox_events','SELECT')
    THEN 'PASS:publication_projection_scope_no_raw_acl' ELSE 'FAIL:publication_projection_scope_no_raw_acl' END;
SELECT CASE WHEN NOT EXISTS(SELECT FROM (
    VALUES ('00000000-0000-4000-8000-000000000091'::uuid),('00000000-0000-4000-8000-000000000092'::uuid),
        ('00000000-0000-4000-8000-000000000093'::uuid),('00000000-0000-4000-8000-000000000094'::uuid),
        ('00000000-0000-4000-8000-000000000095'::uuid)
    ) bad(event_id) CROSS JOIN LATERAL public.read_rule_publication_outbox_fixture_v2(:'pub_workspace',bad.event_id))
    THEN 'PASS:publication_projection_rejects_malformed_and_collision' ELSE 'FAIL:publication_projection_rejects_malformed_and_collision' END;
SELECT CASE WHEN NOT EXISTS(SELECT FROM public.read_rule_realtime_outbox_v1(:'pub_workspace',:'pub_event'))
    AND NOT EXISTS(SELECT FROM public.read_realtime_outbox_v1(:'pub_workspace',:'pub_event'))
    AND NOT EXISTS(SELECT FROM public.read_rule_publication_outbox_fixture_v2(:'pub_workspace',:'draft_event'))
    AND EXISTS(SELECT FROM public.read_rule_realtime_outbox_v1(:'pub_workspace',:'draft_event'))
    THEN 'PASS:publication_projection_version_isolation' ELSE 'FAIL:publication_projection_version_isolation' END;
ROLLBACK;
