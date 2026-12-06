//! Producer 025 trên source đã freeze và lease staged; không mở admission TRUE.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
    rule_evaluation::{RuleEvaluationTransaction, RuleTriggerIntake},
};
use iot_domain::rule_threshold::{
    SampleOrder, ThresholdDecision, ThresholdPhase, ThresholdPolicy, ThresholdState,
};
use sqlx::{Row, types::Json};
use uuid::Uuid;

use crate::{
    PgIdentityStore, PgUnitOfWork, RuleSourceDecision, RuleSourceKind, RuleSourceLease,
    rule_draft::RuleTrigger, rule_evaluation::compile_predicate,
    rule_threshold_source::read_sample, storage_error,
};

#[derive(Debug, PartialEq, Eq)]
pub enum ThresholdProduction {
    Stale,
    Consumed { acknowledged: bool },
    Fired,
}

impl PgIdentityStore {
    /// Xử lý target của phiên bản đã freeze; commit state, episode và handoff cùng lease.
    pub async fn produce_threshold_episode(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
    ) -> Result<ThresholdProduction, ApplicationError> {
        self.produce_threshold_episode_with_policy(lease, version, false)
            .await
    }

    /// Xử lý mẫu qua writer 2B, thêm clear receipt đúng episode trước khi ACK mẫu re-arm.
    pub async fn produce_threshold_episode_with_events(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
    ) -> Result<ThresholdProduction, ApplicationError> {
        self.produce_threshold_episode_with_policy(lease, version, true)
            .await
    }

    /// Giữ một transaction cho threshold state, Event clear và source lease bất kể writer được chọn.
    async fn produce_threshold_episode_with_policy(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
        event_projection: bool,
    ) -> Result<ThresholdProduction, ApplicationError> {
        if lease.kind != RuleSourceKind::Threshold {
            return Err(ApplicationError::InvalidInput);
        }
        let mut tx = self.begin().await?;
        let result = tx
            .produce_threshold_locked(lease, version, event_projection)
            .await;
        match result {
            Ok(outcome @ (ThresholdProduction::Fired | ThresholdProduction::Consumed { .. })) => {
                tx.commit().await?;
                Ok(outcome)
            }
            outcome => {
                tx.rollback_evaluation().await?;
                outcome
            }
        }
    }
}

impl PgUnitOfWork {
    /// Giữ IAM, RuleRuntime, Device rồi lease; lấy policy và point từ pin/current fanout.
    async fn produce_threshold_locked(
        &mut self,
        lease: RuleSourceLease,
        version: Uuid,
        event_projection: bool,
    ) -> Result<ThresholdProduction, ApplicationError> {
        let target=sqlx::query_as::<_,(Uuid,i64,String,i32)>(
            "SELECT t.rule_id,t.generation,t.trigger_key,t.point_index FROM public.rule_source_target_fixture t
             JOIN public.rule_source_fanout_fixture f USING(workspace_id,event_id)
             WHERE t.workspace_id=$1 AND t.event_id=$2 AND t.version_id=$3 AND f.device_id=$4
               AND f.source_kind='THRESHOLD'",
        ).bind(lease.workspace).bind(lease.event).bind(version).bind(lease.device)
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some((rule, generation, key, index)) = target else {
            return Ok(ThresholdProduction::Stale);
        };
        let intake = RuleTriggerIntake {
            workspace_id: lease.workspace,
            rule_id: rule,
            rule_version_id: version,
            generation,
            stable_trigger_id: key,
            intake_expires_at: DateTime::<Utc>::MAX_UTC,
        };
        let fence = self.lock_evaluation_rule(&intake).await?;
        if !fence.current {
            return Ok(ThresholdProduction::Stale);
        }
        let (revision,cooldown)=sqlx::query_as::<_,(i64,Option<DateTime<Utc>>)>(
            "SELECT runtime_revision,cooldown_until FROM public.rule_runtime WHERE workspace_id=$1 AND rule_id=$2
                AND current_rule_version_id=$3 AND active_generation=$4 FOR UPDATE",
        ).bind(lease.workspace).bind(rule).bind(version).bind(generation)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        let frame = self.evaluation_snapshot(&intake, &fence).await?;
        if !frame.evidence.source_active(lease.device)
            || !self.lock_rule_source_lease(lease).await?
        {
            return Ok(ThresholdProduction::Stale);
        }
        let disposition: Option<String> = sqlx::query_scalar(
            "SELECT threshold_disposition FROM public.rule_source_target_fixture
             WHERE workspace_id=$1 AND event_id=$2 AND version_id=$3",
        )
        .bind(lease.workspace)
        .bind(lease.event)
        .bind(version)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        match disposition.as_deref() {
            Some("FIRED") => return Ok(ThresholdProduction::Fired),
            Some("CONSUMED") => return self.finish_consumed_threshold(lease).await,
            _ => {}
        }
        let (Json(trigger),cooldown_seconds,kind)=sqlx::query_as::<_,(Json<RuleTrigger>,i32,String)>(
            "SELECT v.trigger_config||jsonb_build_object('type',v.trigger_type),v.cooldown_seconds,s.data_type
             FROM public.rule_versions v JOIN public.rule_version_references p USING(workspace_id,rule_version_id)
             JOIN public.datastream_definitions s ON (s.workspace_id,s.template_version_id,s.stream_key)
                =(p.workspace_id,p.template_version_id,p.stream_key)
             WHERE v.workspace_id=$1 AND v.rule_version_id=$2 AND p.reference_path='/trigger' AND p.device_id=$3",
        ).bind(lease.workspace).bind(version).bind(lease.device).fetch_one(&mut *self.transaction)
            .await.map_err(storage_error)?;
        let RuleTrigger::Threshold {
            device_id,
            stream,
            operator,
            value,
            clear_operator,
            clear_value,
            hold_seconds,
        } = trigger
        else {
            return Err(ApplicationError::Unavailable);
        };
        let sample = read_sample(
            &mut *self.transaction,
            lease.workspace,
            lease.event,
            lease.device,
            &stream,
        )
        .await?
        .ok_or(ApplicationError::Unavailable)?;
        if device_id != lease.device
            || Some(sample.order.point_index) != u32::try_from(index).ok()
            || sample.order.key().threshold_trigger_id(version) != intake.stable_trigger_id
        {
            return Err(ApplicationError::Unavailable);
        }
        let state = load_threshold_state(self, &intake, cooldown).await?;
        let now = self.evaluation_now().await?;
        if sample.order.received_at > now {
            return Ok(ThresholdProduction::Stale);
        }
        let policy = ThresholdPolicy {
            trigger: compile_predicate(&kind, &operator, &value)?,
            clear: compile_predicate(&kind, &clear_operator, &clear_value)?,
            hold_seconds,
            cooldown_seconds: u16::try_from(cooldown_seconds)
                .map_err(|_| ApplicationError::Unavailable)?,
        };
        let (next, decision) = state
            .consume(&policy, &sample, now)
            .map_err(|_| ApplicationError::Unavailable)?;
        store_threshold_state(self, &intake, next).await?;
        if event_projection && decision == ThresholdDecision::Rearmed {
            // Dùng receipt FIRED mới nhất của phiên bản nguồn theo thứ tự point, kể cả NOTIFY chưa chạy.
            let episode = sqlx::query_scalar::<_, String>("SELECT trigger_key FROM public.rule_trigger_receipts
                WHERE workspace_id=$1 AND rule_version_id=$2 AND source_device_id=$3
                  AND source_stream_key=$4 AND episode_id IS NOT NULL AND reason_code<>'SKIPPED_COOLDOWN'
                ORDER BY last_sample_received_at DESC,last_sample_envelope_id DESC,last_sample_point_index DESC LIMIT 1")
                .bind(lease.workspace).bind(version).bind(lease.device).bind(&stream)
                .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
            if let Some(episode) = episode {
                self.stage_rule_episode_clear(lease.workspace, rule, version, &episode, now)
                    .await?;
            }
        }
        let fired = matches!(decision, ThresholdDecision::Fired { .. });
        let samples = match decision {
            ThresholdDecision::Fired {
                first_sample,
                last_sample,
            } => Some((first_sample, last_sample)),
            ThresholdDecision::SkippedCooldown => Some((sample.order, sample.order)),
            _ => None,
        };
        if let Some((first_sample, last_sample)) = samples {
            let until = next.cooldown_until.ok_or(ApplicationError::Unavailable)?;
            if fired && until <= now {
                return Ok(ThresholdProduction::Stale);
            }
            sqlx::query("INSERT INTO public.rule_trigger_receipts
                (workspace_id,rule_version_id,trigger_key,phase,episode_id,source_device_id,source_stream_key,
                 first_sample_received_at,first_sample_envelope_id,first_sample_point_index,last_sample_received_at,
                 last_sample_envelope_id,last_sample_point_index,triggered_at,runtime_revision,generation,cooldown_until,
                 reason_code,decision,decided_at)
                VALUES($1,$2,$3,$17,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$18,$19,$20)")
                .bind(lease.workspace).bind(version).bind(&intake.stable_trigger_id).bind(Uuid::new_v4())
                .bind(lease.device).bind(stream).bind(first_sample.received_at).bind(first_sample.envelope_id)
                .bind(first_sample.point_index as i32).bind(last_sample.received_at).bind(last_sample.envelope_id)
                .bind(last_sample.point_index as i32).bind(now).bind(revision + i64::from(fired)).bind(generation).bind(until)
                .bind(if fired {"PENDING"} else {"FINAL"}).bind(if fired {"FIRED"} else {"SKIPPED_COOLDOWN"})
                .bind((!fired).then_some("SUPPRESSED")).bind((!fired).then_some(now))
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        }
        // Chỉ episode FIRED sở hữu reservation mới; cooldown skip giữ nguyên runtime.
        if fired {
            let until = next.cooldown_until.ok_or(ApplicationError::Unavailable)?;
            let count=sqlx::query("UPDATE public.rule_runtime SET runtime_revision=runtime_revision+1,cooldown_until=$6,
                cooldown_rule_version_id=$3,cooldown_trigger_key=$7,cooldown_generation=$4
                WHERE workspace_id=$1 AND rule_id=$2 AND current_rule_version_id=$3 AND active_generation=$4 AND runtime_revision=$5")
                .bind(lease.workspace).bind(rule).bind(version).bind(generation).bind(revision).bind(until).bind(&intake.stable_trigger_id)
                .execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected();
            if count != 1 {
                return Err(ApplicationError::Conflict);
            }
        }
        // Target đã freeze là handoff nội bộ, không tạo occurrence public thứ hai.
        sqlx::query("UPDATE public.rule_source_target_fixture SET threshold_disposition=$4
            WHERE workspace_id=$1 AND event_id=$2 AND version_id=$3 AND threshold_disposition IS NULL")
            .bind(lease.workspace).bind(lease.event).bind(version).bind(if fired {"FIRED"} else {"CONSUMED"})
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        if fired {
            return Ok(if self.lock_rule_source_lease(lease).await? {
                ThresholdProduction::Fired
            } else {
                ThresholdProduction::Stale
            });
        }
        self.finish_consumed_threshold(lease).await
    }

    /// Hoàn tất riêng target không tạo episode; ACK chỉ khi toàn bộ fanout terminal.
    async fn finish_consumed_threshold(
        &mut self,
        lease: RuleSourceLease,
    ) -> Result<ThresholdProduction, ApplicationError> {
        Ok(match self.finish_terminal_source(lease, None).await? {
            RuleSourceDecision::Terminal { acknowledged, .. } => {
                ThresholdProduction::Consumed { acknowledged }
            }
            _ => ThresholdProduction::Stale,
        })
    }
}

/// Khôi phục state persisted; generation mới chỉ bỏ partial hold, giữ watermark/cooldown.
async fn load_threshold_state(
    tx: &mut PgUnitOfWork,
    intake: &RuleTriggerIntake,
    cooldown: Option<DateTime<Utc>>,
) -> Result<ThresholdState, ApplicationError> {
    let row=sqlx::query("SELECT is_armed,hold_started_at,first_sample_envelope_id,first_sample_point_index,
        last_sample_received_at,last_sample_envelope_id,last_sample_point_index,source_generation
        FROM public.rule_trigger_states WHERE workspace_id=$1 AND rule_version_id=$2 AND trigger_key='threshold:v1'")
        .bind(intake.workspace_id).bind(intake.rule_version_id).fetch_optional(&mut *tx.transaction).await.map_err(storage_error)?;
    let Some(row) = row else {
        return Ok(ThresholdState {
            phase: ThresholdPhase::Armed,
            last_seen_sample: None,
            cooldown_until: cooldown,
        });
    };
    let last_seen_sample = match row
        .try_get::<Option<DateTime<Utc>>, _>("last_sample_received_at")
        .map_err(storage_error)?
    {
        Some(received_at) => Some(SampleOrder {
            received_at,
            envelope_id: row
                .try_get("last_sample_envelope_id")
                .map_err(storage_error)?,
            point_index: row
                .try_get::<i32, _>("last_sample_point_index")
                .map_err(storage_error)? as u32,
        }),
        None => None,
    };
    let phase = if !row.try_get::<bool, _>("is_armed").map_err(storage_error)? {
        ThresholdPhase::Disarmed
    } else if let (Some(received_at), Some(envelope_id), Some(index), Some(generation)) = (
        row.try_get("hold_started_at").map_err(storage_error)?,
        row.try_get("first_sample_envelope_id")
            .map_err(storage_error)?,
        row.try_get::<Option<i32>, _>("first_sample_point_index")
            .map_err(storage_error)?,
        row.try_get::<Option<i64>, _>("source_generation")
            .map_err(storage_error)?,
    ) && generation == intake.generation
    {
        ThresholdPhase::Holding {
            first_sample: SampleOrder {
                received_at,
                envelope_id,
                point_index: index as u32,
            },
        }
    } else {
        ThresholdPhase::Armed
    };
    Ok(ThresholdState {
        phase,
        last_seen_sample,
        cooldown_until: cooldown,
    })
}

/// Lưu tuple đầy đủ dưới RuleRuntime lock; không tái tạo mốc vào lúc retry.
async fn store_threshold_state(
    tx: &mut PgUnitOfWork,
    intake: &RuleTriggerIntake,
    state: ThresholdState,
) -> Result<(), ApplicationError> {
    let first = match state.phase {
        ThresholdPhase::Holding { first_sample } => Some(first_sample),
        _ => None,
    };
    let last = state.last_seen_sample;
    sqlx::query("INSERT INTO public.rule_trigger_states (workspace_id,rule_version_id,trigger_key,is_armed,
            hold_started_at,first_sample_envelope_id,first_sample_point_index,last_sample_received_at,
            last_sample_envelope_id,last_sample_point_index,source_generation)
        VALUES($1,$2,'threshold:v1',$3,$4,$5,$6,$7,$8,$9,$10)
        ON CONFLICT (workspace_id,rule_version_id,trigger_key) DO UPDATE SET is_armed=excluded.is_armed,
            hold_started_at=excluded.hold_started_at,first_sample_envelope_id=excluded.first_sample_envelope_id,
            first_sample_point_index=excluded.first_sample_point_index,last_sample_received_at=excluded.last_sample_received_at,
            last_sample_envelope_id=excluded.last_sample_envelope_id,last_sample_point_index=excluded.last_sample_point_index,
            source_generation=excluded.source_generation")
        .bind(intake.workspace_id).bind(intake.rule_version_id).bind(state.phase!=ThresholdPhase::Disarmed)
        .bind(first.map(|p|p.received_at)).bind(first.map(|p|p.envelope_id)).bind(first.map(|p|p.point_index as i32))
        .bind(last.map(|p|p.received_at)).bind(last.map(|p|p.envelope_id)).bind(last.map(|p|p.point_index as i32))
        .bind(intake.generation).execute(&mut *tx.transaction).await.map_err(storage_error)?;
    Ok(())
}
