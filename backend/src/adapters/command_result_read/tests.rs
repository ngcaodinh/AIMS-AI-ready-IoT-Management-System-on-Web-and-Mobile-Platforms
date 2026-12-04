use serde_json::json;

use super::*;

/// Output: shape v1 đã freeze, chứa dữ liệu synthetic.
fn storage() -> Value {
    let document: Value = serde_json::from_str(include_str!(
        "../../../../contracts/fixtures/command/result-persistence.v1.json"
    ))
    .unwrap();
    document["storage"].clone()
}

/// Output: dữ kiện target chính xác cho fixture.
fn target() -> ResultTarget<'static> {
    ResultTarget {
        command: Uuid::from_u128(1),
        actuator_key: "fan",
        requested: &StreamValue::Boolean(true),
    }
}

/// Output: timestamp gốc và digest synthetic đọc từ receipt.
fn receipt(phase: &str) -> ReceiptMetadata<'_> {
    ReceiptMetadata {
        phase,
        received_at: "2026-09-22T03:00:10.427Z".parse().unwrap(),
        digest: &[7; 32],
    }
}

/// Kiểm accepted/timely/late, phase và timestamp gốc luôn độc lập appliedAt.
#[test]
fn reads_known_storage_shapes_without_inventing_result_facts() {
    let storage = storage();
    for (key, phase, class, with_report) in [
        (
            "acceptance",
            "ACCEPTED",
            ReceiptClassification::Accepted,
            false,
        ),
        (
            "timelySuccess",
            "SUCCEEDED",
            ReceiptClassification::TimelyTerminal,
            true,
        ),
        (
            "timelyFailure",
            "FAILED",
            ReceiptClassification::TimelyTerminal,
            true,
        ),
        (
            "lateReceipt",
            "SUCCEEDED",
            ReceiptClassification::LateTerminal,
            true,
        ),
    ] {
        let stored = StoredCommandResult::decode(
            storage[key].to_string().as_bytes(),
            receipt(phase),
            target(),
        )
        .unwrap();
        assert_eq!(stored.classification, class);
        assert_eq!(stored.received_at, receipt(phase).received_at);
        assert_eq!(stored.result.reported.is_some(), with_report);
        if key == "timelyFailure" {
            assert_eq!(stored.result.kind, ResultKind::Failed);
            assert!(stored.result.applied_at.is_none());
        }
    }
}

#[test]
fn storage_snapshot_preserves_wire_digest_and_null_optionals() {
    let wire = CommandResult::parse(br#"{"commandId":"00000000-0000-0000-0000-000000000001","state":"FAILED","resultCode":"READBACK_FAILED"}"#).unwrap();
    let (snapshot, digest) =
        encode_result_snapshot(&wire, ReceiptClassification::LateTerminal).unwrap();
    assert_eq!(digest, wire.body_hash().unwrap());
    assert_eq!(snapshot["result"]["reported"], Value::Null);
    assert_eq!(snapshot["result"]["appliedAt"], Value::Null);
    assert!(snapshot["result"].get("commandId").is_none());
    let restored = StoredCommandResult::decode(
        snapshot.to_string().as_bytes(),
        ReceiptMetadata {
            digest: &digest,
            ..receipt("FAILED")
        },
        target(),
    )
    .unwrap();
    assert_eq!(restored.classification, ReceiptClassification::LateTerminal);
    assert_eq!(restored.result.body_hash().unwrap(), digest);
    assert!(encode_result_snapshot(&wire, ReceiptClassification::Accepted).is_err());
}

/// Kiểm raw JSON, sai version/phase/actuator/value và digest ngắn không đi qua boundary.
#[test]
fn rejects_corrupt_or_misbound_receipts() {
    let storage = storage();
    let success = &storage["timelySuccess"];
    let valid = success.to_string();
    let duplicate = valid.replacen('{', r#"{"schemaVersion":1,"#, 1);
    for raw in [duplicate.as_bytes(), &[b' '; 4609][..]] {
        assert!(StoredCommandResult::decode(raw, receipt("SUCCEEDED"), target()).is_err());
    }
    assert!(StoredCommandResult::decode(valid.as_bytes(), receipt("FAILED"), target()).is_err());
    let short = ReceiptMetadata {
        digest: &[7; 31],
        ..receipt("SUCCEEDED")
    };
    assert!(StoredCommandResult::decode(valid.as_bytes(), short, target()).is_err());
    for (field, value) in [
        ("reported", json!({"other":true})),
        ("reported", json!({"fan":false})),
        ("reported", json!({"fan":"true"})),
        ("reported", json!({"fan":true,"other":true})),
        ("appliedAt", json!("2026-09-22T03:00:01Z")),
        ("resultCode", json!("READBACK_FAILED")),
    ] {
        let mut malformed = success.clone();
        malformed["result"][field] = value;
        assert!(
            StoredCommandResult::decode(
                malformed.to_string().as_bytes(),
                receipt("SUCCEEDED"),
                target()
            )
            .is_err()
        );
    }
    let mut wrong_version = success.clone();
    wrong_version["schemaVersion"] = json!(2);
    assert!(
        StoredCommandResult::decode(
            wrong_version.to_string().as_bytes(),
            receipt("SUCCEEDED"),
            target()
        )
        .is_err()
    );
    let mut missing = storage["acceptance"].clone();
    missing["result"]
        .as_object_mut()
        .unwrap()
        .remove("reported");
    assert!(
        StoredCommandResult::decode(
            missing.to_string().as_bytes(),
            receipt("ACCEPTED"),
            target()
        )
        .is_err()
    );
}

/// Một evidence join phải khớp body, original receivedAt và digest của receipt late.
#[test]
fn links_only_identical_late_evidence() {
    let storage = storage();
    let late = StoredCommandResult::decode(
        storage["lateReceipt"].to_string().as_bytes(),
        receipt("SUCCEEDED"),
        target(),
    )
    .unwrap();
    let raw = storage["lateEvidence"].to_string();
    assert_eq!(
        late.corroborate_late(raw.as_bytes(), late.received_at, &[7; 32]),
        Ok([7; 32])
    );
    assert!(
        late.corroborate_late(raw.as_bytes(), late.received_at, &[8; 32])
            .is_err()
    );
    assert!(
        late.corroborate_late(
            raw.as_bytes(),
            late.received_at + chrono::TimeDelta::microseconds(1),
            &[7; 32]
        )
        .is_err()
    );
    assert!(
        late.corroborate_late(
            storage["conflict"].to_string().as_bytes(),
            late.received_at,
            &[7; 32]
        )
        .is_err()
    );
    let mut mismatch = storage["lateEvidence"].clone();
    mismatch["result"]["reported"]["fan"] = json!(false);
    assert!(
        late.corroborate_late(mismatch.to_string().as_bytes(), late.received_at, &[7; 32])
            .is_err()
    );
    let timely = StoredCommandResult::decode(
        storage["timelySuccess"].to_string().as_bytes(),
        receipt("SUCCEEDED"),
        target(),
    )
    .unwrap();
    assert!(
        timely
            .corroborate_late(raw.as_bytes(), timely.received_at, &[7; 32])
            .is_err()
    );
}
