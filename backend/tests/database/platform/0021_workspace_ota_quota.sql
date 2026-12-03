/* Bộ đếm OTA phải bám ledger trong cùng transaction; suite dùng PostgreSQL thật và luôn rollback fixture. */

/* Mô phỏng quota row legacy bị thiếu nhưng execution RUNNING vẫn còn trong ledger. */
INSERT INTO rule_executions(
    workspace_id,rule_execution_id,rule_id,rule_version_id,trigger_key,state,admitted_at,deadline_at,owner_user_id_snapshot
) VALUES(
    pg_temp.fixture_id(101),pg_temp.fixture_id(1801),pg_temp.fixture_id(701),pg_temp.fixture_id(801),
    'ota-quota-execution','RUNNING',transaction_timestamp(),transaction_timestamp()+interval '15 minutes',pg_temp.fixture_id(1)
);
DELETE FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(101);

INSERT INTO firmware_packages(
    workspace_id,firmware_package_id,artifact_digest,raw_manifest,signature,artifact_reference,artifact_size_bytes,
    signing_key_fingerprint,signing_key_identifier,manifest_schema_version,board_model,hardware_revision,
    firmware_version,build_identifier,validation_state,created_at
) VALUES(
    pg_temp.fixture_id(102),pg_temp.fixture_id(1411),decode(repeat('23',32),'hex'),decode('00','hex'),decode('00','hex'),
    'SYNTHETIC-ARTIFACT-B',1,decode(repeat('24',32),'hex'),'SYNTHETIC-KEY-B',1,'ESP32','1','2.0','test-b','VERIFIED',
    transaction_timestamp()
);
INSERT INTO firmware_package_templates VALUES(pg_temp.fixture_id(102),pg_temp.fixture_id(1411),pg_temp.fixture_id(212));

/* Admission tái dựng execution từ ledger, sau đó chỉ tăng counter OTA và revision của quota row. */
INSERT INTO ota_jobs(
    workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
    target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at
) VALUES(
    pg_temp.fixture_id(101),pg_temp.fixture_id(1501),pg_temp.fixture_id(301),pg_temp.fixture_id(1401),'0.9',
    decode(repeat('25',32),'hex'),decode(repeat('26',32),'hex'),'QUEUED','QUEUED',1,
    transaction_timestamp(),transaction_timestamp()+interval '10 minutes'
);
SELECT CASE WHEN active_execution_count=1 AND active_ota_jobs=1 AND revision=2
    THEN 'PASS:ota_admission_rebuilds_missing_quota_without_losing_execution'
    ELSE 'FAIL:ota_admission_rebuilds_missing_quota_without_losing_execution' END
FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(101);
SELECT pg_temp.rejects('ota_counter_check_caps_workspace_at_one',
    $$UPDATE workspace_runtime_quotas SET active_ota_jobs=2
      WHERE workspace_id=pg_temp.fixture_id(101)$$,
    '23514','ck_workspace_runtime_quotas_active_ota_jobs');

/* Recovery và deadline không phải settlement; state/deadline không được tự giải phóng slot. */
UPDATE ota_jobs SET state='RECOVERY_REQUIRED',phase='HEALTH_CHECK'
WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501);
SELECT pg_temp.rejects('ota_deadline_change_does_not_release_slot',
    $$UPDATE ota_jobs SET deadline_at=deadline_at+interval '1 second'
      WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501)$$,
    '23514','ck_resource_identity_immutable');
SELECT pg_temp.rejects('ota_recovery_cannot_settle_without_terminal_proof',
    $$UPDATE ota_jobs SET settled_at=transaction_timestamp()
      WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501)$$,
    '23514','ck_ota_settlement');
SELECT pg_temp.rejects('ota_unsettled_job_cannot_be_deleted',
    $$DELETE FROM ota_jobs
      WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501)$$,
    '23514','ck_ota_active_slot_retention');
SELECT pg_temp.rejects('ota_workspace_unique_index_remains_admission_guard',
    $$INSERT INTO ota_jobs(
        workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
        target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at
      ) VALUES(
        pg_temp.fixture_id(101),pg_temp.fixture_id(1502),pg_temp.fixture_id(302),pg_temp.fixture_id(1401),'0.9',
        decode(repeat('27',32),'hex'),decode(repeat('28',32),'hex'),'QUEUED','QUEUED',1,
        transaction_timestamp(),transaction_timestamp()+interval '10 minutes'
      )$$,
    '23505','uq_ota_jobs_active_workspace');
SELECT CASE WHEN active_execution_count=1 AND active_ota_jobs=1 AND revision=2
    THEN 'PASS:ota_recovery_keeps_slot_and_revision'
    ELSE 'FAIL:ota_recovery_keeps_slot_and_revision' END
FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(101);

/* Hai workspace giữ counter riêng; OTA không đổi execution projection đã tồn tại. */
INSERT INTO ota_jobs(
    workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
    target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at
) VALUES(
    pg_temp.fixture_id(102),pg_temp.fixture_id(1503),pg_temp.fixture_id(321),pg_temp.fixture_id(1411),'1.0',
    decode(repeat('29',32),'hex'),decode(repeat('30',32),'hex'),'QUEUED','QUEUED',1,
    transaction_timestamp(),transaction_timestamp()+interval '10 minutes'
);
SELECT CASE WHEN
    (SELECT active_execution_count=1 AND active_ota_jobs=1 FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(101))
    AND (SELECT active_execution_count=0 AND active_ota_jobs=1 FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(102))
    THEN 'PASS:ota_quota_isolated_per_workspace'
    ELSE 'FAIL:ota_quota_isolated_per_workspace' END;

/* Settlement uses pre-update occupancy while the successful outer INSERT admits its replacement afterward. */
CREATE TEMP TABLE ota_handoff_before ON COMMIT DROP AS
SELECT workspace_id,active_execution_count,revision
FROM workspace_runtime_quotas
WHERE workspace_id=pg_temp.fixture_id(102);
WITH settled AS (
    UPDATE ota_jobs
    SET state='ROLLED_BACK',settled_at=transaction_timestamp()
    WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1503)
    RETURNING workspace_id,device_id,firmware_package_id,source_firmware_version_snapshot,maintenance_epoch
)
INSERT INTO ota_jobs(
    workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
    target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at
)
SELECT workspace_id,pg_temp.fixture_id(1504),device_id,firmware_package_id,source_firmware_version_snapshot,
       decode(repeat('31',32),'hex'),decode(repeat('32',32),'hex'),'QUEUED','QUEUED',maintenance_epoch,
       transaction_timestamp(),transaction_timestamp()+interval '10 minutes'
FROM settled;
DO $handoff_success$
DECLARE prior_execution_count integer; prior_revision bigint; active_rows bigint;
BEGIN
    SELECT active_execution_count,revision INTO prior_execution_count,prior_revision
    FROM pg_temp.ota_handoff_before;
    SELECT pg_catalog.count(*) INTO active_rows
    FROM ota_jobs WHERE workspace_id=pg_temp.fixture_id(102) AND settled_at IS NULL;
    IF NOT EXISTS(
        SELECT 1 FROM ota_jobs
        WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1503)
          AND state='ROLLED_BACK' AND settled_at IS NOT NULL
    ) OR NOT EXISTS(
        SELECT 1 FROM ota_jobs
        WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504)
          AND state='QUEUED' AND settled_at IS NULL
    ) OR active_rows<>1 OR NOT EXISTS(
        SELECT 1 FROM workspace_runtime_quotas
        WHERE workspace_id=pg_temp.fixture_id(102) AND active_ota_jobs=1
          AND active_execution_count=prior_execution_count AND revision=prior_revision+2
    ) THEN
        RAISE EXCEPTION 'Same-statement OTA settlement handoff did not conserve its slot';
    END IF;
END
$handoff_success$;

/* A duplicate replacement key must roll back both the BEFORE settlement counter write and ledger update. */
CREATE TEMP TABLE ota_handoff_rollback_before ON COMMIT DROP AS
SELECT workspace_id,active_execution_count,active_ota_jobs,revision
FROM workspace_runtime_quotas
WHERE workspace_id=pg_temp.fixture_id(102);
DO $handoff_rollback$
DECLARE actual_state text; actual_constraint text;
BEGIN
    BEGIN
        WITH settled AS (
            UPDATE ota_jobs
            SET state='ROLLED_BACK',settled_at=transaction_timestamp()
            WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504)
            RETURNING workspace_id,device_id,firmware_package_id,source_firmware_version_snapshot,maintenance_epoch
        )
        INSERT INTO ota_jobs(
            workspace_id,ota_job_id,device_id,firmware_package_id,source_firmware_version_snapshot,
            target_artifact_digest_snapshot,job_nonce,state,phase,maintenance_epoch,admitted_at,deadline_at
        )
        SELECT workspace_id,pg_temp.fixture_id(1504),device_id,firmware_package_id,source_firmware_version_snapshot,
               decode(repeat('33',32),'hex'),decode(repeat('34',32),'hex'),'QUEUED','QUEUED',maintenance_epoch,
               transaction_timestamp(),transaction_timestamp()+interval '10 minutes'
        FROM settled;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS actual_state=RETURNED_SQLSTATE,actual_constraint=CONSTRAINT_NAME;
    END;
    IF actual_state IS DISTINCT FROM '23505' OR actual_constraint IS DISTINCT FROM 'ota_jobs_pkey' THEN
        RAISE EXCEPTION 'Same-statement OTA replacement did not fail on its duplicate primary key';
    END IF;
END
$handoff_rollback$;
DO $handoff_rollback_check$
DECLARE prior_execution_count integer; prior_active_count integer; prior_revision bigint; active_rows bigint;
BEGIN
    SELECT active_execution_count,active_ota_jobs,revision
    INTO prior_execution_count,prior_active_count,prior_revision
    FROM pg_temp.ota_handoff_rollback_before;
    SELECT pg_catalog.count(*) INTO active_rows
    FROM ota_jobs WHERE workspace_id=pg_temp.fixture_id(102) AND settled_at IS NULL;
    IF NOT EXISTS(
        SELECT 1 FROM ota_jobs
        WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504)
          AND state='QUEUED' AND settled_at IS NULL
    ) OR active_rows<>1 OR NOT EXISTS(
        SELECT 1 FROM workspace_runtime_quotas
        WHERE workspace_id=pg_temp.fixture_id(102) AND active_ota_jobs=prior_active_count
          AND active_execution_count=prior_execution_count AND revision=prior_revision
    ) THEN
        RAISE EXCEPTION 'Failed same-statement OTA replacement did not roll back settlement';
    END IF;
END
$handoff_rollback_check$;

/* Chỉ settlement terminal hợp lệ nhả đúng một lần; history settled có thể purge mà không sửa projection. */
UPDATE ota_jobs SET state='ROLLED_BACK',settled_at=transaction_timestamp()
WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501);
UPDATE ota_jobs SET settled_at=settled_at
WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501);
SELECT pg_temp.rejects('ota_settled_job_is_immutable',
    $$UPDATE ota_jobs SET state='FAILED'
      WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501)$$,
    '23514','ck_ota_settlement');
DELETE FROM ota_jobs WHERE workspace_id=pg_temp.fixture_id(101) AND ota_job_id=pg_temp.fixture_id(1501);
SELECT CASE WHEN active_execution_count=1 AND active_ota_jobs=0 AND revision=3
    THEN 'PASS:ota_terminal_settlement_releases_once_and_history_purge_is_neutral'
    ELSE 'FAIL:ota_terminal_settlement_releases_once_and_history_purge_is_neutral' END
FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(101);

/* Drift hoặc thiếu quota row chặn settlement thay vì tự sửa projection hay giải phóng nhầm slot. */
UPDATE workspace_runtime_quotas SET active_ota_jobs=0
WHERE workspace_id=pg_temp.fixture_id(102);
SELECT pg_temp.rejects('ota_counter_drift_blocks_settlement',
    $$UPDATE ota_jobs SET state='ROLLED_BACK',settled_at=transaction_timestamp()
      WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504)$$,
    '23514','ck_workspace_ota_quota_drift');
UPDATE workspace_runtime_quotas SET active_ota_jobs=1
WHERE workspace_id=pg_temp.fixture_id(102);
DELETE FROM workspace_runtime_quotas WHERE workspace_id=pg_temp.fixture_id(102);
SELECT pg_temp.rejects('ota_missing_quota_row_blocks_settlement',
    $$UPDATE ota_jobs SET state='ROLLED_BACK',settled_at=transaction_timestamp()
      WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504)$$,
    '23514','ck_workspace_ota_quota_drift');
SELECT CASE WHEN settled_at IS NULL AND state='QUEUED'
    THEN 'PASS:ota_failed_settlement_keeps_ledger_unsettled'
    ELSE 'FAIL:ota_failed_settlement_keeps_ledger_unsettled' END
FROM ota_jobs WHERE workspace_id=pg_temp.fixture_id(102) AND ota_job_id=pg_temp.fixture_id(1504);

/* Catalog proof bao gồm quyền kế thừa qua PUBLIC/role membership và cấu hình SECURITY DEFINER thực tế. */
SELECT CASE WHEN EXISTS(
    SELECT 1
    FROM pg_catalog.pg_proc AS routine
    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid=routine.pronamespace
    WHERE namespace.nspname='public'
      AND routine.proname='maintain_ota_workspace_quota'
      AND routine.prosecdef
      AND routine.proowner='iot_migrator'::regrole
      AND routine.proconfig @> ARRAY['search_path=pg_catalog']
      AND NOT pg_catalog.has_function_privilege('iot_runtime',routine.oid,'EXECUTE')
      AND (
          SELECT pg_catalog.count(*)=1
          FROM pg_catalog.pg_trigger AS quota_trigger
          WHERE quota_trigger.tgrelid='public.ota_jobs'::regclass
            AND quota_trigger.tgfoid=routine.oid AND NOT quota_trigger.tgisinternal
            AND quota_trigger.tgname='tr_ota_workspace_quota_settlement'
            AND quota_trigger.tgtype=19 AND quota_trigger.tgenabled='O'
      )
      AND (
          SELECT pg_catalog.count(*)=1
          FROM pg_catalog.pg_trigger AS quota_trigger
          WHERE quota_trigger.tgrelid='public.ota_jobs'::regclass
            AND quota_trigger.tgfoid=routine.oid AND NOT quota_trigger.tgisinternal
            AND quota_trigger.tgname='tr_ota_workspace_quota_counter'
            AND quota_trigger.tgtype=13 AND quota_trigger.tgenabled='O'
      )
      AND (
          SELECT pg_catalog.count(*)=2
          FROM pg_catalog.pg_trigger AS quota_trigger
          WHERE quota_trigger.tgfoid=routine.oid AND NOT quota_trigger.tgisinternal
      )
)
AND NOT pg_catalog.has_column_privilege('iot_runtime','public.workspace_runtime_quotas','active_ota_jobs','UPDATE')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.workspace_runtime_quotas','UPDATE')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.workspace_runtime_quotas','TRUNCATE')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.ota_jobs','TRUNCATE')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.ota_jobs','INSERT')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.ota_jobs','UPDATE')
AND NOT pg_catalog.has_table_privilege('iot_runtime','public.ota_jobs','DELETE')
    THEN 'PASS:ota_counter_has_hardened_trigger_and_no_runtime_bypass'
    ELSE 'FAIL:ota_counter_has_hardened_trigger_and_no_runtime_bypass' END;

/* Hai partial unique index hiện hữu tiếp tục là rào cuối cho slot workspace và device. */
SELECT CASE WHEN count(*)=2
    THEN 'PASS:ota_active_unique_indexes_preserved'
    ELSE 'FAIL:ota_active_unique_indexes_preserved' END
FROM pg_catalog.pg_index AS index_definition
JOIN pg_catalog.pg_class AS index_relation ON index_relation.oid=index_definition.indexrelid
JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid=index_relation.relnamespace
WHERE namespace.nspname='public'
  AND index_relation.relname IN ('uq_ota_jobs_active_workspace','uq_ota_jobs_active_device')
  AND index_definition.indisunique
  AND index_definition.indpred IS NOT NULL;
