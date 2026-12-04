/* Chỉ kiểm schema/các ràng buộc trong DB owned, không bật worker hoặc cấp quyền runtime. */
INSERT INTO rule_versions (workspace_id, rule_version_id, rule_id, version_number, trigger_type,
    trigger_config, condition_ast, cooldown_seconds, priority, on_failure, content_digest)
SELECT workspace_id, pg_temp.fixture_id(811), rule_id, 4, 'THRESHOLD',
    '{"deviceId":"00000000-0000-0000-0000-000000000301","stream":"temperature"}',
    condition_ast, 60, priority, on_failure, content_digest
FROM rule_versions WHERE workspace_id=pg_temp.fixture_id(101) AND rule_version_id=pg_temp.fixture_id(810);
INSERT INTO rule_version_actions (workspace_id, rule_version_id, action_position, action_type, wait_seconds,
    action_definition_id)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(811), 0, 'WAIT', 5, pg_temp.fixture_id(902));

DO $$
DECLARE
    ws constant uuid := pg_temp.fixture_id(101);
    rule constant uuid := pg_temp.fixture_id(701);
    version_id constant uuid := pg_temp.fixture_id(811);
    envelope constant uuid := pg_temp.fixture_id(450);
    trigger_id constant text := 'threshold:v1:' || version_id || ':' || envelope || ':0';
    fired_at constant timestamptz := '2026-01-01T00:00:00Z';
    deadline constant timestamptz := fired_at + interval '60 seconds';
BEGIN
    IF NOT EXISTS (SELECT 1 FROM rule_trigger_receipts WHERE workspace_id=ws AND trigger_key='legacy:final'
        AND phase IS NULL AND decision='REJECTED' AND decided_at=fired_at) THEN
        RAISE EXCEPTION 'legacy receipt lost';
    END IF;

    BEGIN
        INSERT INTO rule_trigger_receipts (workspace_id,rule_version_id,trigger_key,phase)
        VALUES (ws,version_id,trigger_id,'PENDING');
        RAISE EXCEPTION 'accepted incomplete pending';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    INSERT INTO rule_trigger_receipts (workspace_id,rule_version_id,trigger_key,phase,episode_id,
        source_device_id,source_stream_key,first_sample_received_at,first_sample_envelope_id,first_sample_point_index,
        last_sample_received_at,last_sample_envelope_id,last_sample_point_index,triggered_at,
        runtime_revision,generation,cooldown_until,reason_code)
    VALUES (ws,version_id,trigger_id,'PENDING',pg_temp.fixture_id(451),pg_temp.fixture_id(301),'temperature',
        fired_at,envelope,0,fired_at,envelope,0,fired_at,1,2,deadline,'FIRED');

    IF EXISTS (SELECT 1 FROM rule_trigger_receipts WHERE workspace_id=ws AND trigger_key=trigger_id
        AND decision IS NOT NULL) THEN
        RAISE EXCEPTION 'pending leaked to terminal reader';
    END IF;

    BEGIN
        UPDATE rule_runtime SET cooldown_until=deadline,cooldown_rule_version_id=version_id,
            cooldown_trigger_key=trigger_id,cooldown_generation=2,runtime_revision=runtime_revision+1
        WHERE workspace_id=ws AND rule_id=rule AND runtime_revision=1 AND active_generation=2;
        IF NOT FOUND THEN RAISE EXCEPTION 'expected reservation CAS winner'; END IF;
        RAISE EXCEPTION USING ERRCODE='P0020', MESSAGE='synthetic rollback after reservation';
    EXCEPTION WHEN SQLSTATE 'P0020' THEN NULL;
    END;
    IF EXISTS (SELECT 1 FROM rule_runtime WHERE workspace_id=ws AND rule_id=rule
        AND (cooldown_until IS NOT NULL OR runtime_revision<>1)) THEN
        RAISE EXCEPTION 'reservation leaked after rollback';
    END IF;

    UPDATE rule_runtime SET cooldown_until=deadline,cooldown_rule_version_id=version_id,
        current_rule_version_id=version_id,cooldown_trigger_key=trigger_id,cooldown_generation=2,
        runtime_revision=runtime_revision+1
    WHERE workspace_id=ws AND rule_id=rule AND runtime_revision=1 AND active_generation=2;
    IF NOT FOUND THEN RAISE EXCEPTION 'missing reservation'; END IF;

    INSERT INTO rule_trigger_receipts SELECT * FROM rule_trigger_receipts
    WHERE workspace_id=ws AND rule_version_id=version_id AND trigger_key=trigger_id
    ON CONFLICT (workspace_id,rule_version_id,trigger_key) DO NOTHING;
    IF FOUND THEN RAISE EXCEPTION 'duplicate episode'; END IF;

    UPDATE rule_runtime SET active_generation=3,runtime_revision=runtime_revision+1
    WHERE workspace_id=ws AND rule_id=rule AND active_generation=2 AND runtime_revision=2;
    IF NOT FOUND THEN RAISE EXCEPTION 'restart lost fence'; END IF;
    IF NOT EXISTS (SELECT 1 FROM rule_runtime WHERE workspace_id=ws AND rule_id=rule
        AND active_generation=3 AND cooldown_generation=2 AND cooldown_until=deadline) THEN
        RAISE EXCEPTION 'restart lost committed cooldown';
    END IF;
    UPDATE rule_runtime SET cooldown_until=NULL
    WHERE workspace_id=ws AND rule_id=rule AND active_generation=2 AND runtime_revision=2;
    IF FOUND THEN RAISE EXCEPTION 'stale reservation CAS succeeded'; END IF;

    UPDATE rule_trigger_receipts SET phase='FINAL',decision='REJECTED',decided_at=fired_at+interval '1 second',
        reason_code='GUARD_REJECTED'
    WHERE workspace_id=ws AND rule_version_id=version_id AND trigger_key=trigger_id AND phase='PENDING';
    IF NOT EXISTS (SELECT 1 FROM rule_trigger_receipts WHERE workspace_id=ws AND rule_version_id=version_id
        AND trigger_key=trigger_id AND phase='FINAL' AND decision='REJECTED' AND generation=2) THEN
        RAISE EXCEPTION 'terminal replay lost episode';
    END IF;
END
$$;

SELECT 'PASS:0037_legacy_pending_final_reservation_rollback_and_restart';
