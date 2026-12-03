-- Chỉ cài quyền và seed trên cluster disposable do runner M2 sở hữu.
BEGIN;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM iot_runtime;
-- Thu lại grant cấp cột của baseline trước khi kiểm đúng quyền tối thiểu của M2.
SELECT format(
    'REVOKE SELECT (%1$I), INSERT (%1$I), UPDATE (%1$I), REFERENCES (%1$I) ON %2$s FROM iot_runtime',
    a.attname, a.attrelid::regclass)
FROM pg_attribute AS a JOIN pg_class AS c ON c.oid = a.attrelid
WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r','p','v','f')
  AND a.attnum > 0 AND NOT a.attisdropped
  AND a.attacl IS NOT NULL
  AND EXISTS (SELECT 1 FROM aclexplode(a.attacl) AS acl WHERE acl.grantee = 'iot_runtime'::regrole)
\gexec
GRANT CONNECT ON DATABASE iot_platform_lab TO iot_runtime, iot_m2_observer;
GRANT USAGE ON SCHEMA public TO iot_runtime, iot_m2_observer;
-- Các UPDATE một cột dưới đây chỉ dùng để lấy row lock ở session và workspace fence.
GRANT SELECT (user_id,email_normalized,password_hash,account_status,must_change_password), UPDATE (user_id)
    ON public.users TO iot_runtime;
GRANT SELECT (session_id,user_id,token_digest,auth_context_id,limited,client_type,revoked_at,expires_at),
    UPDATE (session_id) ON public.sessions TO iot_runtime;
GRANT SELECT (user_id,display_timezone,revision) ON public.user_preferences TO iot_runtime;
GRANT SELECT (workspace_id,status,authorization_version), UPDATE (workspace_id)
    ON public.workspaces TO iot_runtime;
GRANT SELECT (workspace_id,user_id,status,role,authorization_version,current_grant_generation), UPDATE (user_id)
    ON public.memberships TO iot_runtime;
GRANT SELECT (workspace_id,user_id,grant_generation,revoked_at), UPDATE (user_id)
    ON public.membership_grants TO iot_runtime;
GRANT SELECT (workspace_id,invitation_id,email_normalized,email_digest,role,issued_at,expires_at,used_at,revoked_at,expired_at,revision),
    INSERT (workspace_id,invitation_id,token_digest,email_normalized,email_digest,role,issued_by_user_id,
        issuer_grant_generation,issuer_authorization_version,admission_generation,issued_at,expires_at),
    UPDATE (expired_at,revoked_at) ON public.workspace_invitations TO iot_runtime;
GRANT SELECT (workspace_id,email_digest,admission_generation), INSERT (workspace_id,email_digest,admission_generation),
    UPDATE (updated_at) ON public.membership_admission_fences TO iot_runtime;
GRANT SELECT (workspace_id,user_id,route_key,key_digest,request_digest,expires_at,state,response_status,sanitized_result),
    INSERT (workspace_id,idempotency_record_id,user_id,route_key,key_digest,request_digest,admitted_at,expires_at,state),
    UPDATE (request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
    ON public.workspace_idempotency_records TO iot_runtime;
GRANT INSERT (audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,resource_type,resource_id,
    correlation_id,occurred_at,reason_code,redacted_diff,client_type) ON public.audit_events TO iot_runtime;
GRANT SELECT (workspace_id,invitation_id,email_normalized,revision,used_at,expired_at,revoked_at)
    ON public.workspace_invitations TO iot_m2_observer;
GRANT SELECT (workspace_id,idempotency_record_id,route_key,response_status,state,sanitized_result)
    ON public.workspace_idempotency_records TO iot_m2_observer;
GRANT SELECT (workspace_id,event_type,resource_id,resource_type)
    ON public.audit_events TO iot_m2_observer;

SET LOCAL ROLE iot_migrator;
-- Owner seed session fixture; chỉ digest đi vào PostgreSQL.
INSERT INTO public.users(user_id,email_normalized,password_hash,account_status,must_change_password,activated_at,activation_provenance)
VALUES (:'admin',:'admin_email','invalid-test-verifier','ACTIVE',false,clock_timestamp(),'TEST_FIXTURE'),
       (:'member',:'member_email','invalid-test-verifier','ACTIVE',false,clock_timestamp(),'TEST_FIXTURE'),
       (:'foreign',:'foreign_email','invalid-test-verifier','ACTIVE',false,clock_timestamp(),'TEST_FIXTURE');
INSERT INTO public.sessions(session_id,user_id,token_digest,auth_context_id,limited,client_type,issued_at,expires_at)
VALUES (:'admin_session',:'admin',decode(:'admin_digest','hex'),:'admin_context',false,'ANDROID',now(),now()+interval '24 hours'),
       (:'member_session',:'member',decode(:'member_digest','hex'),:'member_context',false,'ANDROID',now(),now()+interval '24 hours'),
       (:'foreign_session',:'foreign',decode(:'foreign_digest','hex'),:'foreign_context',false,'ANDROID',now(),now()+interval '24 hours'),
       (:'web_session',:'admin',decode(:'web_digest','hex'),:'web_context',false,'WEB',now(),now()+interval '24 hours');
INSERT INTO public.workspaces(workspace_id,name,created_by_user_id)
VALUES (:'workspace','M2 fixture',:'admin'),(:'foreign_workspace','M2 foreign fixture',:'foreign');
INSERT INTO public.memberships(workspace_id,user_id,role,current_grant_generation)
VALUES (:'workspace',:'admin','ADMIN',1),(:'workspace',:'member','USER',1),(:'foreign_workspace',:'foreign','ADMIN',1);
INSERT INTO public.membership_grants(workspace_id,user_id,grant_generation)
VALUES (:'workspace',:'admin',1),(:'workspace',:'member',1),(:'foreign_workspace',:'foreign',1);
INSERT INTO public.workspace_runtime_quotas(workspace_id)
VALUES (:'workspace'),(:'foreign_workspace');

-- Ba nhánh CAS: USED, hết hạn theo clock và expiry đã ghi trước yêu cầu revoke.
INSERT INTO public.membership_admission_fences(workspace_id,email_digest,admission_generation)
VALUES (:'workspace',decode(repeat('11',32),'hex'),1),(:'workspace',decode(repeat('22',32),'hex'),1),
       (:'workspace',decode(repeat('66',32),'hex'),1);
INSERT INTO public.workspace_invitations(workspace_id,invitation_id,token_digest,email_normalized,email_digest,role,
    issued_by_user_id,issuer_grant_generation,issuer_authorization_version,admission_generation,issued_at,expires_at,used_at,expired_at)
VALUES (:'workspace',:'used_invite',decode(repeat('33',32),'hex'),:'used_email',decode(repeat('11',32),'hex'),'USER',
    :'admin',1,1,1,now()-interval '1 hour',now()+interval '23 hours',now(),NULL),
       (:'workspace',:'clock_invite',decode(repeat('44',32),'hex'),:'clock_email',decode(repeat('22',32),'hex'),'USER',
    :'admin',1,1,1,now()-interval '25 hours',now()-interval '1 hour',NULL,NULL),
       (:'workspace',:'materialized_invite',decode(repeat('77',32),'hex'),:'materialized_email',decode(repeat('66',32),'hex'),'USER',
    :'admin',1,1,1,now()-interval '25 hours',now()-interval '1 hour',NULL,now()-interval '30 minutes');
-- Cùng actor/key, chỉ INVITATION_CREATE_V1 phải đổi receipt khi request mới tới.
INSERT INTO public.workspace_idempotency_records(workspace_id,idempotency_record_id,user_id,route_key,
    key_digest,request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
VALUES (:'workspace',:'receipt',:'admin','INVITATION_CREATE_V1',decode(:'key_digest','hex'),
    decode(repeat('55',32),'hex'),now()-interval '25 hours',now()-interval '1 hour','COMPLETED',201,
    jsonb_build_object('workspaceId',:'workspace','invitationId',:'used_invite')),
       (:'workspace',:'other_receipt',:'admin','MEMBER_CREATE_V1',decode(:'key_digest','hex'),
    decode(repeat('55',32),'hex'),now()-interval '25 hours',now()-interval '1 hour','COMPLETED',201,
    jsonb_build_object('kind','fixture'));
COMMIT;
