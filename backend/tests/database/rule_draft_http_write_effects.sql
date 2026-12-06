/* Oracle so audit/outbox theo correlation, metadata v1 và projection Dashboard cũ. */
SELECT count(*)=5 AND count(*) FILTER (WHERE a.event_type='RULE_DRAFT_CREATED')=3
  AND count(*) FILTER (WHERE a.event_type='RULE_DRAFT_CHANGED')=2
  AND bool_and(a.workspace_id=o.workspace_id AND a.resource_type='RULE' AND a.outcome='SUCCESS'
       AND a.reason_code=a.event_type AND a.actor_user_id='00000000-0000-0000-0000-000000000003'
       AND a.session_id='00000000-0000-0000-0000-000000000411'
       AND a.occurred_at=o.created_at AND o.payload_schema_version=1
       AND o.payload->'data'='{"resourceType":"RULE","changeKind":"UPDATED"}'
       AND a.redacted_diff=jsonb_build_object(
           'schema_version',1,'phase','MUTATION','result','COMMITTED','actor_type','USER',
           'http_projection_version',1,'entry_point',CASE a.event_type WHEN 'RULE_DRAFT_CREATED'
                THEN 'POST /api/v1/rules' ELSE 'PATCH /api/v1/rules/{id}/draft' END,
           'revision_before',CASE r.revision WHEN 1 THEN NULL WHEN 10 THEN 9 ELSE 10 END,
           'revision_after',r.revision,
           'draft_revision_before',CASE r.revision WHEN 1 THEN NULL WHEN 10 THEN 4 ELSE 5 END,
           'draft_revision_after',CASE r.revision WHEN 1 THEN 1 WHEN 10 THEN 5 ELSE 6 END,
           'noOp',r.revision=10,'diff', CASE r.revision WHEN 1 THEN '["name","trigger","conditions","actions","policy"]'::jsonb
                WHEN 10 THEN '[]'::jsonb ELSE '["name"]'::jsonb END)
       AND o.event_key='rule:'||a.resource_id||':'||r.revision
       AND (o.payload->>'occurredAt')::timestamptz=o.created_at
       AND NOT EXISTS(SELECT FROM public.read_realtime_outbox_v1(o.workspace_id,o.outbox_event_id)))
FROM audit_events a JOIN outbox_events o ON o.payload->>'correlationId'=a.correlation_id::text
CROSS JOIN LATERAL (SELECT (o.payload->>'revision')::bigint AS revision) r
WHERE a.event_type IN ('RULE_DRAFT_CREATED','RULE_DRAFT_CHANGED') AND o.event_type='config.updated';
