//! FEAT-TN-018/019: chính sách hạn lệnh thuần, dùng bằng chứng gửi do ledger cung cấp.

/// TTL cố định kể từ thời điểm admission do DB cấp, tính bằng mili giây.
pub const COMMAND_TTL_MS: i64 = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PendingCommandDispatch {
    ProvenNotSent,
    PossiblySent,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommandDeadlineOutcome {
    Pending,
    ExpiredBeforeDispatch,
    TimedOutUnknown,
}

/**
 * Tính deadline gốc của một admission mới; khi replay dùng lại deadline đã ghi.
 *
 * # Input
 * Param: issued_at_ms — timestamp UTC do giao dịch admission cấp.
 *
 * # Output
 * Timestamp deadline, hoặc None nếu đầu vào không thể biểu diễn deadline.
 */
#[must_use]
pub fn command_expiry_ms(issued_at_ms: i64) -> Option<i64> {
    issued_at_ms.checked_add(COMMAND_TTL_MS)
}

/**
 * Phân loại lệnh còn pending tại thời điểm đánh giá, yêu cầu caller giữ fence khi ghi chuyển trạng thái.
 *
 * # Input
 * Param: now_ms — timestamp UTC ở bước kiểm deadline.
 * Param: expires_at_ms — deadline gốc từ ledger.
 * Param: dispatch — bằng chứng bền vững biết chắc chưa gửi hoặc có thể đã gửi.
 *
 * # Output
 * Pending trước hạn, hết hạn trước dispatch nếu chắc chắn chưa gửi, ngược lại UNKNOWN.
 */
#[must_use]
pub fn pending_command_deadline(
    now_ms: i64,
    expires_at_ms: i64,
    dispatch: PendingCommandDispatch,
) -> CommandDeadlineOutcome {
    if now_ms < expires_at_ms {
        return CommandDeadlineOutcome::Pending;
    }
    match dispatch {
        PendingCommandDispatch::ProvenNotSent => CommandDeadlineOutcome::ExpiredBeforeDispatch,
        PendingCommandDispatch::PossiblySent => CommandDeadlineOutcome::TimedOutUnknown,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Kiểm TTL không làm tràn timestamp và deadline chính xác tới mili giây.
    #[test]
    fn admission_expiry_uses_fixed_ttl() {
        assert_eq!(command_expiry_ms(1_234), Some(11_234));
        assert_eq!(command_expiry_ms(i64::MAX), None);
    }

    /// Tại deadline, bằng chứng không chắc chắn không được gắn nhãn chưa gửi.
    #[test]
    fn exact_deadline_requires_proof_for_not_sent() {
        for (dispatch, expected) in [
            (
                PendingCommandDispatch::ProvenNotSent,
                CommandDeadlineOutcome::ExpiredBeforeDispatch,
            ),
            (
                PendingCommandDispatch::PossiblySent,
                CommandDeadlineOutcome::TimedOutUnknown,
            ),
        ] {
            assert_eq!(
                pending_command_deadline(9_999, 10_000, dispatch),
                CommandDeadlineOutcome::Pending
            );
            assert_eq!(pending_command_deadline(10_000, 10_000, dispatch), expected);
            assert_eq!(pending_command_deadline(10_001, 10_000, dispatch), expected);
        }
    }
}
