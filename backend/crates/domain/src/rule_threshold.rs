//! Tiến triển ngưỡng FEAT-TN-025 từ mẫu mới, độc lập với hàng đợi và lưu trữ.

use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

use crate::rule_condition::{EvaluationError, SAMPLE_FRESHNESS, SampleValue, ValuePredicate};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct SampleOrder {
    pub received_at: DateTime<Utc>,
    pub envelope_id: Uuid,
    pub point_index: u32,
}

/// Identity của điểm ingest; thứ tự receipt vẫn là tuple đầy đủ của SampleOrder.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct SampleKey {
    pub envelope_id: Uuid,
    pub point_index: u32,
}

impl SampleKey {
    /// Mã nội bộ ổn định theo version và điểm hoàn tất, dùng lại qua restart hoặc retry.
    #[must_use]
    pub fn threshold_trigger_id(self, rule_version_id: Uuid) -> String {
        format!(
            "threshold:v1:{rule_version_id}:{}:{}",
            self.envelope_id, self.point_index
        )
    }
}

impl SampleOrder {
    /// Lấy khóa điểm ổn định để dedupe không phụ thuộc timestamp hoặc worker.
    #[must_use]
    pub const fn key(self) -> SampleKey {
        SampleKey {
            envelope_id: self.envelope_id,
            point_index: self.point_index,
        }
    }
}

pub enum SampleReading {
    /// Điểm GOOD đủ điều kiện tại ingestion, còn phải kiểm freshness lúc xử lý.
    Eligible {
        value: SampleValue,
        observed_at: DateTime<Utc>,
    },
    /// Marker hiện hành nhưng không dùng được, ví dụ null hoặc server-time.
    UnusableMarker,
    /// Điểm lịch sử hoặc không thuộc luồng realtime tại ingestion.
    HistoryOnly,
}

pub struct ThresholdSample {
    pub order: SampleOrder,
    pub reading: SampleReading,
}

pub struct ThresholdPolicy {
    /// Cặp predicate đã được validation đối chiếu với miền stream trước khi publish.
    pub trigger: ValuePredicate,
    pub clear: ValuePredicate,
    pub hold_seconds: u16,
    pub cooldown_seconds: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThresholdPhase {
    Armed,
    Holding { first_sample: SampleOrder },
    Disarmed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThresholdState {
    pub phase: ThresholdPhase,
    pub last_seen_sample: Option<SampleOrder>,
    pub cooldown_until: Option<DateTime<Utc>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HoldReset {
    Gap,
    Nonmatch,
    Invalid,
    Restart,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThresholdDecision {
    Duplicate,
    LateSample,
    Ineligible,
    NoTransition,
    Rearmed,
    HoldStarted,
    HoldAdvanced,
    HoldReset(HoldReset),
    Fired {
        first_sample: SampleOrder,
        last_sample: SampleOrder,
    },
    SkippedCooldown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThresholdError {
    InvalidPolicy,
    InconsistentSample(EvaluationError),
    TimestampOverflow,
}

/// Scope của active version dưới khóa RuleRuntime, độc lập với key của source.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThresholdGeneration {
    pub workspace_id: Uuid,
    pub rule_id: Uuid,
    pub rule_version_id: Uuid,
    pub generation: i64,
}

/// Identity đã resolve từ episode FIRED còn pending; không nhận chuỗi hoặc generation từ HTTP.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingThresholdEpisode {
    pub scope: ThresholdGeneration,
    pub stable_trigger_id: String,
}

/// Cooldown dùng chung tại cùng RuleRuntime; owner chỉ tồn tại khi FIRED đã reserve khoảng nghỉ.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SharedCooldown {
    Open,
    Until {
        deadline: DateTime<Utc>,
        owner: Option<PendingThresholdEpisode>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CooldownAdmission {
    Open,
    OwnReservation,
    CoolingDown,
    StaleThreshold,
}

impl SharedCooldown {
    /**
     * Quyết định riêng guard cooldown cho pending threshold hoặc RunNow từ state đã khóa.
     * Input
     * Param: self — khoảng nghỉ hiện hành, kể cả reservation đã commit.
     * Param: current — workspace/rule/version/generation đã xác minh hiện hành.
     * Param: pending — episode threshold đã claim và recheck pending; None cho RunNow.
     * Param: now — clock server sau khi lấy khóa.
     * Output: chỉ đúng episode và generation dùng được reservation; không tạo execution hoặc ACK.
     */
    #[must_use]
    pub fn check_admission(
        &self,
        current: ThresholdGeneration,
        pending: Option<&PendingThresholdEpisode>,
        now: DateTime<Utc>,
    ) -> CooldownAdmission {
        // Kiểm generation cả khi hết cooldown, vì worker cũ vẫn mất quyền admission.
        if pending.is_some_and(|episode| episode.scope != current) {
            return CooldownAdmission::StaleThreshold;
        }
        match self {
            Self::Until { deadline, owner } if now < *deadline => {
                if pending.is_some() && pending == owner.as_ref() {
                    CooldownAdmission::OwnReservation
                } else {
                    CooldownAdmission::CoolingDown
                }
            }
            _ => CooldownAdmission::Open,
        }
    }
}

impl ThresholdState {
    /**
     * Áp một mẫu theo thứ tự receipt, trả trạng thái mới để repository commit cùng episode.
     * Input
     * Param: self — trạng thái đã commit của revision hiện tại.
     * Param: policy — predicate đã kiểm với stream cùng thời lượng hold/cooldown.
     * Param: sample — marker hoặc mẫu mới từ ingestion đã commit.
     * Param: `evaluated_at` — đồng hồ có thẩm quyền sau khi khóa trạng thái.
     * Output: trạng thái đề xuất và quyết định quan sát được, không ghi DB hoặc tạo action.
     * # Errors
     * thời lượng sai, điểm lệch kiểu hoặc cooldown vượt miền timestamp.
     */
    pub fn consume(
        self,
        policy: &ThresholdPolicy,
        sample: &ThresholdSample,
        evaluated_at: DateTime<Utc>,
    ) -> Result<(Self, ThresholdDecision), ThresholdError> {
        if policy.hold_seconds > 300 || !(10..=3600).contains(&policy.cooldown_seconds) {
            return Err(ThresholdError::InvalidPolicy);
        }
        let order = sample.order;
        if let Some(last) = self.last_seen_sample {
            if order.key() == last.key() {
                return Ok((self, ThresholdDecision::Duplicate));
            }
            if order <= last {
                return Ok((self, ThresholdDecision::LateSample));
            }
        }
        if order.received_at > evaluated_at
            || matches!(&sample.reading, SampleReading::Eligible { observed_at, .. } if *observed_at > evaluated_at)
        {
            return Ok((self, ThresholdDecision::Ineligible));
        }
        let mut next = Self {
            last_seen_sample: Some(order),
            ..self
        };
        let value = match &sample.reading {
            SampleReading::HistoryOnly => return Ok((self, ThresholdDecision::Ineligible)),
            SampleReading::Eligible { value, observed_at }
                if evaluated_at - *observed_at <= SAMPLE_FRESHNESS =>
            {
                value
            }
            _ => {
                if matches!(self.phase, ThresholdPhase::Holding { .. }) {
                    next.phase = ThresholdPhase::Armed;
                    return Ok((next, ThresholdDecision::HoldReset(HoldReset::Invalid)));
                }
                return Ok((next, ThresholdDecision::Ineligible));
            }
        };
        let matches_trigger = policy
            .trigger
            .matches(value)
            .map_err(ThresholdError::InconsistentSample)?;
        let matches_clear = policy
            .clear
            .matches(value)
            .map_err(ThresholdError::InconsistentSample)?;
        if matches_trigger && matches_clear {
            return Err(ThresholdError::InvalidPolicy);
        }
        match self.phase {
            ThresholdPhase::Disarmed if matches_clear => {
                next.phase = ThresholdPhase::Armed;
                return Ok((next, ThresholdDecision::Rearmed));
            }
            ThresholdPhase::Disarmed => return Ok((next, ThresholdDecision::NoTransition)),
            ThresholdPhase::Armed if !matches_trigger => {
                return Ok((next, ThresholdDecision::NoTransition));
            }
            ThresholdPhase::Holding { .. } if !matches_trigger => {
                next.phase = ThresholdPhase::Armed;
                return Ok((next, ThresholdDecision::HoldReset(HoldReset::Nonmatch)));
            }
            _ => {}
        }
        // Tiêu thụ cạnh trong cooldown ngay khi gặp; hết cooldown không tạo lại cạnh cũ.
        if self
            .cooldown_until
            .is_some_and(|until| order.received_at < until)
        {
            next.phase = ThresholdPhase::Disarmed;
            return Ok((next, ThresholdDecision::SkippedCooldown));
        }
        let (first_sample, incomplete) = match self.phase {
            ThresholdPhase::Holding { first_sample }
                if self.last_seen_sample.is_some_and(|last| {
                    order.received_at - last.received_at <= SAMPLE_FRESHNESS
                }) =>
            {
                (first_sample, ThresholdDecision::HoldAdvanced)
            }
            ThresholdPhase::Holding { .. } => (order, ThresholdDecision::HoldReset(HoldReset::Gap)),
            _ => (order, ThresholdDecision::HoldStarted),
        };
        if order.received_at - first_sample.received_at
            < TimeDelta::seconds(i64::from(policy.hold_seconds))
        {
            next.phase = ThresholdPhase::Holding { first_sample };
            return Ok((next, incomplete));
        }
        next.phase = ThresholdPhase::Disarmed;
        next.cooldown_until = Some(
            order
                .received_at
                .checked_add_signed(TimeDelta::seconds(i64::from(policy.cooldown_seconds)))
                .ok_or(ThresholdError::TimestampOverflow)?,
        );
        Ok((
            next,
            ThresholdDecision::Fired {
                first_sample,
                last_sample: order,
            },
        ))
    }

    /**
     * Bỏ hold chưa hoàn thành khi restart do không chứng minh được continuity qua downtime.
     * Input
     * Param: self — trạng thái đã commit trước khi đổi generation.
     * Output: giữ watermark và cooldown, không tạo episode khi phục hồi.
     */
    #[must_use]
    pub fn restart(mut self) -> (Self, ThresholdDecision) {
        if matches!(self.phase, ThresholdPhase::Holding { .. }) {
            self.phase = ThresholdPhase::Armed;
            return (self, ThresholdDecision::HoldReset(HoldReset::Restart));
        }
        (self, ThresholdDecision::NoTransition)
    }
}
