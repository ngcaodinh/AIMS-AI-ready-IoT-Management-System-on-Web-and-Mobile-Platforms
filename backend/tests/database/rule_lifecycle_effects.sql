/* Đối chiếu CAS, generation và các effect qua ledger; giữ bản published khác bản active cũ. */
SELECT
    (SELECT revision=11 AND draft_revision=4 AND lifecycle_status='ARCHIVED'
            AND active_rule_version_id IS NULL AND published_rule_version_id='00000000-0000-0000-0000-000000000802'
     FROM public.rules WHERE rule_id='00000000-0000-0000-0000-000000000701')
    AND (SELECT active_generation=5 AND runtime_revision=2 AND current_rule_version_id IS NULL
                AND cooldown_until=TIMESTAMPTZ '2099-01-01T09:05:00Z'
         FROM public.rule_runtime WHERE rule_id='00000000-0000-0000-0000-000000000701')
    AND (SELECT state='CANCELLED' AND failure_reason='RULE_DISABLED' AND ended_at IS NOT NULL
         FROM public.rule_executions WHERE rule_execution_id='00000000-0000-0000-0000-000000000990')
    AND (SELECT state='CANCELLED' AND reason_code='RULE_DISABLED' AND command_id IS NULL
         FROM public.action_executions WHERE rule_execution_id='00000000-0000-0000-0000-000000000990')
    AND (SELECT state='CANCELLED' AND lease_until IS NULL
         FROM public.action_jobs WHERE rule_execution_id='00000000-0000-0000-0000-000000000990')
    AND (SELECT state='CANCELLED' FROM public.schedule_occurrences WHERE occurrence_key='active')
    AND (SELECT state='PENDING' FROM public.schedule_occurrences WHERE occurrence_key='published')
    AND (SELECT count(*)=2 FROM public.rule_versions WHERE rule_id='00000000-0000-0000-0000-000000000701')
    AND (SELECT count(*)=2 AND count(DISTINCT a.event_type)=2 AND bool_and(a.occurred_at=o.created_at)
         FROM public.audit_events a JOIN public.outbox_events o
           ON o.workspace_id=a.workspace_id AND o.payload->>'correlationId'=a.correlation_id::text
         WHERE a.event_type IN ('RULE_DISABLED','RULE_ARCHIVED') AND o.event_type='config.updated'
           AND o.payload_schema_version=1 AND a.resource_id='00000000-0000-0000-0000-000000000701');
