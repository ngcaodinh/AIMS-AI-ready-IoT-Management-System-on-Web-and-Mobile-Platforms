/*
 * FEAT-TN-011 metadata CAS follows the immutable 0027 OTA quota migration.
 * Room/tags are cloud-owned metadata; runtime presence and heartbeat remain in device_runtime.
 * The API validates NFC/trim and per-field Unicode bounds before entering this transaction.
 * Runtime receives only the columns required for scoped CAS and a redacted event intent.
 */
ALTER TABLE public.devices
    ADD COLUMN room text,
    ADD COLUMN tags text[] NOT NULL DEFAULT ARRAY[]::text[];

ALTER TABLE public.devices
    ADD CONSTRAINT ck_device_room_length
        CHECK (room IS NULL OR char_length(room) <= 100),
    ADD CONSTRAINT ck_device_tags_shape
        CHECK (cardinality(tags) <= 10 AND array_position(tags, NULL::text) IS NULL);

COMMENT ON COLUMN public.devices.room IS
    'Cloud metadata room label; NULL means cleared/unassigned. PATCH normalizes NFC+trim and limits to100 Unicode code points. Does not represent device presence.';
COMMENT ON COLUMN public.devices.tags IS
    'Cloud metadata tags in caller-supplied order; empty array means cleared. PATCH normalizes NFC+trim, rejects normalized duplicates, and limits to10 tags of1..30 Unicode code points.';

/*
 * Preserve a narrow writer contract: the CAS predicate reads its scoped metadata snapshot,
 * then may update only editable metadata and its metadata revision/time. No identity, lifecycle,
 * template pin, firmware or runtime/presence column receives UPDATE authority.
 */
REVOKE UPDATE ON TABLE public.devices FROM PUBLIC, iot_runtime;
GRANT SELECT(workspace_id, device_id, owner_user_id, template_version_id, name, room, tags,
             lifecycle_status, revision, updated_at)
    ON TABLE public.devices TO iot_runtime;
GRANT UPDATE(name, room, tags, revision, updated_at)
    ON TABLE public.devices TO iot_runtime;

/* Audit INSERT is already column-allowlisted by 0014; grant only the durable intent columns here.
 * No outbox consumption is created: FEAT-TN-067 owns delivery/consumer admission separately.
 */
REVOKE INSERT ON TABLE public.outbox_events FROM PUBLIC, iot_runtime;
GRANT INSERT(outbox_event_id, workspace_id, event_key, event_type,
             payload_schema_version, payload, created_at)
    ON TABLE public.outbox_events TO iot_runtime;
