/* Policy inspection tái áp sau clean build; chạy bởi schema owner, không tạo hoặc nâng role.
 * Cấp từng cột để credential/verifier/proof/ciphertext không bị đọc qua SELECT *.
 * History view có security_invoker; cùng policy cột như bảng nguồn, không mở đường đọc thay thế.
 */
GRANT USAGE ON SCHEMA public,migration_control TO iot_dbeaver_reader;
REVOKE ALL ON ALL TABLES IN SCHEMA public,migration_control FROM iot_dbeaver_reader;
-- Migrator chỉ thu hồi quyền trên hàm mình sở hữu; với owner riêng phải kiểm ACL hiệu lực.
DO $$
DECLARE routine record;
BEGIN
 FOR routine IN
   SELECT procedure.oid::regprocedure AS signature, procedure.proowner=current_user::regrole AS owned
   FROM pg_catalog.pg_proc AS procedure
   WHERE procedure.pronamespace = 'public'::regnamespace AND procedure.prokind IN ('f', 'w', 'a')
 LOOP
   IF routine.owned THEN
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM iot_dbeaver_reader', routine.signature);
   ELSIF pg_catalog.has_function_privilege('iot_dbeaver_reader',routine.signature,'EXECUTE') THEN
    RAISE EXCEPTION 'Inspection reader can execute a separately owned function: %', routine.signature;
   END IF;
 END LOOP;
END $$;
DO $$ DECLARE relation_row record; safe_columns text; protected_columns text; BEGIN
 FOR relation_row IN SELECT namespace.nspname AS schema_name,relation.relname AS relation_name
   FROM pg_class relation JOIN pg_namespace namespace ON namespace.oid=relation.relnamespace
   WHERE namespace.nspname IN ('public','migration_control') AND relation.relkind IN ('r','p','v')
   ORDER BY namespace.nspname,relation.relname LOOP
  -- REVOKE theo bảng không gỡ grant cấp cột còn sót từ snapshot hoặc lần chạy trước.
  SELECT string_agg(quote_ident(column_name),',' ORDER BY ordinal_position) INTO protected_columns
  FROM information_schema.columns
  WHERE table_schema=relation_row.schema_name AND table_name=relation_row.relation_name
    AND (column_name IN ('last_request_digest','active_session_id_snapshot')
      OR (relation_row.schema_name='public'
        AND (relation_row.relation_name='command_final_attempts'
          OR (relation_row.relation_name='command_resolutions' AND column_name='resolution_reason')
          OR (relation_row.relation_name='device_operations' AND column_name='private_reason'))));
  IF protected_columns IS NOT NULL THEN
   EXECUTE format('REVOKE SELECT (%s) ON TABLE %I.%I FROM iot_dbeaver_reader',
       protected_columns,relation_row.schema_name,relation_row.relation_name);
  END IF;
  SELECT string_agg(quote_ident(column_name),',' ORDER BY ordinal_position) INTO safe_columns
  FROM information_schema.columns
  WHERE table_schema=relation_row.schema_name AND table_name=relation_row.relation_name
    AND column_name !~ '(password|verifier|token_digest|ticket_digest|proof_digest|ciphertext|raw_body|sanitized_result)'
    -- Receipt HMAC và snapshot phiên chỉ dùng ở đường ghi/dispatch, không cấp cho role inspection.
    AND column_name NOT IN ('last_request_digest','active_session_id_snapshot')

    AND NOT (relation_row.schema_name='public' AND relation_row.relation_name='command_resolutions'
      AND column_name='resolution_reason')
    AND NOT (relation_row.schema_name='public' AND relation_row.relation_name='device_operations'
      AND column_name='private_reason');
  IF relation_row.schema_name='public' AND relation_row.relation_name='command_final_attempts' THEN
   CONTINUE;
  END IF;
  IF safe_columns IS NOT NULL THEN
   EXECUTE format('GRANT SELECT (%s) ON TABLE %I.%I TO iot_dbeaver_reader',safe_columns,relation_row.schema_name,relation_row.relation_name);
  END IF;
 END LOOP;
END $$;
