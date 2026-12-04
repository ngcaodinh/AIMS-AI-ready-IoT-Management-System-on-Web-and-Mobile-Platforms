/* Oracle: không được nhầm ACK transport với execution/admission của TRUE. */
SELECT (SELECT count(*)=3 FROM public.rule_executions WHERE state='NO_MATCH')
    AND (SELECT count(*)=3 FROM public.rule_execution_snapshots)
    AND (SELECT count(*)=2 FROM public.rule_execution_snapshots WHERE condition_trace->>'rootTruth'='FALSE')
    AND (SELECT count(*)=1 FROM public.rule_execution_snapshots WHERE condition_trace->>'rootTruth'='UNKNOWN')
    AND (SELECT count(*)=3 FROM public.rule_trigger_receipts WHERE decision='NO_MATCH')
    AND EXISTS(SELECT FROM public.rule_trigger_receipts r JOIN public.rule_runtime rt
        ON (rt.workspace_id,rt.cooldown_rule_version_id,rt.cooldown_trigger_key,rt.cooldown_generation)
          =(r.workspace_id,r.rule_version_id,r.trigger_key,r.generation)
        WHERE r.episode_id IS NOT NULL AND r.phase='FINAL' AND r.decision='NO_MATCH'
          AND rt.runtime_revision=2 AND r.runtime_revision=2
          AND rt.cooldown_until=r.cooldown_until AND r.last_sample_envelope_id='00000000-0000-0000-0000-000000000605')
    AND (SELECT count(*)=6 FROM public.outbox_consumptions WHERE state='COMPLETED' AND completed_at IS NOT NULL)
    AND (SELECT count(*)=1 FROM public.outbox_consumptions WHERE state='PROCESSING' AND completed_at IS NULL)
    AND (SELECT last_presence_version=2 FROM public.rule_source_frontier_fixture WHERE source_kind='CONNECTIVITY')
    AND EXISTS(SELECT FROM public.rule_source_target_fixture t JOIN public.rule_trigger_receipts r
        ON (r.workspace_id,r.rule_version_id,r.trigger_key)=(t.workspace_id,t.version_id,t.trigger_key)
        WHERE t.connectivity_skip='SKIPPED_STATE_STALE' AND r.decision='SUPPRESSED' AND r.rule_execution_id IS NULL)
    AND (SELECT last_envelope_id='00000000-0000-0000-0000-000000000607'
         FROM public.rule_source_frontier_fixture WHERE source_kind='THRESHOLD')
    AND (SELECT count(*)=6 FROM public.rule_source_fanout_fixture)
    AND (SELECT count(*)=7 FROM public.rule_source_target_fixture)
    AND (SELECT count(*)=1 FROM public.rule_trigger_receipts WHERE reason_code='SKIPPED_COOLDOWN')
    AND EXISTS(SELECT FROM public.rule_trigger_receipts r
        JOIN public.rule_runtime rt ON rt.workspace_id=r.workspace_id AND rt.current_rule_version_id=r.rule_version_id
        JOIN public.rule_trigger_states s ON (s.workspace_id,s.rule_version_id,s.trigger_key)
            =(r.workspace_id,r.rule_version_id,'threshold:v1')
        WHERE r.reason_code='SKIPPED_COOLDOWN' AND r.phase='FINAL' AND r.decision='SUPPRESSED'
          AND r.rule_execution_id IS NULL AND r.decided_at=r.triggered_at AND r.triggered_at<r.cooldown_until
          AND r.runtime_revision=2 AND rt.runtime_revision=r.runtime_revision AND rt.cooldown_until=r.cooldown_until
          AND r.generation=rt.cooldown_generation AND NOT s.is_armed
          AND s.last_sample_envelope_id=r.last_sample_envelope_id
          AND r.first_sample_envelope_id=r.last_sample_envelope_id
          AND r.last_sample_envelope_id='00000000-0000-0000-0000-000000000607')
    AND (SELECT count(*)=1 FROM public.rule_source_target_fixture WHERE threshold_disposition='FIRED')
    AND NOT EXISTS(SELECT FROM public.rule_source_target_fixture
        WHERE version_id='00000000-0000-0000-0000-000000000821')
    AND NOT EXISTS(SELECT FROM public.action_jobs)
    AND NOT EXISTS(SELECT FROM public.commands)
    AND NOT EXISTS(SELECT FROM public.workspace_runtime_quotas WHERE active_execution_count<>0);
