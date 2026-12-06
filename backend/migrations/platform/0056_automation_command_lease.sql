/* Gắn intent Command automation với lease generation đã commit của ActionJob.
 * Row legacy giữ NULL và không đủ provenance để được final claim theo 2B.
 */
ALTER TABLE public.action_executions
    ADD COLUMN command_job_generation bigint CHECK (command_job_generation > 0),
    ADD CONSTRAINT ck_action_command_lease_has_intent CHECK (command_job_generation IS NULL OR command_id IS NOT NULL);

COMMENT ON COLUMN public.action_executions.command_job_generation IS
    'Generation của ActionJob khi commit Command intent; final claim chỉ nhận backlink và generation giống hệt.';
