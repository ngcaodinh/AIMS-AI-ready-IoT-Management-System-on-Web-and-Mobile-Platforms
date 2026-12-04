/* Kiểm version đã restore không thể thêm child; publication mới vẫn ghi cả hai child. */
BEGIN;
SET LOCAL ROLE iot_runtime;
/* Writer thật của fixture không được biết hay đặt marker. */
DO $restore$
DECLARE problem text;
BEGIN
    BEGIN
        INSERT INTO public.rule_version_references(workspace_id,rule_version_id,reference_path,device_id,
            template_version_id,stream_key,reference_kind)
        SELECT workspace_id,rule_version_id,'/conditions/children/3','00000000-0000-0000-0000-000000000301',
            '00000000-0000-0000-0000-000000000211','temperature','CONDITION'
        FROM public.rule_versions WHERE rule_id='00000000-0000-0000-0000-000000000701' AND version_number=3;
        RAISE EXCEPTION 'Restored child seal accepted a historical parent';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS problem=CONSTRAINT_NAME;
        IF problem<>'ck_published_child_sealed' THEN RAISE; END IF;
    END;
END $restore$;
INSERT INTO public.rule_versions(workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,
    condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision,name_snapshot)
VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000701',
    '00000000-0000-4000-8000-000000000099',99,'THRESHOLD',
    '{"deviceId":"00000000-0000-0000-0000-000000000301","stream":"temperature"}',
    '{"op":"AND","children":[]}',60,'NORMAL','STOP',decode(repeat('99',32),'hex'),4,'Fresh restore probe');
SAVEPOINT child_publication;
INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-4000-8000-000000000099',0,'WAIT',5,
    '00000000-0000-4000-8000-000000000096');
INSERT INTO public.rule_version_references(workspace_id,rule_version_id,reference_path,device_id,
    template_version_id,stream_key,reference_kind)
VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-4000-8000-000000000099','/trigger',
    '00000000-0000-0000-0000-000000000301','00000000-0000-0000-0000-000000000211','temperature','TRIGGER');
RELEASE SAVEPOINT child_publication;
SET CONSTRAINTS ALL IMMEDIATE;
RESET ROLE;
SELECT CASE WHEN publication_transaction_id=pg_catalog.pg_current_xact_id()
        AND publication_cluster_id=(SELECT system_identifier FROM pg_catalog.pg_control_system())
        AND name_snapshot='Fresh restore probe'
    THEN 'PASS:new_publication_uses_restored_cluster' ELSE 'FAIL:new_publication_uses_restored_cluster' END
FROM public.rule_versions WHERE rule_version_id='00000000-0000-4000-8000-000000000099';
ROLLBACK;
