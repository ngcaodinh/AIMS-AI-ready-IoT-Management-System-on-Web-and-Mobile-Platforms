//! Quyết định archive FEAT-TN-039 từ các sự thật ledger đã đọc cùng fence.

use chrono::{DateTime, TimeDelta, Utc};

use crate::command_result::{CommandState, Resolution};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArchiveLifecycle {
    Registered,
    Active,
    Suspended,
    Archived,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RevocationProof {
    Confirmed,
    NotRequired,
    Pending,
}

pub struct ArchiveEvidence {
    pub lifecycle: ArchiveLifecycle,
    pub revocation: RevocationProof,
    /// Có Command chưa terminal, `PENDING` hoặc `TIMED_OUT/UNKNOWN` chưa đối soát.
    pub unsettled_command: bool,
    /// Còn OTA chưa được hủy an toàn hoặc chưa kết thúc đối soát.
    pub unsettled_ota: bool,
    /// Có resume/enrollment/cleanup operation chưa settle.
    pub open_device_operation: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArchiveBlock {
    LifecycleConflict,
    RevocationPending,
    DeviceBusy,
}

/// Hai trục Command giữ độc lập; UNKNOWN thiếu resolution row vẫn chưa có proof settle.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArchiveCommandOutcome {
    Pending,
    Known,
    Unknown(Option<Resolution>),
}

/**
 * Chiếu trạng thái ledger Command sang guard archive, không biến UNKNOWN đã đối soát thành success.
 * Input
 * Param: state — trạng thái dispatch/terminal đã đọc của Command.
 * Param: outcome — pending/known hoặc UNKNOWN cùng resolution evidence nếu có.
 * Output: true nếu Command vẫn phải chặn archive.
 */
#[must_use]
pub fn command_blocks_archive(state: CommandState, outcome: ArchiveCommandOutcome) -> bool {
    matches!(
        state,
        CommandState::Admitted
            | CommandState::Dispatching
            | CommandState::Dispatched
            | CommandState::Accepted
    ) || matches!(
        outcome,
        ArchiveCommandOutcome::Pending
            | ArchiveCommandOutcome::Unknown(None | Some(Resolution::Unresolved))
    )
}

/**
 * Tìm lịch cho lần thử revoke trong sáu mốc kế hoạch, không đẩy hạn bằng retry hoặc restart.
 * Input
 * Param: first_attempt_at — mốc bền vững của batch revoke, giữ nguyên qua retry.
 * Param: attempt_index — chỉ số từ 0 của attempt tiếp theo trong cùng batch.
 * Output: thời điểm gốc hoặc None khi hết batch hoặc timestamp vượt miền.
 */
#[must_use]
pub fn revocation_attempt_at(
    first_attempt_at: DateTime<Utc>,
    attempt_index: usize,
) -> Option<DateTime<Utc>> {
    const OFFSETS_SECONDS: [i64; 6] = [0, 30, 120, 600, 1800, 3600];
    first_attempt_at.checked_add_signed(TimeDelta::seconds(*OFFSETS_SECONDS.get(attempt_index)?))
}

/**
 * Kiểm archive sau current Admin, scope và CAS mà không sửa Command hoặc OTA ledger.
 * Input
 * Param: evidence — trạng thái của Device và ledger đọc cùng transaction dưới fence.
 * Output: cho phép ghi ARCHIVED nếu tất cả bằng chứng đã settle.
 * # Errors
 * lifecycle sai, chưa có xác nhận revoke hoặc còn operation chưa đối soát.
 */
pub fn check_archive(evidence: &ArchiveEvidence) -> Result<(), ArchiveBlock> {
    if !matches!(
        evidence.lifecycle,
        ArchiveLifecycle::Registered | ArchiveLifecycle::Suspended
    ) {
        return Err(ArchiveBlock::LifecycleConflict);
    }
    if evidence.revocation == RevocationProof::Pending {
        return Err(ArchiveBlock::RevocationPending);
    }
    if evidence.unsettled_command || evidence.unsettled_ota || evidence.open_device_operation {
        return Err(ArchiveBlock::DeviceBusy);
    }
    Ok(())
}
