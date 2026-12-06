/* Oracle disposable cho ba publication inactive, gồm hai vector hash dạng bytea. */
WITH published AS (
    SELECT r.*, v.version_number,v.name_snapshot,v.source_draft_revision,v.content_digest,v.published_at,v.trigger_type,
        v.calendar_policy_version,v.tzdb_version,v.tzdb_artifact_sha256
    FROM rules r JOIN rule_versions v
      ON (v.workspace_id,v.rule_id,v.rule_version_id)=(r.workspace_id,r.rule_id,r.published_rule_version_id)
    WHERE v.name_snapshot IS NOT NULL
), effects AS (
    SELECT p.*, a.redacted_diff,a.audit_event_id,o.outbox_event_id,
        a.occurred_at AS audit_at,o.created_at AS outbox_at,o.payload,
        a.correlation_id,a.actor_user_id,a.session_id,a.resource_type,a.reason_code,a.outcome
    FROM published p
    JOIN audit_events a ON a.workspace_id=p.workspace_id AND a.resource_id=p.rule_id::text
        AND a.event_type='RULE_PUBLISHED'
    JOIN outbox_events o ON o.workspace_id=p.workspace_id AND o.event_key='rule:'||p.rule_id||':'||p.revision
        AND o.event_type='config.updated' AND o.payload_schema_version=2
)
SELECT (SELECT count(*)=3 FROM published)
    AND (SELECT count(*)=3 FROM audit_events WHERE event_type='RULE_PUBLISHED')
    AND (SELECT count(*)=3 FROM outbox_events WHERE event_type='config.updated' AND payload_schema_version=2)
    AND (SELECT count(*)=3 AND bool_and(
        audit_event_id<>outbox_event_id AND audit_at=published_at AND outbox_at=published_at
        AND actor_user_id=owner_user_id AND session_id='00000000-0000-0000-0000-000000000411'
        AND resource_type='RULE' AND reason_code='RULE_PUBLISHED' AND outcome='SUCCESS'
        AND redacted_diff=jsonb_build_object('schema_version',1,'phase','MUTATION','result','COMMITTED',
            'actor_type','USER','http_projection_version',1,'entry_point','POST /api/v1/rules/{id}/publish',
            'revision_before',revision-1,'revision_after',revision,
            'source_draft_revision',draft_revision,'diff',
            jsonb_build_array(jsonb_build_object('path','publishedVersionId','before',
                CASE WHEN version_number=3 THEN '00000000-0000-0000-0000-000000000802'::uuid END,
                'after',published_rule_version_id))
            || CASE WHEN version_number=1 THEN '[{"path":"status","before":"DRAFT","after":"DISABLED"}]'::jsonb
                    ELSE '[]'::jsonb END)
        AND payload=jsonb_build_object('eventId',outbox_event_id,'type','config.updated','workspaceId',workspace_id,
            'resourceId',rule_id,'revision',revision,'correlationId',correlation_id,
            'occurredAt',to_char(published_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'data',jsonb_build_object('resourceType','RULE','changeKind','UPDATED','operation','PUBLISHED',
                'status',lifecycle_status,'publishedVersionId',published_rule_version_id,'activeVersionId',active_rule_version_id))
        AND name=name_snapshot AND draft_revision=source_draft_revision
        AND (CASE version_number WHEN 1 THEN lifecycle_status='DISABLED' AND active_rule_version_id IS NULL
                AND num_nonnulls(calendar_policy_version,tzdb_version,tzdb_artifact_sha256)=0
                AND encode(content_digest,'hex')=CASE trigger_type
                    WHEN 'MANUAL' THEN '3564b6b294ee913994cb6843e4f9ab713d58bd51831cc7ace1a477d4941343e5'
                    WHEN 'THRESHOLD' THEN '70305f700a19fd93bfaea14c194abd3c66d15ec4fa34fd151fe2632a60cb86ed' END
            WHEN 3 THEN lifecycle_status='ENABLED' AND active_rule_version_id='00000000-0000-0000-0000-000000000801'
                AND trigger_type='SCHEDULE' AND calendar_policy_version=1 AND tzdb_version='2025b'
                AND tzdb_artifact_sha256='115a3d98ec49864352531fc5fea6786c0015c407f5e6b922d4d2d49649f0d0a7'
                AND encode(content_digest,'hex')='bc97cf2a2995d54653b15a26017b5137e6e69331ff56eddaf2b18b83d5851267'
            ELSE false END)
    ) FROM effects)
    AND (SELECT count(*)=6 FROM rule_version_actions)
    AND (SELECT count(*)=1 AND bool_and(reference_path='/trigger' AND stream_key='temperature'
            AND device_id='00000000-0000-4000-8000-000000000005'
            AND template_version_id='00000000-0000-4000-8000-000000000010')
        FROM rule_version_references)
    AND NOT EXISTS(SELECT 1 FROM rule_version_actions WHERE notification_config ? 'internalMarker');
