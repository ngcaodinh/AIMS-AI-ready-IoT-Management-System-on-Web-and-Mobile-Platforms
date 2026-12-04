//! Vector tổng hợp cho canonical AAD và recovery; assertion bí mật chỉ dùng boolean.

use super::*;

/// Tạo ngữ cảnh giả có deadline chính xác đến micro giây, không cần DB hay khóa deployment.
fn context() -> EscrowContext {
    EscrowContext {
        workspace_id: Uuid::from_u128(1),
        device_id: Uuid::from_u128(2),
        operation_id: Uuid::from_u128(3),
        credential_id: Uuid::from_u128(4),
        generation: 7,
        delivery_mode: DeliveryMode::UsbOneTime,
        actor_id: Uuid::from_u128(5),
        enrollment_id: None,
        expires_at: "2026-12-03T21:00:00.123456Z".parse().unwrap(),
    }
}

/// Param: version — phiên bản khóa fixture khác nhau để kiểm chọn đúng key và fail-closed.
fn version(version: u32) -> NonZeroU32 {
    NonZeroU32::new(version).unwrap()
}

#[test]
/// Kiểm mảng AAD đúng thứ tự/biểu diễn bên CRED-2 cho cả USB và BLE.
fn canonical_aad_uses_exact_v1_metadata() {
    let mut context = context();
    let expected = concat!(
        r#"["aims/credential-escrow/v1","00000000-0000-0000-0000-000000000001","#,
        r#""00000000-0000-0000-0000-000000000002","00000000-0000-0000-0000-000000000003","#,
        r#""00000000-0000-0000-0000-000000000004","7","USB_ONE_TIME","#,
        r#""00000000-0000-0000-0000-000000000005",null,"2026-12-03T21:00:00.123456Z"]"#,
    );
    assert_eq!(context.aad().unwrap(), expected.as_bytes());
    context.delivery_mode = DeliveryMode::EnrollmentBle;
    context.enrollment_id = Some(Uuid::from_u128(6));
    let expected = expected
        .replace("USB_ONE_TIME", "ENROLLMENT_BLE")
        .replace("null", r#""00000000-0000-0000-0000-000000000006""#);
    assert_eq!(context.aad().unwrap(), expected.as_bytes());
}

#[test]
/// Chặn mọi ngữ cảnh không thể encode lossless, kể cả thiếu binding enrollment.
fn rejects_noncanonical_context() {
    let canonical = context();
    let invalid = [
        EscrowContext {
            generation: 0,
            ..canonical.clone()
        },
        EscrowContext {
            expires_at: "2026-12-03T21:00:00.123456789Z".parse().unwrap(),
            ..canonical.clone()
        },
        EscrowContext {
            enrollment_id: Some(Uuid::from_u128(6)),
            ..canonical.clone()
        },
        EscrowContext {
            delivery_mode: DeliveryMode::EnrollmentBle,
            ..canonical.clone()
        },
        EscrowContext {
            delivery_mode: DeliveryMode::EnrollmentBle,
            enrollment_id: Some(Uuid::nil()),
            ..canonical.clone()
        },
    ];
    for context in invalid {
        assert!(matches!(context.aad(), Err(EscrowError::InvalidContext)));
    }
}

#[test]
/// Xác thực tất cả trường nghiệp vụ, salt/nonce/tag và khóa; không in plaintext khi assertion thất bại.
fn binds_ciphertext_to_operation_context() {
    let canonical = context();
    let vault = EscrowKeyring::new(version(1), Zeroizing::new([7; 32]), BTreeMap::new()).unwrap();
    let input = b"synthetic fixture bytes";
    let mut sealed = vault.seal(&canonical, input).unwrap();
    assert!(
        vault
            .open(&canonical, &sealed)
            .is_ok_and(|opened| opened.as_slice() == input)
    );
    let altered = [
        EscrowContext {
            workspace_id: Uuid::from_u128(8),
            ..canonical.clone()
        },
        EscrowContext {
            device_id: Uuid::from_u128(8),
            ..canonical.clone()
        },
        EscrowContext {
            operation_id: Uuid::from_u128(8),
            ..canonical.clone()
        },
        EscrowContext {
            credential_id: Uuid::from_u128(8),
            ..canonical.clone()
        },
        EscrowContext {
            generation: 8,
            ..canonical.clone()
        },
        EscrowContext {
            actor_id: Uuid::from_u128(8),
            ..canonical.clone()
        },
        EscrowContext {
            delivery_mode: DeliveryMode::EnrollmentBle,
            enrollment_id: Some(Uuid::from_u128(8)),
            ..canonical.clone()
        },
        EscrowContext {
            expires_at: "2026-12-03T21:00:00.123457Z".parse().unwrap(),
            ..canonical.clone()
        },
    ];
    for context in altered {
        assert!(matches!(
            vault.open(&context, &sealed),
            Err(EscrowError::CryptoFailure)
        ));
    }
    sealed.salt[0] ^= 1;
    assert!(matches!(
        vault.open(&canonical, &sealed),
        Err(EscrowError::CryptoFailure)
    ));
    sealed.salt[0] ^= 1;
    sealed.nonce[0] ^= 1;
    assert!(matches!(
        vault.open(&canonical, &sealed),
        Err(EscrowError::CryptoFailure)
    ));
    sealed.nonce[0] ^= 1;
    let last = sealed.ciphertext_and_tag.last_mut().unwrap();
    *last ^= 1;
    assert!(matches!(
        vault.open(&canonical, &sealed),
        Err(EscrowError::CryptoFailure)
    ));
}

#[test]
/// Kiểm retry dùng entropy mới, rotation mở bằng đúng version và từ chối version đã retire.
fn rotation_grants_open_only_and_never_falls_back() {
    let context = context();
    let original =
        EscrowKeyring::new(version(1), Zeroizing::new([7; 32]), BTreeMap::new()).unwrap();
    let mut first = original.seal(&context, b"test bytes").unwrap();
    let retry = original.seal(&context, b"test bytes").unwrap();
    assert!(first.salt != retry.salt && first.nonce != retry.nonce);
    let rotated = EscrowKeyring::new(
        version(2),
        Zeroizing::new([8; 32]),
        BTreeMap::from([(version(1), Zeroizing::new([7; 32]))]),
    )
    .unwrap();
    assert!(
        rotated
            .open(&context, &first)
            .is_ok_and(|opened| opened.as_slice() == b"test bytes")
    );
    assert_eq!(
        rotated.seal(&context, b"test bytes").unwrap().key_version,
        version(2)
    );
    let retired = EscrowKeyring::new(version(2), Zeroizing::new([8; 32]), BTreeMap::new()).unwrap();
    assert!(matches!(
        retired.open(&context, &first),
        Err(EscrowError::KeyUnavailable)
    ));
    first.key_version = version(2);
    assert!(matches!(
        rotated.open(&context, &first),
        Err(EscrowError::CryptoFailure)
    ));
    assert!(matches!(
        EscrowKeyring::new(
            version(2),
            Zeroizing::new([8; 32]),
            BTreeMap::from([(version(2), Zeroizing::new([7; 32]))]),
        ),
        Err(EscrowError::InvalidKeyVersions)
    ));
}
