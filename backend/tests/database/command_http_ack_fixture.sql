-- Chỉ cài trên launcher disposable: adapter truyền session đã xác thực trong cùng transaction.
BEGIN;
SET ROLE iot_command_lab_owner;

-- Wrapper không cho role app tự chọn login hoặc đọc/chỉnh trực tiếp resolution và receipt.
CREATE FUNCTION command_lab.acknowledge_unknown_http(target_workspace uuid,actor_session uuid,
    target_command uuid,expected_revision bigint,key_digest bytea,request_digest bytea,note text,
    observation jsonb) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE WHEN session_user='iot_repository_probe' THEN
        command_lab.acknowledge_for_session(target_workspace,actor_session,target_command,
            expected_revision,key_digest,request_digest,note,observation)
    END
$$;
REVOKE ALL ON FUNCTION command_lab.acknowledge_unknown_http(uuid,uuid,uuid,bigint,bytea,bytea,text,jsonb)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION command_lab.acknowledge_unknown_http(uuid,uuid,uuid,bigint,bytea,bytea,text,jsonb)
    TO iot_repository_probe;
RESET ROLE;
COMMIT;
