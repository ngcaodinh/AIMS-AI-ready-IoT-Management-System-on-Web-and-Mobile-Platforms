/* ACL riêng cho fixture PostgreSQL dùng một lần của FEAT012–013.
 * Trigger 0007 gọi hàm kiểm giá trị dưới quyền iot_runtime. Chỉ cho chạy
 * sau khi custodian đã dựng rollback guard của fixture; không cấp quyền bảng.
 */
BEGIN;

DO $fixture$
BEGIN
    IF current_database() <> 'iot_platform_lab' OR NOT EXISTS (
        SELECT FROM pg_catalog.pg_constraint
        WHERE conrelid = 'public.outbox_events'::regclass
          AND conname = 'fixture_deny_one_event'
          AND contype = 'c'
    ) OR NOT EXISTS (
        SELECT FROM pg_catalog.pg_roles AS runtime
        WHERE runtime.rolname = 'iot_runtime' AND runtime.rolcanlogin
          AND NOT (runtime.rolsuper OR runtime.rolcreaterole OR runtime.rolcreatedb
                   OR runtime.rolreplication OR runtime.rolbypassrls)
          AND NOT EXISTS (
              SELECT FROM pg_catalog.pg_auth_members WHERE member = runtime.oid
          )
    ) THEN
        RAISE EXCEPTION 'Telemetry ingest fixture ACL requires the disposable writer and rollback guard';
    END IF;
END;
$fixture$;

GRANT EXECUTE ON FUNCTION public.assert_stream_value(public.datastream_definitions, jsonb, boolean)
    TO iot_runtime;

DO $fixture$
BEGIN
    IF NOT pg_catalog.has_function_privilege(
        'iot_runtime', 'public.assert_stream_value(public.datastream_definitions,jsonb,boolean)', 'EXECUTE'
    ) THEN
        RAISE EXCEPTION 'Telemetry ingest fixture validator grant unavailable';
    END IF;
END;
$fixture$;

COMMIT;
