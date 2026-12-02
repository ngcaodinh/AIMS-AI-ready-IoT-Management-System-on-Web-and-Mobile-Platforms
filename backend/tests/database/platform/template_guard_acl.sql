/* Kiểm publication bằng phiên runtime; runner luôn rollback fixture và quyền thử nghiệm. */
SET CONSTRAINTS ALL DEFERRED;

-- Nạp các dạng marker cũ chỉ trong fixture, rồi bật lại seal trước khi chuyển role.
ALTER TABLE public.template_versions DISABLE TRIGGER tr_publication_origin;
INSERT INTO public.template_versions(workspace_id, template_version_id, template_id, version_number,
    name, model, published_by_user_id, content_digest, publication_transaction_id, publication_cluster_id)
SELECT pg_temp.fixture_id(101), pg_temp.fixture_id(fixture.id), pg_temp.fixture_id(201), fixture.id,
    'Sealed', 'ESP32', pg_temp.fixture_id(1), decode(repeat('42',32),'hex'),
    fixture.marker, fixture.cluster
FROM (VALUES
    (223, NULL::xid8, NULL::bigint),
    (224, pg_current_xact_id(), (SELECT system_identifier # 1 FROM pg_control_system())),
    (225, '1'::xid8, (SELECT system_identifier FROM pg_control_system()))
) AS fixture(id, marker, cluster);
ALTER TABLE public.template_versions ENABLE TRIGGER tr_publication_origin;

-- Mô phỏng quyền writer và quyền đọc/gọi cho validator capability hiện có; giữ kín marker và guard.
GRANT INSERT (workspace_id, template_version_id, template_id, version_number, name, model,
              published_by_user_id, content_digest), SELECT (workspace_id, template_version_id)
    ON public.template_versions TO iot_runtime;
GRANT INSERT (workspace_id, template_version_id, stream_key, display_name, data_type, direction, channel_kind)
    ON public.datastream_definitions TO iot_runtime;
GRANT INSERT (workspace_id, template_version_id, stream_key, enum_value)
    ON public.datastream_enum_values TO iot_runtime;
GRANT INSERT (workspace_id, template_version_id, stream_key, command_type, safe_value)
    ON public.datastream_capabilities TO iot_runtime;

GRANT SELECT ON public.datastream_definitions, public.datastream_enum_values TO iot_runtime;
GRANT EXECUTE ON FUNCTION public.assert_stream_value(public.datastream_definitions, jsonb, boolean) TO iot_runtime;

-- Đổi cả session_user để PostgreSQL kiểm SET ROLE như phiên runtime độc lập.
SET SESSION AUTHORIZATION iot_runtime;
SAVEPOINT restricted_publish;
WITH published AS (
    INSERT INTO public.template_versions(workspace_id, template_version_id, template_id, version_number,
        name, model, published_by_user_id, content_digest)
    VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(226), pg_temp.fixture_id(201), 226,
        'Restricted', 'ESP32', pg_temp.fixture_id(1), decode(repeat('43',32),'hex'))
    RETURNING workspace_id, template_version_id
)
INSERT INTO public.datastream_definitions(workspace_id, template_version_id, stream_key, display_name,
    data_type, direction, channel_kind)
SELECT workspace_id, template_version_id, 'mode', 'Mode', 'ENUM', 'READ_WRITE', 'STATE' FROM published;

INSERT INTO public.datastream_enum_values(workspace_id, template_version_id, stream_key, enum_value)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(226), 'mode', '"off"');
INSERT INTO public.datastream_capabilities(workspace_id, template_version_id, stream_key, command_type, safe_value)
VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(226), 'mode', 'SET_VALUE', '"off"');
RELEASE SAVEPOINT restricted_publish;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT 'PASS:restricted_template_publish_all_children_cte_savepoint';

-- Dùng đúng SQLSTATE và tên constraint để phân biệt seal với lỗi FK hoặc quyền.
SELECT pg_temp.rejects('restricted_template_cross_workspace_sealed',
    $$INSERT INTO public.datastream_definitions(workspace_id, template_version_id, stream_key, display_name,
        data_type, direction, channel_kind)
    VALUES (pg_temp.fixture_id(102), pg_temp.fixture_id(226), 'late', 'Late', 'BOOLEAN', 'READ', 'STATE')$$,
    '23514', 'ck_published_child_sealed');
SELECT pg_temp.rejects(test_name,
    format($sql$INSERT INTO public.datastream_definitions(workspace_id, template_version_id, stream_key,
        display_name, data_type, direction, channel_kind)
    VALUES (pg_temp.fixture_id(101), pg_temp.fixture_id(%s), 'late', 'Late', 'BOOLEAN', 'READ', 'STATE')$sql$, id),
    '23514', 'ck_published_child_sealed')
FROM (VALUES ('restricted_template_legacy_null_sealed', 223),
             ('restricted_template_wrong_cluster_sealed', 224),
             ('restricted_template_prior_transaction_sealed', 225)) AS fixture(test_name, id);

SELECT pg_temp.rejects('restricted_template_marker_xid_read_denied',
    'SELECT publication_transaction_id FROM public.template_versions', '42501');
SELECT pg_temp.rejects('restricted_template_marker_cluster_read_denied',
    'SELECT publication_cluster_id FROM public.template_versions', '42501');
SELECT pg_temp.rejects('restricted_template_marker_write_denied',
    $$UPDATE public.template_versions SET publication_cluster_id = 0$$, '42501');
SELECT pg_temp.rejects('restricted_template_immutable_update_denied',
    $$UPDATE public.datastream_definitions SET display_name = 'Changed'$$, '42501');
SELECT pg_temp.rejects('restricted_template_immutable_delete_denied',
    'DELETE FROM public.datastream_enum_values', '42501');
SELECT pg_temp.rejects('restricted_template_direct_execute_denied',
    'SELECT public.enforce_template_published_child_insert()', '42501');
SELECT pg_temp.rejects('restricted_template_set_owner_denied',
    'SET ROLE iot_template_guard_owner', '42501');
RESET SESSION AUTHORIZATION;
