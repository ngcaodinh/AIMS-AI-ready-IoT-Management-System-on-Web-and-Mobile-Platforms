/* Candidate 030-B v2 chưa đánh số. Dùng riêng, giữ 0031 và 023 reader v1 strict. */
/* Chiếu occurrence publication v2 đã validate thành hình dạng refetch owner-only của RULE.
 * Input: target_workspace/target_event từ pipeline; query không tự cấp quyền subscribe/send.
 * Output: metadata đích dùng để reauthorize trước khi gửi, không trả payload/correlation.
 */
CREATE FUNCTION public.read_rule_publication_outbox_fixture_v2(target_workspace uuid,target_event uuid)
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
REVOKE ALL ON FUNCTION public.read_rule_publication_outbox_fixture_v2(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_rule_publication_outbox_fixture_v2(uuid,uuid) TO iot_runtime;
REVOKE SELECT ON public.outbox_events FROM iot_runtime;

/* Gửi notice chỉ có UUID qua kênh riêng và cùng commit; consumer vẫn phải đọc typed projection. */
CREATE FUNCTION public.notify_rule_publication_fixture_v2() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM pg_notify('iot_rule_publication_outbox_v2',NEW.outbox_event_id::text);
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.notify_rule_publication_fixture_v2() FROM PUBLIC;
CREATE TRIGGER notify_rule_publication_fixture_v2 AFTER INSERT ON public.outbox_events
FOR EACH ROW WHEN (NEW.workspace_id IS NOT NULL AND NEW.event_type='config.updated'
    AND NEW.payload_schema_version=2 AND NEW.payload->'data'->>'resourceType'='RULE'
    AND NEW.payload->'data'->>'operation'='PUBLISHED')
EXECUTE FUNCTION public.notify_rule_publication_fixture_v2();
