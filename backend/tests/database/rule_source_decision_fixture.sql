/* Overlay local cho fanout/settle 025–027, chưa đăng ký migration hay grant production. */
CREATE TABLE public.rule_source_fanout_fixture (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    source_kind text NOT NULL CHECK(source_kind IN ('THRESHOLD','CONNECTIVITY')),
    event_id uuid NOT NULL REFERENCES public.outbox_events,
    frozen_at timestamptz NOT NULL,
    PRIMARY KEY(workspace_id,event_id),
    FOREIGN KEY(workspace_id,device_id) REFERENCES public.devices(workspace_id,device_id)
);

CREATE TABLE public.rule_source_target_fixture (
    workspace_id uuid NOT NULL,
    event_id uuid NOT NULL,
    rule_id uuid NOT NULL,
    version_id uuid NOT NULL,
    generation bigint NOT NULL CHECK(generation>0),
    trigger_key text NOT NULL,
    point_index integer,
    threshold_disposition text CHECK(threshold_disposition IN ('CONSUMED','FIRED')),
    connectivity_skip text CHECK(connectivity_skip IN ('SKIPPED_STALE_TRIGGER','SKIPPED_STATE_STALE')),
    PRIMARY KEY(workspace_id,event_id,version_id,trigger_key),
    FOREIGN KEY(workspace_id,event_id) REFERENCES public.rule_source_fanout_fixture(workspace_id,event_id),
    FOREIGN KEY(workspace_id,rule_id,version_id) REFERENCES public.rule_versions(workspace_id,rule_id,rule_version_id)
);
ALTER TABLE public.rule_trigger_states ADD COLUMN source_generation bigint CHECK(source_generation>0);

CREATE TABLE public.rule_source_frontier_fixture (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    source_kind text NOT NULL CHECK(source_kind IN ('THRESHOLD','CONNECTIVITY')),
    last_received_at timestamptz,
    last_envelope_id uuid,
    last_presence_version bigint,
    PRIMARY KEY(workspace_id,device_id,source_kind),
    FOREIGN KEY(workspace_id,device_id) REFERENCES public.devices(workspace_id,device_id),
    CHECK ((source_kind='THRESHOLD' AND last_received_at IS NOT NULL AND last_envelope_id IS NOT NULL
             AND last_presence_version IS NULL)
        OR (source_kind='CONNECTIVITY' AND last_received_at IS NULL AND last_envelope_id IS NULL
             AND last_presence_version IS NOT NULL AND last_presence_version>0))
);
REVOKE ALL ON public.rule_source_fanout_fixture,public.rule_source_target_fixture,
    public.rule_source_frontier_fixture FROM PUBLIC,iot_runtime;

/* Kiểm vị trí source so với frontier đã ACK; event cũ hơn cần đối soát, không tự hoàn tất. */
CREATE FUNCTION public.check_rule_source_frontier_fixture_v1(w uuid,d uuid,k text,e uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT FROM public.rule_source_order_fixture s
        LEFT JOIN public.rule_source_frontier_fixture f
          ON (f.workspace_id,f.device_id,f.source_kind)=(s.workspace_id,s.device_id,s.source_kind)
        WHERE s.workspace_id=w AND s.device_id=d AND s.source_kind=k AND s.outbox_event_id=e
          AND s.claimable AND (f.workspace_id IS NULL
            OR (k='THRESHOLD' AND (s.first_at,s.first_id)>(f.last_received_at,f.last_envelope_id))
            OR (k='CONNECTIVITY' AND s.presence_version>f.last_presence_version)))
$$;
REVOKE ALL ON FUNCTION public.check_rule_source_frontier_fixture_v1(uuid,uuid,text,uuid) FROM PUBLIC;

/* Đóng tập target theo active version và generation trong workspace đang giữ khóa.
 * Input: source scope và lease generation; không nhận target danh sách từ caller.
 * Output: số target hoặc NULL khi source stale, thiếu provenance hoặc nằm sau frontier.
 */
CREATE FUNCTION public.freeze_rule_source_fanout_fixture_v1(w uuid,d uuid,k text,e uuid,g bigint)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM 1 FROM public.workspaces WHERE workspace_id=w AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND OR NOT public.lock_rule_source_lease_fixture_v1(w,d,k,e,g)
       OR NOT public.check_rule_source_frontier_fixture_v1(w,d,k,e) THEN RETURN NULL; END IF;
    -- Kiểm shape v1 trước khi khóa cả fanout rỗng; dữ liệu lỗi không trở thành nguồn đã xử lý.
    IF k='CONNECTIVITY' AND NOT EXISTS (
        SELECT FROM public.rule_source_order_fixture s JOIN public.outbox_events event ON event.outbox_event_id=s.outbox_event_id
        JOIN public.connectivity_transitions t ON (t.workspace_id,t.device_id,t.transition_sequence)
            =(s.workspace_id,s.device_id,s.presence_version)
        WHERE s.workspace_id=w AND s.device_id=d AND s.outbox_event_id=e
          AND (t.from_state,t.to_state) IN (('ONLINE','OFFLINE'),('OFFLINE','ONLINE'),('UNKNOWN','ONLINE'))
          AND event.payload->>'reason' IN ('NORMAL','OTA_MAINTENANCE')
          AND jsonb_typeof(event.payload->'lastSeen')='string'
          AND pg_input_is_valid(event.payload->>'lastSeen','timestamp with time zone')
          AND CASE WHEN pg_input_is_valid(event.payload->>'occurredAt','timestamp with time zone')
                   THEN (event.payload->>'occurredAt')::timestamptz=t.observed_at ELSE false END
          AND (event.payload->'maintenanceJobId'='null'::jsonb
            OR (jsonb_typeof(event.payload->'maintenanceJobId')='string'
                AND event.payload->>'maintenanceJobId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                AND event.payload->>'maintenanceJobId'<>'00000000-0000-0000-0000-000000000000'))
          AND event.payload=jsonb_build_object('workspaceId',w,'deviceId',d,'transitionId',t.transition_id,
            'presenceVersion',t.transition_sequence,'from',t.from_state,'to',t.to_state,'reason',event.payload->'reason',
            'occurredAt',event.payload->'occurredAt','lastSeen',event.payload->'lastSeen',
            'maintenanceJobId',event.payload->'maintenanceJobId')
    ) THEN RETURN NULL; END IF;
    IF k='THRESHOLD' AND NOT EXISTS (
        SELECT FROM public.rule_source_order_fixture s JOIN public.outbox_events event ON event.outbox_event_id=s.outbox_event_id
        JOIN public.telemetry_envelopes v ON (v.workspace_id,v.envelope_id)=(s.workspace_id,s.first_id)
        WHERE s.workspace_id=w AND s.device_id=d AND s.outbox_event_id=e
          AND event.payload=(SELECT jsonb_build_object('eventId',e,'workspaceId',w,'deviceId',d,'envelopeId',v.envelope_id,
            'bootId',v.boot_id,'messageId',v.message_id,'receivedAt',to_char(v.received_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
            'pointIds',jsonb_agg(ids.point_id ORDER BY p.point_index),
            'eligiblePointIds',coalesce(jsonb_agg(ids.point_id ORDER BY p.point_index)
                FILTER(WHERE sidecar.classification='ELIGIBLE'),'[]'::jsonb))
            FROM public.telemetry_points p JOIN public.rule_threshold_point_provenance sidecar USING(workspace_id,device_id,envelope_id,point_index)
            CROSS JOIN LATERAL (SELECT encode(substring(sha256(uuid_send(p.envelope_id)||int4send(p.point_index))
                from 1 for 16),'hex')::uuid AS point_id) ids
            WHERE p.workspace_id=w AND p.envelope_id=v.envelope_id AND p.device_id=d)
    ) THEN RETURN NULL; END IF;

    -- Cùng workspace lock với publish/disable; retry chỉ dùng header đã commit.
    INSERT INTO public.rule_source_fanout_fixture(workspace_id,device_id,source_kind,event_id,frozen_at)
        VALUES(w,d,k,e,clock_timestamp()) ON CONFLICT (workspace_id,event_id) DO NOTHING;
    IF FOUND THEN
        INSERT INTO public.rule_source_target_fixture(workspace_id,event_id,rule_id,version_id,generation,trigger_key,point_index)
        SELECT w,e,r.rule_id,v.rule_version_id,rt.active_generation,
            CASE k WHEN 'THRESHOLD' THEN 'threshold:v1:'||v.rule_version_id||':'||s.first_id||':'||p.point_index
                   ELSE 'connectivity:v1:'||ct.transition_id END,
            p.point_index
        FROM public.rule_source_order_fixture s
        JOIN public.rules r ON r.workspace_id=s.workspace_id AND r.lifecycle_status='ENABLED'
        JOIN public.rule_runtime rt ON (rt.workspace_id,rt.rule_id,rt.current_rule_version_id)
                                      =(r.workspace_id,r.rule_id,r.active_rule_version_id)
        JOIN public.rule_versions v ON (v.workspace_id,v.rule_id,v.rule_version_id)
                                      =(r.workspace_id,r.rule_id,r.active_rule_version_id)
        JOIN public.rule_version_references pin ON (pin.workspace_id,pin.rule_version_id,pin.device_id)
                                      =(v.workspace_id,v.rule_version_id,s.device_id)
            AND pin.reference_path='/trigger' AND pin.reference_kind='TRIGGER'
        LEFT JOIN public.telemetry_points p ON (p.workspace_id,p.device_id,p.envelope_id,p.stream_key)
                                 =(s.workspace_id,s.device_id,s.first_id,pin.stream_key) AND k='THRESHOLD'
        LEFT JOIN public.connectivity_transitions ct ON (ct.workspace_id,ct.device_id,ct.transition_sequence)
                                 =(s.workspace_id,s.device_id,s.presence_version) AND k='CONNECTIVITY'
        WHERE s.workspace_id=w AND s.device_id=d AND s.source_kind=k AND s.outbox_event_id=e
          AND v.trigger_type=k
          AND ((k='THRESHOLD' AND p.point_index IS NOT NULL AND pin.stream_key=v.trigger_config->>'stream')
            OR (k='CONNECTIVITY' AND v.trigger_config->>'transition'=ct.from_state||'_TO_'||ct.to_state))
        ORDER BY v.rule_version_id,p.point_index;
    END IF;
    RETURN (SELECT count(*) FROM public.rule_source_target_fixture WHERE workspace_id=w AND event_id=e);
END $$;
REVOKE ALL ON FUNCTION public.freeze_rule_source_fanout_fixture_v1(uuid,uuid,text,uuid,bigint) FROM PUBLIC;

/* Stage ACK chỉ khi từng target có terminal receipt thật cùng version/key.
 * Input: lease còn sống dưới fence của UoW quyết định, scope tenant và source.
 * Output: true nếu frontier và native ACK được stage; false cho source chưa terminal.
 */
CREATE FUNCTION public.settle_rule_source_fixture_v1(w uuid,d uuid,k text,e uuid,g bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE s public.rule_source_order_fixture; c text; acked boolean;
BEGIN
    PERFORM 1 FROM public.workspaces WHERE workspace_id=w AND status='ACTIVE' FOR UPDATE;
    IF NOT FOUND OR NOT public.lock_rule_source_lease_fixture_v1(w,d,k,e,g)
       OR NOT public.check_rule_source_frontier_fixture_v1(w,d,k,e)
       OR NOT EXISTS (SELECT FROM public.rule_source_fanout_fixture WHERE workspace_id=w AND device_id=d
                        AND source_kind=k AND event_id=e)
       OR EXISTS (
            SELECT FROM public.rule_source_target_fixture t WHERE t.workspace_id=w AND t.event_id=e
              AND (k<>'THRESHOLD' OR t.threshold_disposition IS DISTINCT FROM 'CONSUMED')
              AND NOT EXISTS (SELECT FROM public.rule_trigger_receipts r
                WHERE (r.workspace_id,r.rule_version_id,r.trigger_key)=(t.workspace_id,t.version_id,t.trigger_key)
                  AND r.decision IS NOT NULL AND r.decided_at IS NOT NULL
                  AND (k='CONNECTIVITY' OR (r.phase='FINAL' AND r.generation=t.generation)))
       ) THEN RETURN false; END IF;
    SELECT * INTO STRICT s FROM public.rule_source_order_fixture WHERE workspace_id=w AND device_id=d
        AND source_kind=k AND outbox_event_id=e;
    c := CASE k WHEN 'THRESHOLD' THEN 'RULE_THRESHOLD_SOURCE_FIXTURE'
                ELSE 'RULE_CONNECTIVITY_SOURCE_FIXTURE' END;
    acked := public.complete_outbox(e,c,g);
    IF NOT acked THEN RETURN false; END IF;
    INSERT INTO public.rule_source_frontier_fixture(workspace_id,device_id,source_kind,last_received_at,last_envelope_id,last_presence_version)
        VALUES(w,d,k,s.first_at,s.first_id,s.presence_version)
        ON CONFLICT (workspace_id,device_id,source_kind) DO UPDATE
            SET last_received_at=excluded.last_received_at,last_envelope_id=excluded.last_envelope_id,
                last_presence_version=excluded.last_presence_version;
    RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.settle_rule_source_fixture_v1(uuid,uuid,text,uuid,bigint) FROM PUBLIC;
