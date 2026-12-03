use serde_json::{Value, json};

use super::*;

/// Output: bản ghi heartbeat từ fixture hợp đồng v1.
fn fixture() -> Value {
    journal_fixture()[1].clone()
}

/// Output: prefix journal synthetic gồm OPEN, INGRESS và CLOSE.
fn journal_fixture() -> Vec<Value> {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../contracts/fixtures/messaging/authenticated-ingress.v1.json"
    ))
    .unwrap();
    fixture["replay"]["journal"].as_array().unwrap().clone()
}

/// Giữ nguyên binding/revision trong prefix, tách OPEN/CLOSE khỏi publish.
#[test]
fn lifecycle_records_match_frozen_prefix() {
    let journal = journal_fixture();
    let limit = NonZeroUsize::new(4096).unwrap();
    for (index, kind, revision) in [
        (0, LifecycleKind::Open, 10),
        (2, LifecycleKind::Close, 12),
        (3, LifecycleKind::Open, 13),
    ] {
        let raw = serde_json::to_vec(&journal[index]).unwrap();
        let record = LifecycleRecord::decode(&raw, limit).unwrap();
        assert!(record.kind == kind);
        assert_eq!(record.fence_revision.get(), revision);
        assert!(IngressRecord::decode(&raw, limit).is_err());
        let mut unexpected_boot = journal[index].clone();
        unexpected_boot["bootId"] = json!("synthetic");
        assert_eq!(
            LifecycleRecord::decode(&serde_json::to_vec(&unexpected_boot).unwrap(), limit).err(),
            Some(IngressRecordError::InvalidRecord)
        );
    }
    assert!(LifecycleRecord::decode(&serde_json::to_vec(&journal[1]).unwrap(), limit).is_err());
}

/// Param: value — bản ghi fixture, giải mã với giới hạn đủ cho bản ghi gốc.
fn decode(value: &Value) -> Result<IngressRecord, IngressRecordError> {
    IngressRecord::decode(
        &serde_json::to_vec(value).unwrap(),
        NonZeroUsize::new(4096).unwrap(),
    )
}

/// Kiểm tra khóa replay, payload và thời điểm gốc được giữ nguyên từ hợp đồng.
#[test]
fn preserves_frozen_record() {
    let record = decode(&fixture()).unwrap();
    assert!(record.topic == IngressTopic::Heartbeat);
    assert_eq!(record.key.sequence.get(), 11);
    assert_eq!(record.key.term.get(), 1);
    assert_eq!(record.binding.credential_generation.get(), 1);
    assert_eq!(record.payload, b"{}");
    assert_eq!(record.received_at.to_rfc3339(), "2026-12-03T00:00:00+00:00");
}

/// Kiểm tra topic khác thiết bị, sai chiều, sai QoS và retained bị từ chối.
#[test]
fn rejects_invalid_scope_and_delivery() {
    for (field, value, expected) in [
        (
            "topic",
            json!("iot/v1/devices/00000000-0000-4000-8000-000000000003/heartbeat"),
            IngressRecordError::InvalidTopic,
        ),
        (
            "topic",
            json!("iot/v1/devices/00000000-0000-4000-8000-000000000002/commands"),
            IngressRecordError::InvalidTopic,
        ),
        ("qos", json!(0), IngressRecordError::InvalidRecord),
        ("retain", json!(true), IngressRecordError::InvalidRecord),
        (
            "schemaVersion",
            json!(2),
            IngressRecordError::UnsupportedVersion,
        ),
        (
            "receivedAt",
            json!("2026-12-03T00:00:00.1234567Z"),
            IngressRecordError::InvalidRecord,
        ),
        (
            "payloadBase64",
            json!("e30"),
            IngressRecordError::InvalidRecord,
        ),
    ] {
        let mut record = fixture();
        record[field] = value;
        assert_eq!(decode(&record).err(), Some(expected), "{field}");
    }
}

/// Kiểm tra counter canonical, trường thừa/trùng, JSON escape và giới hạn byte.
#[test]
fn enforces_record_shape_and_budget() {
    for term in ["0", "01", "+1", "9223372036854775808"] {
        let mut record = fixture();
        record["recordKey"]["term"] = json!(term);
        assert_eq!(
            decode(&record).err(),
            Some(IngressRecordError::InvalidRecord)
        );
    }
    let wire = fixture().to_string().replace("INGRESS", r"\u0049NGRESS");
    let budget = NonZeroUsize::new(wire.len()).unwrap();
    assert!(IngressRecord::decode(wire.as_bytes(), budget).is_ok());
    let duplicate = wire.replacen('{', r#"{"qos":1,"#, 1);
    let mut extra = fixture();
    extra["unrecognized"] = json!(null);
    assert_eq!(
        decode(&extra).err(),
        Some(IngressRecordError::InvalidRecord)
    );
    let mut positional = fixture();
    positional["recordKey"] = json!([
        positional["recordKey"]["brokerSlot"],
        positional["recordKey"]["term"],
        positional["recordKey"]["incarnation"],
        positional["recordKey"]["sequence"]
    ]);
    assert_eq!(
        decode(&positional).err(),
        Some(IngressRecordError::InvalidRecord)
    );
    assert_eq!(
        IngressRecord::decode(duplicate.as_bytes(), NonZeroUsize::new(4096).unwrap()).err(),
        Some(IngressRecordError::InvalidRecord)
    );
    assert_eq!(
        IngressRecord::decode(wire.as_bytes(), NonZeroUsize::new(wire.len() - 1).unwrap()).err(),
        Some(IngressRecordError::RecordTooLarge)
    );
}
