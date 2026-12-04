//! Guard FEAT039 trên bằng chứng broker và consumer đã xác thực.

use std::num::{NonZeroU32, NonZeroU64};

use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

/// Chuẩn hóa reason được lưu riêng trong operation protected.
pub fn suspend_reason(raw: &str) -> Option<String> {
    let reason: String = raw.trim().nfc().collect();
    let count = reason.chars().count();
    (count > 0 && count <= 500 && !reason.contains('\0')).then_some(reason)
}

/// Identity immutable của một lần thực thi revoke dưới fence đã đóng.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RevocationTarget {
    pub workspace: Uuid,
    pub device: Uuid,
    pub operation: Uuid,
    pub credential: Uuid,
    pub generation: NonZeroU64,
    pub attempt: NonZeroU32,
    pub broker_slot: String,
    pub slot_term: NonZeroU64,
    pub broker_incarnation: Uuid,
    pub connection: Uuid,
    pub fence_revision: NonZeroU64,
}

/// Chỉ adapter broker có thẩm quyền được hydrate các kết quả readback này.
pub struct BrokerRevocationReadback<'a> {
    pub target: &'a RevocationTarget,
    pub identity_disabled: bool,
    pub acl_disabled: bool,
    pub disconnected: bool,
    pub reconnect_denied: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RevocationSettlement {
    Pending,
    ReconcileStale,
    Confirmed,
}

/**
 * Quyết định revoke theo target hiện tại đọc dưới Device fence.
 * Input: broker readback đã xác thực và identity của receipt consumer durable (nếu có).
 * Output: giữ pending khi bằng chứng thiếu, yêu cầu đối soát khi callback sai target.
 */
#[must_use]
pub fn settle_revocation(
    current: &RevocationTarget,
    broker: Option<&BrokerRevocationReadback<'_>>,
    durable_consumer_target: Option<&RevocationTarget>,
) -> RevocationSettlement {
    if broker.is_some_and(|proof| proof.target != current)
        || durable_consumer_target.is_some_and(|target| target != current)
    {
        return RevocationSettlement::ReconcileStale;
    }
    if durable_consumer_target.is_some()
        && broker.is_some_and(|proof| {
            proof.identity_disabled
                && proof.acl_disabled
                && proof.disconnected
                && proof.reconnect_denied
        })
    {
        RevocationSettlement::Confirmed
    } else {
        RevocationSettlement::Pending
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Kiểm mất receipt, readback một phần, sai generation/fence và đúng target.
    #[test]
    fn completion_requires_both_current_proofs() {
        let current = RevocationTarget {
            workspace: Uuid::from_u128(1),
            device: Uuid::from_u128(2),
            operation: Uuid::from_u128(3),
            credential: Uuid::from_u128(4),
            generation: NonZeroU64::new(1).unwrap(),
            attempt: NonZeroU32::new(1).unwrap(),
            broker_slot: "synthetic-slot".to_owned(),
            slot_term: NonZeroU64::new(2).unwrap(),
            broker_incarnation: Uuid::from_u128(5),
            connection: Uuid::from_u128(6),
            fence_revision: NonZeroU64::new(7).unwrap(),
        };
        let mut readback = BrokerRevocationReadback {
            target: &current,
            identity_disabled: true,
            acl_disabled: true,
            disconnected: true,
            reconnect_denied: false,
        };
        assert_eq!(
            settle_revocation(&current, None, Some(&current)),
            RevocationSettlement::Pending
        );
        assert_eq!(
            settle_revocation(&current, Some(&readback), Some(&current)),
            RevocationSettlement::Pending
        );
        readback.reconnect_denied = true;
        assert_eq!(
            settle_revocation(&current, Some(&readback), None),
            RevocationSettlement::Pending
        );
        assert_eq!(
            settle_revocation(&current, Some(&readback), Some(&current)),
            RevocationSettlement::Confirmed
        );

        let previous = RevocationTarget {
            fence_revision: NonZeroU64::new(6).unwrap(),
            ..current.clone()
        };
        assert_eq!(
            settle_revocation(&current, Some(&readback), Some(&previous)),
            RevocationSettlement::ReconcileStale
        );
        let previous = RevocationTarget {
            generation: NonZeroU64::new(2).unwrap(),
            ..current.clone()
        };
        readback.target = &previous;
        assert_eq!(
            settle_revocation(&current, Some(&readback), Some(&current)),
            RevocationSettlement::ReconcileStale
        );
    }
}
