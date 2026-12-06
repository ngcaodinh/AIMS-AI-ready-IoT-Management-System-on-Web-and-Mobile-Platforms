-- Chiếu result Boolean đã settle trong lab, chỉ đọc theo session, workspace và device đã cấp quyền.
-- Không đổi schema runtime hoặc cấp app quyền đọc receipt/evidence thô.
BEGIN;
GRANT SELECT (result_snapshot,received_at,device_id) ON public.command_result_receipts
    TO iot_command_lab_owner;
SET ROLE iot_command_lab_owner;

-- Dùng trạng thái phiên, grant và ownership hiện hành để che cùng một tập Command như GET thường.
CREATE FUNCTION command_lab.read_result_projection(target_workspace uuid, target_command uuid, actor_session uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH authorized AS (
    SELECT c.*
    FROM public.commands c
    JOIN command_lab.profile p USING (workspace_id,device_id)
    JOIN public.devices d USING (workspace_id,device_id)
    JOIN public.workspaces w USING (workspace_id)
    JOIN public.sessions s ON s.session_id=actor_session
    JOIN public.users u ON u.user_id=s.user_id
    JOIN public.memberships m ON (m.workspace_id,m.user_id)=(c.workspace_id,s.user_id)
    JOIN public.membership_grants g
        ON (g.workspace_id,g.user_id,g.grant_generation)=(m.workspace_id,m.user_id,m.current_grant_generation)
    WHERE session_user='iot_repository_probe'
        AND (c.workspace_id,c.command_id)=(target_workspace,target_command)
        AND u.account_status='ACTIVE' AND NOT u.must_change_password
        AND NOT s.limited AND s.revoked_at IS NULL AND s.expires_at>clock_timestamp()
        AND m.status='ACTIVE' AND g.revoked_at IS NULL
        AND w.status IN ('ACTIVE','SUSPENDED')
        AND (m.role='ADMIN' OR (w.status='ACTIVE' AND d.owner_user_id=u.user_id))
    )
    SELECT jsonb_build_object(
        'reported', projected.result_snapshot->'result'->'reported',
        'resultCode', projected.result_snapshot->'result'->'resultCode',
        'observedAt', CASE WHEN jsonb_typeof(projected.result_snapshot->'result'->'reported')='object'
            THEN projected.result_snapshot->'result'->'appliedAt' END,
        'acceptedAt', accepted.received_at,
        'resultReceivedAt', projected.received_at
    )
    FROM authorized c
    JOIN public.command_result_receipts projected
        ON (projected.workspace_id,projected.command_id,projected.device_id,projected.result_phase)
          =(c.workspace_id,c.command_id,c.device_id,c.state)
    LEFT JOIN public.command_result_receipts accepted
        ON (accepted.workspace_id,accepted.command_id,accepted.device_id,accepted.result_phase)
          =(c.workspace_id,c.command_id,c.device_id,'ACCEPTED')
    WHERE c.value_type='BOOLEAN'
        AND projected.result_snapshot->>'schemaVersion'='1'
        AND projected.result_snapshot->'result'->>'state'=c.state
        AND (
            (projected.result_snapshot->'result'->'reported'='null'::jsonb AND c.state<>'SUCCEEDED')
            OR (jsonb_typeof(projected.result_snapshot->'result'->'reported')='object'
                AND (projected.result_snapshot->'result'->'reported')-c.stream_key='{}'::jsonb
                AND jsonb_typeof(projected.result_snapshot->'result'->'reported'->c.stream_key)='boolean'
                AND (c.state<>'SUCCEEDED'
                    OR projected.result_snapshot->'result'->'reported'->c.stream_key=to_jsonb(c.boolean_value)))
        )
        AND ((c.state='ACCEPTED' AND c.outcome='PENDING'
                  AND projected.result_snapshot->>'classification'='ACCEPTED')
             OR (c.state IN ('SUCCEEDED','FAILED') AND c.outcome=c.state
                  AND projected.result_snapshot->>'classification'='TIMELY_TERMINAL'
                  AND (SELECT count(*) FROM public.command_result_receipts peer
                       WHERE (peer.workspace_id,peer.command_id)=(c.workspace_id,c.command_id)
                         AND peer.result_phase IN ('SUCCEEDED','FAILED'))=1))
    UNION ALL
    -- UNKNOWN giữ reported null; bằng chứng muộn chỉ xuất khi receipt và evidence trùng chính xác.
    SELECT jsonb_build_object(
        'acceptedAt', accepted.received_at,
        'resolutionStatus',coalesce(resolution.resolution_status,'UNRESOLVED'),
        'resolutionReason',resolution.resolution_reason,'resolvedBy',resolution.resolved_by_user_id,
        'resolvedAt',resolution.resolved_at,'manualObservation',resolution.manual_observation,
        'lateEvidence',CASE WHEN evidence.command_evidence_id IS NULL THEN '[]'::jsonb
            ELSE jsonb_build_array(jsonb_build_object(
                'id',evidence.command_evidence_id,'source','DEVICE_RESULT',
                'state',late.result_snapshot->'result'->'state',
                'resultCode',late.result_snapshot->'result'->'resultCode',
                'reported',late.result_snapshot->'result'->'reported',
                'appliedAt',late.result_snapshot->'result'->'appliedAt',
                'receivedAt',to_char(evidence.received_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                'bodyHash',encode(evidence.payload_digest,'hex'))) END
    )
    FROM authorized c
    LEFT JOIN public.command_resolutions resolution USING(workspace_id,command_id)
    LEFT JOIN public.command_result_receipts accepted
        ON (accepted.workspace_id,accepted.command_id,accepted.result_phase)
          =(c.workspace_id,c.command_id,'ACCEPTED')
    LEFT JOIN public.command_evidence evidence
        ON (evidence.workspace_id,evidence.command_id,evidence.command_evidence_id)
          =(c.workspace_id,c.command_id,resolution.device_evidence_id)
        AND evidence.evidence_type='LATE_RESULT'
    LEFT JOIN public.command_result_receipts late
        ON (late.workspace_id,late.command_id,late.received_at,late.payload_digest)
          =(c.workspace_id,c.command_id,evidence.received_at,evidence.payload_digest)
        AND late.result_phase IN ('SUCCEEDED','FAILED')
        AND late.result_snapshot->>'classification'='LATE_TERMINAL'
        AND late.result_snapshot->'result'=evidence.sanitized_payload->'result'
    WHERE c.state='TIMED_OUT' AND c.outcome='UNKNOWN'
        AND (resolution.resolution_status IS DISTINCT FROM 'DEVICE_CONFIRMED_LATE'
            OR late.command_id IS NOT NULL)
$$;
REVOKE ALL ON FUNCTION command_lab.read_result_projection(uuid,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.read_result_projection(uuid,uuid,uuid) TO iot_repository_probe;
RESET ROLE;
COMMIT;
