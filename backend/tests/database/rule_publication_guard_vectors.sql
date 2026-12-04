/* Negative restore dùng marker XID hiện hành/cluster khác, không tắt child seal. */
BEGIN;
ALTER TABLE public.rule_versions DISABLE TRIGGER tr_publication_origin;
INSERT INTO public.rule_versions(workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,
    condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision,
    publication_transaction_id,publication_cluster_id)
SELECT workspace_id,rule_id,'00000000-0000-4000-8000-000000000097',98,trigger_type,trigger_config,
    condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision,
    pg_catalog.pg_current_xact_id(),system_identifier # 1::bigint
FROM public.rule_versions CROSS JOIN pg_catalog.pg_control_system()
WHERE rule_version_id='00000000-0000-0000-0000-000000000801';
-- Child seal vẫn hoạt động; rollback cuối test khôi phục trigger parent.

SET LOCAL ROLE iot_runtime;
/* Các ca lỗi bị giữ trong subtransaction để xác nhận SQLSTATE/constraint chính xác. */
DO $negative$
DECLARE problem text;
BEGIN
    BEGIN
        INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
        VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-4000-8000-000000000097',0,'WAIT',5,
            '00000000-0000-4000-8000-000000000096');
        RAISE EXCEPTION 'Cross-cluster restore marker accepted';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS problem=CONSTRAINT_NAME;
        IF problem<>'ck_published_child_sealed' THEN RAISE; END IF;
    END;
    BEGIN
        INSERT INTO public.rule_version_actions(workspace_id,rule_version_id,action_position,action_type,wait_seconds,action_definition_id)
        VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000801',1,'WAIT',5,
            '00000000-0000-4000-8000-000000000096');
        RAISE EXCEPTION 'Previously published version accepted another action';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS problem=CONSTRAINT_NAME;
        IF problem<>'ck_published_child_sealed' THEN RAISE; END IF;
    END;
END $negative$;
ROLLBACK;

BEGIN;
SET LOCAL ROLE iot_runtime;
/* Kiểm parent khi trigger đã khôi phục sau rollback ca restore. */
DO $missing_name$
DECLARE problem text;
BEGIN
    BEGIN
        INSERT INTO public.rule_versions(workspace_id,rule_id,rule_version_id,version_number,trigger_type,trigger_config,
            condition_ast,cooldown_seconds,priority,on_failure,content_digest,source_draft_revision)
        VALUES('00000000-0000-0000-0000-000000000101','00000000-0000-0000-0000-000000000701',
            '00000000-0000-4000-8000-000000000098',99,'MANUAL','{}','{"op":"AND","children":[]}',60,'NORMAL','STOP',
            decode(repeat('98',32),'hex'),4);
        RAISE EXCEPTION 'New version omitted immutable name';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS problem=CONSTRAINT_NAME;
        IF problem<>'ck_rule_publication_name_snapshot' THEN RAISE; END IF;
    END;
END $missing_name$;
ROLLBACK;
