/* Ghi marker synthetic theo cùng workspace/Device/runtime lock của công bố telemetry.
 * Runner thay các marker bằng literal số và boolean cố định của fixture.
 */
DO $$
DECLARE
    scope CONSTANT uuid := '00000000-0000-0000-0000-000000000101';
    device CONSTANT uuid := '00000000-0000-0000-0000-000000000301';
    pin CONSTANT uuid := '00000000-0000-0000-0000-000000000211';
    sequence CONSTANT bigint := FIXTURE_SEQUENCE;
    good CONSTANT boolean := FIXTURE_GOOD;
    envelope CONSTANT uuid := ('00000000-0000-0000-0000-'||lpad((600+sequence)::text,12,'0'))::uuid;
    instant timestamptz;
    literal double precision;
BEGIN
    PERFORM 1 FROM workspaces WHERE workspace_id=scope FOR UPDATE;
    PERFORM 1 FROM devices WHERE workspace_id=scope AND device_id=device FOR UPDATE;
    UPDATE device_runtime SET ingestion_sequence=sequence WHERE workspace_id=scope AND device_id=device;
    instant := clock_timestamp();
    literal := CASE WHEN good THEN FIXTURE_VALUE END;
    INSERT INTO telemetry_receipts(workspace_id,device_id,boot_id,message_id,source_sequence,payload_digest,
                                   first_received_at,ingestion_sequence)
    VALUES(scope,device,'synthetic-rule-boot',sequence::text,sequence,decode(repeat('04',32),'hex'),instant,sequence);
    INSERT INTO telemetry_envelopes(workspace_id,envelope_id,device_id,boot_id,message_id,observed_at,received_at,
                                    effective_at,time_basis,ingestion_sequence,point_count)
    VALUES(scope,envelope,device,'synthetic-rule-boot',sequence::text,instant,instant,instant,'DEVICE',sequence,1);
    INSERT INTO telemetry_points(workspace_id,envelope_id,point_index,device_id,stream_key,observed_at,event_at,quality,value_type,numeric_value)
    VALUES(scope,envelope,0,device,'temperature',instant,instant,CASE WHEN good THEN 'GOOD' ELSE 'NULL' END,'NUMBER',literal);
    INSERT INTO device_latest_values(workspace_id,device_id,template_version_id,stream_key,latest_marker_sequence,latest_received_at,
                                     latest_value,rule_eligible_marker_sequence,rule_value,eligibility_reason)
    VALUES(scope,device,pin,'temperature',sequence,instant,to_jsonb(literal),CASE WHEN good THEN sequence END,
           to_jsonb(literal),CASE WHEN good THEN 'ELIGIBLE' ELSE 'NULL' END)
    ON CONFLICT(workspace_id,device_id,stream_key) DO UPDATE SET
        latest_marker_sequence=excluded.latest_marker_sequence,latest_received_at=excluded.latest_received_at,
        latest_value=excluded.latest_value,rule_eligible_marker_sequence=excluded.rule_eligible_marker_sequence,
        rule_value=excluded.rule_value,eligibility_reason=excluded.eligibility_reason;
END $$;
