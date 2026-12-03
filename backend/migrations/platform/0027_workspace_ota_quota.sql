/* FEAT-TN-065-B: lưu bộ đếm OTA theo workspace và đồng bộ với ledger ota_jobs.
 * Khóa workspace, quota, execution và OTA trong transaction migration; runner giới hạn chờ khóa5s và chạy30s.
 * Backfill chỉ sửa active_ota_jobs, giữ active_execution_count/revision cũ; workspace thiếu quota chỉ được tạo khi có OTA chưa settle.
 * Trigger SECURITY DEFINER giữ counter cùng transaction; không cấp writer, quyền EXECUTE hoặc quyền quota mới cho runtime.
 */
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='30s';

/* Chặn admission, settlement và thay đổi quota trong lúc đếm ledger và cài trigger; timeout sẽ rollback toàn migration. */
LOCK TABLE public.workspaces,public.workspace_runtime_quotas,public.rule_executions,public.ota_jobs
IN SHARE ROW EXCLUSIVE MODE;

/* Partial unique index là rào admission cuối; phát hiện dữ liệu vượt một slot trước khi ghi projection. */
DO $$
BEGIN
    IF EXISTS(
        SELECT job.workspace_id
        FROM public.ota_jobs AS job
        WHERE job.settled_at IS NULL
        GROUP BY job.workspace_id
        HAVING pg_catalog.count(*)>1
    ) THEN
        RAISE EXCEPTION 'Active OTA ledger exceeds workspace quota'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;
END
$$;

ALTER TABLE public.workspace_runtime_quotas
    ADD COLUMN active_ota_jobs integer NOT NULL DEFAULT 0
        CONSTRAINT ck_workspace_runtime_quotas_active_ota_jobs CHECK(active_ota_jobs BETWEEN 0 AND 1);

/* Cập nhật riêng trường OTA; không làm thay đổi counter execution hoặc revision lịch sử. */
UPDATE public.workspace_runtime_quotas AS quota
SET active_ota_jobs=slots.active_ota_jobs
FROM (
    SELECT job.workspace_id,pg_catalog.count(*)::integer AS active_ota_jobs
    FROM public.ota_jobs AS job
    WHERE job.settled_at IS NULL
    GROUP BY job.workspace_id
) AS slots
WHERE quota.workspace_id=slots.workspace_id
  AND quota.active_ota_jobs<>slots.active_ota_jobs;

/* Chỉ ghi nhận workspace có OTA chưa settle nhưng thiếu hàng quota; legacy workspace rỗng vẫn không bị auto-seed. */
CREATE TEMP TABLE ota_quota_backfill_scope ON COMMIT DROP AS
SELECT slots.workspace_id,slots.active_ota_jobs
FROM (
    SELECT job.workspace_id,pg_catalog.count(*)::integer AS active_ota_jobs
    FROM public.ota_jobs AS job
    WHERE job.settled_at IS NULL
    GROUP BY job.workspace_id
) AS slots
LEFT JOIN public.workspace_runtime_quotas AS quota ON quota.workspace_id=slots.workspace_id
WHERE quota.workspace_id IS NULL;

/* Không cắt cụt quota execution khi phải khởi tạo hàng thiếu từ ledger RUNNING/WAITING. */
DO $$
BEGIN
    IF EXISTS(
        SELECT scope.workspace_id
        FROM pg_temp.ota_quota_backfill_scope AS scope
        JOIN public.rule_executions AS execution ON execution.workspace_id=scope.workspace_id
        WHERE execution.state IN ('RUNNING','WAITING')
        GROUP BY scope.workspace_id
        HAVING pg_catalog.count(*)>10
    ) THEN
        RAISE EXCEPTION 'Execution ledger exceeds workspace quota while rebuilding OTA projection'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;
END
$$;

/* Hàng mới phản ánh cả hai ledger ở revision1; không thay counter của quota row đã tồn tại. */
INSERT INTO public.workspace_runtime_quotas(workspace_id,active_execution_count,active_ota_jobs,revision)
SELECT scope.workspace_id,COALESCE(executions.active_execution_count,0)::integer,
       scope.active_ota_jobs,1
FROM pg_temp.ota_quota_backfill_scope AS scope
LEFT JOIN (
    SELECT execution.workspace_id,pg_catalog.count(*) AS active_execution_count
    FROM public.rule_executions AS execution
    WHERE execution.state IN ('RUNNING','WAITING')
    GROUP BY execution.workspace_id
) AS executions ON executions.workspace_id=scope.workspace_id
ON CONFLICT(workspace_id) DO NOTHING;

/* Fail closed nếu counter OTA hoặc quota row mới không khớp ledger tại thời điểm migration bị khóa. */
DO $$
BEGIN
    IF EXISTS(
        SELECT quota.workspace_id
        FROM public.workspace_runtime_quotas AS quota
        WHERE quota.active_ota_jobs<>(
            SELECT pg_catalog.count(*)::integer
            FROM public.ota_jobs AS job
            WHERE job.workspace_id=quota.workspace_id AND job.settled_at IS NULL
        )
    ) THEN
        RAISE EXCEPTION 'OTA quota projection does not match active job ledger'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    IF EXISTS(
        SELECT scope.workspace_id
        FROM pg_temp.ota_quota_backfill_scope AS scope
        JOIN public.workspace_runtime_quotas AS quota ON quota.workspace_id=scope.workspace_id
        LEFT JOIN (
            SELECT execution.workspace_id,pg_catalog.count(*) AS active_execution_count
            FROM public.rule_executions AS execution
            WHERE execution.state IN ('RUNNING','WAITING')
            GROUP BY execution.workspace_id
        ) AS executions ON executions.workspace_id=scope.workspace_id
        WHERE quota.active_ota_jobs<>scope.active_ota_jobs
           OR quota.active_execution_count<>COALESCE(executions.active_execution_count,0)
           OR quota.revision<>1
    ) THEN
        RAISE EXCEPTION 'Rebuilt workspace quota does not match both runtime ledgers'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;
END
$$;

COMMENT ON TABLE public.workspace_runtime_quotas IS
    'Projection đếm execution đang chiếm quota và OTA job chưa settled theo workspace. Counter được đối soát từ rule_executions và ota_jobs; không thay thế hai ledger.';
COMMENT ON COLUMN public.workspace_runtime_quotas.active_ota_jobs IS
    'Projection số OTA job chưa settled của workspace, miền 0..1; RECOVERY_REQUIRED vẫn chiếm slot cho tới settlement.';

/*
 * Duy trì projection OTA cùng ledger để admission và terminal settlement là một thay đổi nguyên tử.
 * Input: OLD/NEW là hàng ota_jobs trước settlement hoặc sau admission/xóa trong statement hiện tại.
 * Output: NEW cho BEFORE settlement; NULL cho AFTER admission/xóa.
 * Errors: 23514 nếu workspace fence, hàng quota hoặc occupancy trước mutation thiếu/lệch; delete active bị từ chối.
 * Side effects: tái dựng quota thiếu từ ledger execution, cập nhật active_ota_jobs và revision cùng transaction.
 */
CREATE FUNCTION public.maintain_ota_workspace_quota()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=pg_catalog
AS $$
DECLARE
    selected_workspace uuid;
    active_delta integer:=0;
    active_ledger_count bigint;
    expected_previous_count bigint;
    active_execution_count bigint;
    stored_active_count integer;
    updated_workspace uuid;
BEGIN
    IF TG_OP='DELETE' THEN
        IF OLD.settled_at IS NULL THEN
            RAISE EXCEPTION 'Unsettled OTA job cannot be deleted'
                USING ERRCODE='23514',CONSTRAINT='ck_ota_active_slot_retention';
        END IF;
        RETURN NULL;
    ELSIF TG_OP='INSERT' THEN
        IF NEW.settled_at IS NOT NULL THEN
            RETURN NULL;
        END IF;
        selected_workspace:=NEW.workspace_id;
        active_delta:=1;
    ELSIF TG_OP='UPDATE' THEN
        IF TG_WHEN<>'BEFORE' THEN
            RAISE EXCEPTION 'OTA settlement accounting must precede ledger mutation'
                USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
        END IF;
        IF OLD.settled_at IS NULL AND NEW.settled_at IS NOT NULL THEN
            selected_workspace:=OLD.workspace_id;
            active_delta:=-1;
        ELSE
            RETURN NEW;
        END IF;
    ELSE
        RETURN NULL;
    END IF;

    /* Cùng fence workspace với execution admission để dựng quota thiếu mà không làm mất reservation đang chạy. */
    UPDATE public.workspaces AS workspace
    SET authorization_version=workspace.authorization_version
    WHERE workspace.workspace_id=selected_workspace;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'OTA quota workspace does not exist'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    /* BEFORE settlement thấy occupancy cũ; AFTER admission chỉ tăng sau khi INSERT thành công. */
    SELECT pg_catalog.count(*) INTO active_ledger_count
    FROM public.ota_jobs AS job
    WHERE job.workspace_id=selected_workspace AND job.settled_at IS NULL;
    IF TG_OP='UPDATE' THEN
        expected_previous_count:=active_ledger_count;
    ELSE
        expected_previous_count:=active_ledger_count-active_delta;
    END IF;
    IF active_ledger_count NOT BETWEEN 0 AND 1 OR expected_previous_count NOT BETWEEN 0 AND 1 THEN
        RAISE EXCEPTION 'Active OTA ledger is outside the one-slot invariant'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    SELECT quota.active_ota_jobs INTO stored_active_count
    FROM public.workspace_runtime_quotas AS quota
    WHERE quota.workspace_id=selected_workspace
    FOR UPDATE;

    IF NOT FOUND THEN
        IF active_delta<>1 OR expected_previous_count<>0 THEN
            RAISE EXCEPTION 'OTA settlement requires an existing quota row'
                USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
        END IF;

        SELECT pg_catalog.count(*) INTO active_execution_count
        FROM public.rule_executions AS execution
        WHERE execution.workspace_id=selected_workspace AND execution.state IN ('RUNNING','WAITING');
        IF active_execution_count NOT BETWEEN 0 AND 10 THEN
            RAISE EXCEPTION 'Execution ledger is outside its workspace quota while rebuilding OTA projection'
                USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
        END IF;

        INSERT INTO public.workspace_runtime_quotas(workspace_id,active_execution_count,active_ota_jobs,revision)
        VALUES(selected_workspace,active_execution_count::integer,0,1)
        ON CONFLICT(workspace_id) DO NOTHING;

        SELECT quota.active_ota_jobs INTO stored_active_count
        FROM public.workspace_runtime_quotas AS quota
        WHERE quota.workspace_id=selected_workspace
        FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'OTA quota row could not be initialized'
                USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
        END IF;
    END IF;

    IF stored_active_count<>expected_previous_count THEN
        RAISE EXCEPTION 'OTA quota counter does not match prior ledger occupancy'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    IF stored_active_count+active_delta NOT BETWEEN 0 AND 1 THEN
        RAISE EXCEPTION 'OTA quota counter would exceed its workspace limit'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    UPDATE public.workspace_runtime_quotas AS quota
    SET active_ota_jobs=stored_active_count+active_delta,revision=quota.revision+1
    WHERE quota.workspace_id=selected_workspace AND quota.active_ota_jobs=stored_active_count
    RETURNING quota.workspace_id INTO updated_workspace;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'OTA quota row changed during ledger transition'
            USING ERRCODE='23514',CONSTRAINT='ck_workspace_ota_quota_drift';
    END IF;

    IF TG_OP='UPDATE' THEN
        RETURN NEW;
    END IF;
    RETURN NULL;
END
$$;

COMMENT ON FUNCTION public.maintain_ota_workspace_quota() IS
    'Giữ active_ota_jobs đồng bộ với ota_jobs theo settled_at; settlement kiểm occupancy trước UPDATE, admission chỉ tăng sau INSERT thành công; RECOVERY_REQUIRED vẫn giữ slot.';

/* Settlement kiểm occupancy trước UPDATE; admission chạy AFTER để lỗi/ON CONFLICT không giữ slot. Caller vẫn khóa Workspace/quota trước Device/job theo FEAT-054. */
CREATE TRIGGER tr_ota_workspace_quota_settlement
BEFORE UPDATE ON public.ota_jobs
FOR EACH ROW EXECUTE FUNCTION public.maintain_ota_workspace_quota();
COMMENT ON TRIGGER tr_ota_workspace_quota_settlement ON public.ota_jobs IS
    'Kiểm ledger trước settlement và nhả đúng một lần; UPDATE quay lui nếu mutation tiếp theo trong statement thất bại.';

CREATE TRIGGER tr_ota_workspace_quota_counter
AFTER INSERT OR DELETE ON public.ota_jobs
FOR EACH ROW EXECUTE FUNCTION public.maintain_ota_workspace_quota();
COMMENT ON TRIGGER tr_ota_workspace_quota_counter ON public.ota_jobs IS
    'Ghi nhận admission chỉ sau INSERT thành công; giữ RECOVERY_REQUIRED chiếm slot và từ chối xóa job chưa settled.';

/* Không để runtime gọi trực tiếp hàm definer, sửa projection hoặc bỏ qua row trigger bằng TRUNCATE. */
REVOKE ALL ON FUNCTION public.maintain_ota_workspace_quota() FROM PUBLIC,iot_runtime;
REVOKE UPDATE (active_ota_jobs) ON TABLE public.workspace_runtime_quotas FROM PUBLIC,iot_runtime;
REVOKE TRUNCATE ON TABLE public.workspace_runtime_quotas,public.ota_jobs FROM PUBLIC,iot_runtime;
