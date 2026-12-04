SELECT (SELECT count(*)=1 AND bool_and(state='PENDING' AND settled_at IS NULL
        AND requested_revision=1 AND intent_lifecycle_epoch=2 AND revoke_generations=ARRAY[1::bigint]
        AND private_reason='Café' AND cancellation_pending AND broker_revoke_receipt IS NULL
        AND disconnect_receipt IS NULL)
    FROM public.device_operations WHERE device_id='00000000-0000-0000-0000-000000000301')
    AND (SELECT lifecycle_status='SUSPENDED' AND revision=2 AND lifecycle_epoch=2 AND authorization_version=2
        FROM public.devices WHERE device_id='00000000-0000-0000-0000-000000000301')
    AND (SELECT lifecycle_status='ACTIVE' AND revision=1 AND lifecycle_epoch=1 AND authorization_version=1
        FROM public.devices WHERE device_id='00000000-0000-0000-0000-000000000302')
    AND (SELECT credential_state='REVOCATION_PENDING' AND revoked_at IS NULL FROM public.device_credentials
        WHERE device_id='00000000-0000-0000-0000-000000000301')
    AND (SELECT credential_state='ACTIVE' AND revoked_at IS NULL FROM public.device_credentials
        WHERE device_id='00000000-0000-0000-0000-000000000302')
    AND (SELECT count(*)=1 AND bool_and(a.occurred_at=o.intent_at AND a.outcome='SUCCESS'
        AND a.resource_type='DEVICE' AND a.reason_code='DEVICE_SUSPEND_ADMITTED'
        AND a.session_id='00000000-0000-0000-0000-000000000412'
        AND a.redacted_diff=jsonb_build_object('schema_version',1,'phase','MUTATION','result','COMMITTED',
            'actor_type','USER','operation_id',o.device_operation_id,'revision_before',1,'revision_after',2,'lifecycle_epoch',2))
        FROM public.audit_events a JOIN public.device_operations o ON a.workspace_id=o.workspace_id
            AND a.actor_user_id=o.actor_user_id AND a.resource_id=o.device_id::text
        WHERE a.event_type='DEVICE_SUSPEND_ADMITTED' AND o.device_id='00000000-0000-0000-0000-000000000301')
    AND (SELECT count(*)=2 FROM public.audit_events WHERE event_type='DEVICE_SUSPEND_ADMITTED')
    AND EXISTS(SELECT FROM public.device_operations old JOIN public.device_operations next
        ON (next.workspace_id,next.device_id,next.device_operation_id)=(old.workspace_id,old.device_id,old.superseded_by_operation)
        JOIN public.device_credentials c ON (c.workspace_id,c.device_id)=(next.workspace_id,next.device_id)
        WHERE old.device_operation_id='00000000-0000-0000-0000-000000000933'
            AND old.operation_type='RESUME' AND old.state='NEEDS_ATTENTION' AND old.settled_at=next.intent_at
            AND next.operation_type='SUSPEND' AND next.state='PENDING' AND next.settled_at IS NULL
            AND next.intent_lifecycle_epoch=2 AND next.revoke_generations=ARRAY[2::bigint] AND next.cancellation_pending
            AND c.credential_generation=2 AND c.credential_state='REVOCATION_PENDING' AND c.revoked_at IS NULL)
    AND NOT EXISTS(SELECT FROM public.ingress_device_authority)
    AND NOT EXISTS(SELECT FROM public.outbox_events);
