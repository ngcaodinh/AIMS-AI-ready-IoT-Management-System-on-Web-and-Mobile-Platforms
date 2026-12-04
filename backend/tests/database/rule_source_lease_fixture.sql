/* Candidate 025/027 chưa đánh số. Reuse outbox_consumptions; không tạo producer hoặc ACK. */
CREATE TABLE public.rule_source_worker_scope_fixture (
    worker_role name NOT NULL,
    workspace_id uuid NOT NULL REFERENCES public.workspaces,
    source_kind text NOT NULL CHECK(source_kind IN ('THRESHOLD','CONNECTIVITY')),
    PRIMARY KEY(worker_role,workspace_id,source_kind)
);
REVOKE ALL ON public.rule_source_worker_scope_fixture FROM PUBLIC,iot_runtime;

/* Thứ tự source đến từ ledger của từng loại; event key nối immutable identity đúng tenant. */
CREATE VIEW public.rule_source_order_fixture AS
SELECT e.workspace_id,v.device_id,e.outbox_event_id,'THRESHOLD'::text AS source_kind,
    v.received_at AS first_at,v.envelope_id AS first_id,NULL::bigint AS presence_version,
    (e.payload->>'eventId'=e.outbox_event_id::text AND e.payload->>'deviceId'=v.device_id::text
       AND e.payload->>'envelopeId'=v.envelope_id::text
       AND (SELECT count(*) FROM public.rule_threshold_point_provenance p
          WHERE (p.workspace_id,p.device_id,p.envelope_id)=(v.workspace_id,v.device_id,v.envelope_id)
            AND p.schema_version=1)=v.point_count) AS claimable
FROM public.outbox_events e JOIN public.telemetry_envelopes v
    ON e.workspace_id=v.workspace_id AND e.event_key='telemetry.stored:'||v.envelope_id::text
WHERE e.event_type='telemetry.stored' AND e.payload_schema_version=1
UNION ALL
SELECT e.workspace_id,v.device_id,e.outbox_event_id,'CONNECTIVITY'::text,
    NULL::timestamptz,NULL::uuid,v.transition_sequence,
    e.payload->'deviceId'=to_jsonb(v.device_id)
       AND e.payload->'transitionId'=to_jsonb(v.transition_id)
       AND e.payload->'presenceVersion'=to_jsonb(v.transition_sequence)
       AND e.payload->'workspaceId'=to_jsonb(v.workspace_id)
FROM public.outbox_events e JOIN public.connectivity_transitions v
    ON e.workspace_id=v.workspace_id AND e.event_key='device.presence.changed:'||v.transition_id::text
WHERE e.event_type='device.presence.changed' AND e.payload_schema_version=1;
REVOKE ALL ON public.rule_source_order_fixture FROM PUBLIC,iot_runtime;

/* Claim đúng head của một device/source. Lock head trước khi xét lease clock; không skip sang successor.
 * Input: tenant/device/source do worker chọn; session_user phải có scope fixture tương ứng.
 * Output: event UUID và generation đã tăng, hoặc không có hàng cho head không đủ điều kiện.
 * Side effects: chỉ đổi lease của một consumption; consumer id lấy từ allowlist của routine.
 */
CREATE FUNCTION public.claim_rule_source_fixture_v1(w uuid,d uuid,k text,seconds integer)
RETURNS TABLE(event_id uuid,lease_generation bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE c text; head record; now_at timestamptz;
BEGIN
    c := CASE k WHEN 'THRESHOLD' THEN 'RULE_THRESHOLD_SOURCE_FIXTURE'
                WHEN 'CONNECTIVITY' THEN 'RULE_CONNECTIVITY_SOURCE_FIXTURE' END;
    IF c IS NULL OR seconds IS NULL OR seconds NOT BETWEEN 1 AND 300 THEN RETURN; END IF;
    PERFORM 1 FROM public.rule_source_worker_scope_fixture
        WHERE worker_role=session_user AND workspace_id=w AND source_kind=k FOR SHARE;
    IF NOT FOUND THEN RETURN; END IF;
    -- Head chưa giải được scope/ledger phải được xử lý độc lập trước khi worker được phép tiến.
    IF EXISTS(SELECT FROM public.outbox_consumptions q JOIN public.outbox_events e USING(outbox_event_id)
        LEFT JOIN public.rule_source_order_fixture s ON s.outbox_event_id=e.outbox_event_id AND s.source_kind=k
        WHERE q.consumer_code=c AND e.workspace_id=w AND q.state<>'COMPLETED'
          AND s.outbox_event_id IS NULL) THEN RETURN; END IF;

    WITH first_unresolved AS MATERIALIZED (
        SELECT s.outbox_event_id,s.claimable FROM public.rule_source_order_fixture s
        JOIN public.outbox_consumptions q ON q.outbox_event_id=s.outbox_event_id AND q.consumer_code=c
        WHERE s.workspace_id=w AND s.device_id=d AND s.source_kind=k
          AND q.state<>'COMPLETED'
        ORDER BY s.first_at,s.first_id,s.presence_version,s.outbox_event_id LIMIT 1
    )
    SELECT q.*,f.claimable INTO head FROM first_unresolved f
    JOIN public.outbox_consumptions q ON q.outbox_event_id=f.outbox_event_id AND q.consumer_code=c
    FOR UPDATE OF q SKIP LOCKED;
    IF NOT FOUND OR head.claimable IS DISTINCT FROM true THEN RETURN; END IF;
    now_at := clock_timestamp();
    IF head.available_at>now_at OR (head.state IN ('PENDING','RETRY_WAIT')
         OR (head.state='PROCESSING' AND head.lease_until<=now_at)) IS NOT TRUE THEN RETURN; END IF;
    RETURN QUERY UPDATE public.outbox_consumptions q
       SET state='PROCESSING',lease_generation=q.lease_generation+1,
           lease_until=now_at+make_interval(secs=>seconds),attempt_count=q.attempt_count+1
       WHERE q.outbox_event_id=head.outbox_event_id AND q.consumer_code=c
       RETURNING q.outbox_event_id,q.lease_generation;
END $$;
REVOKE ALL ON FUNCTION public.claim_rule_source_fixture_v1(uuid,uuid,text,integer) FROM PUBLIC;

/* Kiểm một lease sau lock và sau authority để caller stage decision cùng UoW về sau.
 * Input: tuple worker nhận lúc claim; không được dùng như quyền của owner.
 * Output: false cho stale, thiếu source hoặc đã hết hạn; không có ACK hoặc sửa lease.
 */
CREATE FUNCTION public.lock_rule_source_lease_fixture_v1(w uuid,d uuid,k text,e uuid,g bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE c text; head public.outbox_consumptions; current_head uuid;
BEGIN
    c := CASE k WHEN 'THRESHOLD' THEN 'RULE_THRESHOLD_SOURCE_FIXTURE'
                WHEN 'CONNECTIVITY' THEN 'RULE_CONNECTIVITY_SOURCE_FIXTURE' END;
    IF c IS NULL OR g IS NULL OR g<=0 THEN RETURN false; END IF;
    PERFORM 1 FROM public.rule_source_worker_scope_fixture
        WHERE worker_role=session_user AND workspace_id=w AND source_kind=k FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT q.* INTO head FROM public.outbox_consumptions q JOIN public.rule_source_order_fixture s USING(outbox_event_id)
    WHERE q.outbox_event_id=e AND q.consumer_code=c AND s.workspace_id=w AND s.device_id=d
      AND s.source_kind=k AND s.claimable FOR UPDATE OF q;
    IF NOT FOUND THEN RETURN false; END IF;
    -- Sau khóa, phát hiện predecessor commit sau claim; không quyết định từ lease đã lỗi thứ tự.
    SELECT s.outbox_event_id INTO current_head FROM public.rule_source_order_fixture s
    JOIN public.outbox_consumptions q ON q.outbox_event_id=s.outbox_event_id AND q.consumer_code=c
    WHERE s.workspace_id=w AND s.device_id=d AND s.source_kind=k AND q.state<>'COMPLETED'
    ORDER BY s.first_at,s.first_id,s.presence_version,s.outbox_event_id LIMIT 1;
    RETURN current_head IS NOT DISTINCT FROM e AND head.state='PROCESSING'
        AND head.lease_generation=g AND (head.lease_until>clock_timestamp()) IS TRUE;
END $$;
REVOKE ALL ON FUNCTION public.lock_rule_source_lease_fixture_v1(uuid,uuid,text,uuid,bigint) FROM PUBLIC;
