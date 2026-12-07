//! Decision staged 025/027: lease, 024 snapshot/receipt và source ACK.

use chrono::{DateTime, TimeDelta, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
    rule_evaluation::{ReceiptDecision, RuleEvaluationTransaction, RuleTriggerIntake},
};
use iot_domain::{
    rule_condition::{Connectivity, Truth, evaluate_conditions},
    rule_connectivity::{ConnectivityDecision, Direction, evaluate_transition},
};
use sqlx::types::JsonValue;
use uuid::Uuid;

use crate::{
    ConditionTraceDocument, ConnectivitySourceReason, PgIdentityStore, PgUnitOfWork,
    ThresholdProduction,
    rule_connectivity::read_source,
    rule_runtime::{ExecutionAdmission, PendingExecutionCapacity, VerifiedExecution},
    storage_error,
};

/// Hàm hash canonical được composition cung cấp, dùng cùng implementation với Command Action v1.
pub type RuleActionKeys = fn(Uuid, Uuid, &JsonValue) -> Result<Vec<String>, ApplicationError>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RuleSourceKind {
    Threshold,
    Connectivity,
}

impl RuleSourceKind {
    /// Chọn consumer cố định phía server, không dùng chuỗi từ request.
    const fn code(self) -> &'static str {
        match self {
            Self::Threshold => "THRESHOLD",
            Self::Connectivity => "CONNECTIVITY",
        }
    }
}

/// Định danh lease để worker phải xác thực lại cùng scope dưới transaction.
#[derive(Clone, Copy)]
pub struct RuleSourceLease {
    pub workspace: Uuid,
    pub device: Uuid,
    pub event: Uuid,
    pub generation: i64,
    pub kind: RuleSourceKind,
}

#[derive(Debug, PartialEq, Eq)]
pub enum RuleSourceDecision {
    Pending,
    /// IF TRUE dưới snapshot đã khóa; lần admission phải xác thực lại, chưa được ACK.
    RequiresAdmission,
    Stale,
    Terminal {
        execution_id: Option<Uuid>,
        acknowledged: bool,
    },
}

impl PgIdentityStore {
    /**
     * Xử lý tối đa năm head riêng biệt của workspace trong một vòng poll.
     * Param: workspace — scope tenant cấu hình cho worker.
     * Param: action_keys — tạo stable action ID theo payload v1.
     * Output: số source đã ACK; phần còn lại giữ receipt và lease để phục hồi.
     */
    pub async fn advance_rule_sources(
        &self,
        workspace: Uuid,
        action_keys: RuleActionKeys,
    ) -> Result<usize, ApplicationError> {
        // Chỉ candidate head đã tới hạn, giữ thứ tự nguồn per-device trong routine claim.
        let candidates: Vec<(Uuid, String)> = sqlx::query_as(
            "WITH heads AS (
                SELECT DISTINCT ON (s.device_id,s.source_kind) s.device_id,s.source_kind,
                    q.available_at,q.state,q.lease_until,s.claimable
                FROM public.rule_source_order_fixture s
                JOIN public.outbox_consumptions q USING(outbox_event_id)
                WHERE s.workspace_id=$1 AND q.state<>'COMPLETED'
                  AND q.consumer_code=CASE s.source_kind WHEN 'THRESHOLD' THEN 'RULE_THRESHOLD_SOURCE_FIXTURE'
                       WHEN 'CONNECTIVITY' THEN 'RULE_CONNECTIVITY_SOURCE_FIXTURE' END
                ORDER BY s.device_id,s.source_kind,s.first_at,s.first_id,s.presence_version,s.outbox_event_id
            ) SELECT device_id,source_kind FROM heads
            WHERE claimable AND available_at<=clock_timestamp()
              AND (state IN ('PENDING','RETRY_WAIT') OR (state='PROCESSING' AND lease_until<=clock_timestamp()))
            ORDER BY available_at,device_id,source_kind LIMIT 5",
        )
        .bind(workspace)
        .fetch_all(&self.pool)
        .await
        .map_err(storage_error)?;
        let mut acknowledged = 0;
        for (device, kind) in candidates {
            let kind = match kind.as_str() {
                "THRESHOLD" => RuleSourceKind::Threshold,
                "CONNECTIVITY" => RuleSourceKind::Connectivity,
                _ => return Err(ApplicationError::Unavailable),
            };
            acknowledged += usize::from(
                self.advance_rule_source(workspace, device, kind, action_keys)
                    .await?,
            );
        }
        Ok(acknowledged)
    }

    /**
     * Xử lý một source head 2B, reuse lease, fanout và threshold disposition đã commit.
     * Param: workspace, device, kind — scope của worker; routine DB kiểm lại quyền claim.
     * Param: action_keys — hàm tạo stable action ID từ immutable definition.
     * Output: true khi ACK đã commit. Nếu lease mất giữa batch, lần claim sau tiếp tục từ receipt.
     */
    pub async fn advance_rule_source(
        &self,
        workspace: Uuid,
        device: Uuid,
        kind: RuleSourceKind,
        action_keys: RuleActionKeys,
    ) -> Result<bool, ApplicationError> {
        let Some(lease) = self.claim_rule_source(workspace, device, kind, 30).await? else {
            return Ok(false);
        };
        if self.freeze_rule_source_fanout(lease).await?.is_none() {
            return Ok(false);
        }
        // Bỏ target đã có receipt terminal để lần claim tiếp theo không đánh giá lại snapshot.
        let versions: Vec<Uuid> = sqlx::query_scalar(
            "SELECT target.version_id
            FROM public.rule_source_target_fixture target
            WHERE target.workspace_id=$1 AND target.event_id=$2
              AND target.threshold_disposition IS DISTINCT FROM 'CONSUMED'
              AND NOT EXISTS (SELECT FROM public.rule_trigger_receipts receipt
                WHERE (receipt.workspace_id,receipt.rule_version_id,receipt.trigger_key)
                  =(target.workspace_id,target.version_id,target.trigger_key)
                  AND receipt.decision IS NOT NULL)
            ORDER BY target.version_id LIMIT 20",
        )
        .bind(workspace)
        .bind(lease.event)
        .fetch_all(&self.pool)
        .await
        .map_err(storage_error)?;
        for version in versions {
            if kind == RuleSourceKind::Threshold {
                match self
                    .produce_threshold_episode_with_events(lease, version)
                    .await?
                {
                    ThresholdProduction::Consumed { acknowledged: true } => return Ok(true),
                    ThresholdProduction::Fired => {}
                    ThresholdProduction::Stale | ThresholdProduction::Consumed { .. } => continue,
                }
            }
            if matches!(
                self.admit_rule_source(lease, version, action_keys).await?,
                RuleSourceDecision::Terminal {
                    acknowledged: true,
                    ..
                }
            ) {
                return Ok(true);
            }
        }
        // Routine kiểm lại frontier và lease, cũng xử lý fanout rỗng hoặc toàn bộ target replay.
        let mut tx = self.begin().await?;
        let outcome = tx.finish_terminal_source(lease, None).await?;
        if matches!(
            outcome,
            RuleSourceDecision::Terminal {
                acknowledged: true,
                ..
            }
        ) {
            tx.commit().await?;
            Ok(true)
        } else {
            tx.rollback_evaluation().await?;
            Ok(false)
        }
    }

    /// Claim head của Device/source đã scope; không nhận quyền admission từ giá trị lease.
    pub async fn claim_rule_source(
        &self,
        workspace: Uuid,
        device: Uuid,
        kind: RuleSourceKind,
        seconds: i32,
    ) -> Result<Option<RuleSourceLease>, ApplicationError> {
        let row=sqlx::query_as::<_,(Uuid,i64)>("SELECT event_id,lease_generation FROM public.claim_rule_source_fixture_v1($1,$2,$3,$4)")
            .bind(workspace).bind(device).bind(kind.code()).bind(seconds)
            .fetch_optional(&self.pool).await.map_err(storage_error)?;
        Ok(row.map(|(event, generation)| RuleSourceLease {
            workspace,
            device,
            event,
            generation,
            kind,
        }))
    }

    /// Đóng tập fanout theo lease và source đã commit trong PostgreSQL fixture.
    pub async fn freeze_rule_source_fanout(
        &self,
        lease: RuleSourceLease,
    ) -> Result<Option<i64>, ApplicationError> {
        let mut transaction = self.pool.begin().await.map_err(storage_error)?;
        if lease.kind == RuleSourceKind::Connectivity
            && read_source(&mut *transaction, lease.workspace, lease.event)
                .await?
                .is_none_or(|source| source.transition.device_id != lease.device)
        {
            return Ok(None);
        }
        let count = sqlx::query_scalar(
            "SELECT public.freeze_rule_source_fanout_fixture_v1($1,$2,$3,$4,$5)",
        )
        .bind(lease.workspace)
        .bind(lease.device)
        .bind(lease.kind.code())
        .bind(lease.event)
        .bind(lease.generation)
        .fetch_one(&mut *transaction)
        .await
        .map_err(storage_error)?;
        transaction.commit().await.map_err(crate::commit_error)?;
        Ok(count)
    }

    /// Stage terminal decision của target đã freeze và ACK nếu đủ toàn bộ fanout.
    pub async fn decide_rule_source(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        self.evaluate_source_transaction(lease, version, None).await
    }

    /// Cùng transaction nguồn, cho phép IF TRUE tạo đúng một decision/action chain dưới các fence 2B.
    pub async fn admit_rule_source(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
        action_keys: RuleActionKeys,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        self.evaluate_source_transaction(lease, version, Some(action_keys))
            .await
    }

    /// Commit duy nhất receipt terminal của nguồn, cùng những hàng admission nếu được phép.
    async fn evaluate_source_transaction(
        &self,
        lease: RuleSourceLease,
        version: Uuid,
        action_keys: Option<RuleActionKeys>,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        let mut tx = self.begin().await?;
        let result = tx
            .decide_rule_source_locked(lease, version, action_keys)
            .await;
        match result {
            Ok(outcome @ RuleSourceDecision::Terminal { .. }) => {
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
    /// Giữ User → Workspace → Rule → Device, rồi mới xác thực và giữ source lease để commit.
    async fn decide_rule_source_locked(
        &mut self,
        lease: RuleSourceLease,
        version: Uuid,
        action_keys: Option<RuleActionKeys>,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        let target=sqlx::query_as::<_,(Uuid,i64,String,Option<i32>)>(
            "SELECT t.rule_id,t.generation,t.trigger_key,t.point_index FROM public.rule_source_target_fixture t
             JOIN public.rule_source_fanout_fixture f USING(workspace_id,event_id)
             WHERE t.workspace_id=$1 AND t.event_id=$2 AND t.version_id=$3 AND f.device_id=$4 AND f.source_kind=$5",
        ).bind(lease.workspace).bind(lease.event).bind(version).bind(lease.device).bind(lease.kind.code())
            .fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        let Some((rule, generation, stable_trigger_id, point)) = target else {
            return Ok(RuleSourceDecision::Stale);
        };
        let intake = RuleTriggerIntake {
            workspace_id: lease.workspace,
            rule_id: rule,
            rule_version_id: version,
            generation,
            stable_trigger_id,
            intake_expires_at: DateTime::<Utc>::MAX_UTC,
        };
        let (fence, quota) = if action_keys.is_some() {
            let (fence, quota) = self.lock_rule_admission(&intake).await?;
            (fence, Some(quota))
        } else {
            (self.lock_evaluation_rule(&intake).await?, None)
        };
        // Owner hiện hành vẫn phải có quyền, nhưng đổi generation không xóa quyết định đã commit.
        let receipt = self.evaluation_receipt(&intake).await?;
        if let Some(receipt) = receipt {
            let supported = action_keys.is_some()
                || receipt.decision == ReceiptDecision::NoMatch
                || (lease.kind == RuleSourceKind::Connectivity
                    && receipt.decision == ReceiptDecision::Suppressed);
            if !supported || !self.lock_rule_source_lease(lease).await? {
                return Ok(RuleSourceDecision::Stale);
            }
            return self
                .finish_terminal_source(lease, receipt.execution_id)
                .await;
        }
        if !fence.current {
            return Ok(RuleSourceDecision::Stale);
        }
        let frame = self.evaluation_snapshot(&intake, &fence).await?;
        if !self.lock_rule_source_lease(lease).await? {
            return Ok(RuleSourceDecision::Stale);
        }
        // Source có thể hết hạn lúc chờ lease; dùng clock DB sau lock để kiểm guard connectivity.
        let now = self.evaluation_now().await?;
        let mut source_expires_at = intake.intake_expires_at;
        match lease.kind {
            RuleSourceKind::Connectivity => {
                let source = read_source(&mut *self.transaction, lease.workspace, lease.event)
                    .await?
                    .ok_or(ApplicationError::Unavailable)?;
                let transition = source.transition;
                let Some(device_fence) = frame.evidence.connectivity_fence(lease.device) else {
                    return Ok(RuleSourceDecision::Pending);
                };
                let direction = match (transition.from, transition.to) {
                    (Connectivity::Online, Connectivity::Offline) => Direction::OnlineToOffline,
                    (Connectivity::Offline, Connectivity::Online) => Direction::OfflineToOnline,
                    _ => return Ok(RuleSourceDecision::Pending),
                };
                if transition.device_id != lease.device
                    || source.reason != ConnectivitySourceReason::Normal
                    || source.maintenance_job_id.is_some()
                {
                    return Ok(RuleSourceDecision::Pending);
                }
                match evaluate_transition(direction, transition, device_fence, now) {
                    ConnectivityDecision::Evaluate => {
                        source_expires_at = transition
                            .occurred_at
                            .checked_add_signed(TimeDelta::seconds(30))
                            .ok_or(ApplicationError::Unavailable)?;
                    }
                    ConnectivityDecision::SkippedStaleTrigger => {
                        return self
                            .stage_connectivity_skip(lease, &intake, now, "SKIPPED_STALE_TRIGGER")
                            .await;
                    }
                    ConnectivityDecision::SkippedStateStale => {
                        return self
                            .stage_connectivity_skip(lease, &intake, now, "SKIPPED_STATE_STALE")
                            .await;
                    }
                    _ => return Ok(RuleSourceDecision::Pending),
                }
            }
            RuleSourceKind::Threshold
                if !self
                    .pending_threshold_matches(&intake, lease, point, now)
                    .await? =>
            {
                // Raw point chưa thành FIRED episode không được dùng làm một lần đánh giá IF.
                return Ok(RuleSourceDecision::Pending);
            }
            RuleSourceKind::Threshold => {}
        }
        let trace = evaluate_conditions(&frame.conditions, &frame.snapshot)
            .map_err(|_| ApplicationError::Unavailable)?;
        if trace.root_truth == Truth::True {
            let (Some(quota), Some(action_keys)) = (quota, action_keys) else {
                return Ok(RuleSourceDecision::RequiresAdmission);
            };
            let definition = self
                .execution_definition(lease.workspace, rule, version)
                .await?;
            let trigger = definition
                .get("trigger")
                .ok_or(ApplicationError::Unavailable)?;
            let trace = ConditionTraceDocument::from(trace);
            let candidate = VerifiedExecution {
                workspace: lease.workspace,
                rule,
                version,
                owner: fence.owner,
                generation,
                stable_trigger: &intake.stable_trigger_id,
                source_expires_at,
                owns_threshold_reservation: lease.kind == RuleSourceKind::Threshold,
                initiated_by_session: false,
                input_snapshot: &frame.evidence,
                trace: &trace,
                definition_snapshot: &definition,
                trigger_snapshot: trigger,
            };
            return self
                .stage_source_admission(lease, &candidate, quota, action_keys)
                .await;
        }
        let id = match lease.kind {
            RuleSourceKind::Connectivity => {
                self.stage_no_match(&intake, &fence, trace, frame.evidence)
                    .await?
            }
            RuleSourceKind::Threshold => {
                let decided_at = trace.evaluation_at;
                let id = self
                    .stage_no_match_execution(&intake, &fence, trace, frame.evidence)
                    .await?;
                let count=sqlx::query("UPDATE public.rule_trigger_receipts SET phase='FINAL',decision='NO_MATCH',
                        decided_at=$5,rule_execution_id=$6,reason_code='NO_MATCH'
                     WHERE workspace_id=$1 AND rule_version_id=$2 AND trigger_key=$3 AND generation=$4 AND phase='PENDING'")
                    .bind(lease.workspace).bind(version).bind(&intake.stable_trigger_id).bind(generation)
                    .bind(decided_at).bind(id).execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected();
                if count != 1 {
                    return Err(ApplicationError::Conflict);
                }
                id
            }
        };
        if action_keys.is_some() {
            self.stage_no_match_history(&intake, id, None).await?;
        }
        self.finish_terminal_source(lease, Some(id)).await
    }

    /// Bổ sung snapshot bất biến cho NO_MATCH mới trước ACK, không dùng draft để lấp history cũ.
    pub(crate) async fn stage_no_match_history(
        &mut self,
        intake: &RuleTriggerIntake,
        execution: Uuid,
        trigger: Option<&JsonValue>,
    ) -> Result<(), ApplicationError> {
        let definition = self
            .execution_definition(intake.workspace_id, intake.rule_id, intake.rule_version_id)
            .await?;
        let now: DateTime<Utc> = sqlx::query_scalar("WITH snapshot AS (
            UPDATE public.rule_execution_snapshots SET definition_snapshot=$3,
                trigger_snapshot=coalesce($4::jsonb,$3::jsonb->'trigger')
            WHERE workspace_id=$1 AND rule_execution_id=$2 RETURNING workspace_id,rule_execution_id
          ) UPDATE public.rule_executions e SET history_revision=1,history_updated_at=e.admitted_at
            FROM snapshot s WHERE (e.workspace_id,e.rule_execution_id)=(s.workspace_id,s.rule_execution_id)
              AND e.state='NO_MATCH' AND e.history_revision IS NULL RETURNING e.history_updated_at")
            .bind(intake.workspace_id).bind(execution).bind(definition).bind(trigger)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        self.stage_execution_wake(intake.workspace_id, execution, now)
            .await
    }

    /// Ghi admission/skip và finalize đúng source receipt trước khi cho phép ACK bền vững.
    async fn stage_source_admission(
        &mut self,
        lease: RuleSourceLease,
        candidate: &VerifiedExecution<'_>,
        quota: PendingExecutionCapacity,
        action_keys: RuleActionKeys,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        let admission = self
            .stage_execution_admission(
                quota,
                candidate,
                |id, definition| action_keys(candidate.version, id, definition),
                Uuid::new_v4(),
            )
            .await?;
        let (decision, execution, reason) = match admission {
            ExecutionAdmission::Started(id) => ("ADMITTED", Some(id), "ADMITTED"),
            ExecutionAdmission::Skipped(_) => ("SUPPRESSED", None, "ADMISSION_SKIPPED"),
            ExecutionAdmission::RateLimited => ("SUPPRESSED", None, "RULE_RATE_LIMITED"),
            // Receipt được đọc trước admission dưới cùng khóa Workspace. Execution có trước mà
            // receipt không có làm provenance mâu thuẫn, không suy kết quả và không ACK.
            ExecutionAdmission::Replay(_) => return Err(ApplicationError::Conflict),
            ExecutionAdmission::Stale => return Ok(RuleSourceDecision::Stale),
        };
        let decided_at = self.evaluation_now().await?;
        if !self.lock_rule_source_lease(lease).await? {
            return Ok(RuleSourceDecision::Stale);
        }
        let changed = if lease.kind == RuleSourceKind::Threshold {
            sqlx::query(
                "UPDATE public.rule_trigger_receipts SET phase='FINAL',decision=$5,
                decided_at=$6,rule_execution_id=$7,reason_code=$8 WHERE workspace_id=$1
                AND rule_version_id=$2 AND trigger_key=$3 AND generation=$4 AND phase='PENDING'",
            )
            .bind(lease.workspace)
            .bind(candidate.version)
            .bind(candidate.stable_trigger)
            .bind(candidate.generation)
            .bind(decision)
            .bind(decided_at)
            .bind(execution)
            .bind(reason)
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?
            .rows_affected()
        } else {
            sqlx::query("INSERT INTO public.rule_trigger_receipts(workspace_id,rule_version_id,trigger_key,decision,
                decided_at,rule_execution_id) VALUES($1,$2,$3,$4,$5,$6)")
                .bind(lease.workspace).bind(candidate.version).bind(candidate.stable_trigger).bind(decision)
                .bind(decided_at).bind(execution).execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected()
        };
        if changed != 1 {
            return Err(ApplicationError::Conflict);
        }
        self.finish_terminal_source(lease, execution).await
    }

    /// Lưu skip 027 có authority; giữ reason cùng target và không tạo RuleExecution.
    async fn stage_connectivity_skip(
        &mut self,
        lease: RuleSourceLease,
        intake: &RuleTriggerIntake,
        now: DateTime<Utc>,
        reason: &'static str,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        sqlx::query(
            "UPDATE public.rule_source_target_fixture SET connectivity_skip=$4
            WHERE workspace_id=$1 AND event_id=$2 AND version_id=$3",
        )
        .bind(lease.workspace)
        .bind(lease.event)
        .bind(intake.rule_version_id)
        .bind(reason)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        sqlx::query("INSERT INTO public.rule_trigger_receipts(workspace_id,rule_version_id,trigger_key,decision,decided_at)
            VALUES($1,$2,$3,'SUPPRESSED',$4)")
            .bind(lease.workspace).bind(intake.rule_version_id).bind(&intake.stable_trigger_id).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        self.finish_terminal_source(lease, None).await
    }

    /// Chỉ episode FIRED thật và reservation current được evaluate; giữ tuple nguyên gốc để replay.
    async fn pending_threshold_matches(
        &mut self,
        intake: &RuleTriggerIntake,
        lease: RuleSourceLease,
        point: Option<i32>,
        now: DateTime<Utc>,
    ) -> Result<bool, ApplicationError> {
        sqlx::query_scalar("SELECT EXISTS(SELECT FROM public.rule_trigger_receipts r
            JOIN public.rule_runtime rt ON (rt.workspace_id,rt.rule_id)=(r.workspace_id,$2)
            JOIN public.rule_source_order_fixture s ON s.workspace_id=r.workspace_id AND s.outbox_event_id=$8
                 AND s.device_id=$6 AND s.source_kind='THRESHOLD'
            JOIN public.devices d ON (d.workspace_id,d.device_id)=(s.workspace_id,s.device_id)
            JOIN public.telemetry_points p ON (p.workspace_id,p.device_id,p.envelope_id,p.point_index)
                 =(s.workspace_id,s.device_id,s.first_id,r.last_sample_point_index)
            JOIN public.rule_threshold_point_provenance provenance
                ON (provenance.workspace_id,provenance.device_id,provenance.envelope_id,provenance.point_index)
                   =(p.workspace_id,p.device_id,p.envelope_id,p.point_index)
            WHERE r.workspace_id=$1 AND r.rule_version_id=$3 AND r.trigger_key=$4 AND r.generation=$5
              AND r.phase='PENDING' AND r.source_device_id=$6 AND r.last_sample_point_index=$7
              AND r.last_sample_envelope_id=s.first_id AND r.last_sample_received_at=s.first_at
              AND d.lifecycle_status='ACTIVE' AND p.stream_key=r.source_stream_key AND p.quality='GOOD'
              AND provenance.schema_version=1 AND provenance.classification='ELIGIBLE'
              AND (rt.cooldown_until IS NULL OR rt.cooldown_until<=$9
                OR (rt.cooldown_rule_version_id,rt.cooldown_trigger_key,rt.cooldown_generation)
                    =(r.rule_version_id,r.trigger_key,r.generation)))")
            .bind(lease.workspace).bind(intake.rule_id).bind(intake.rule_version_id).bind(&intake.stable_trigger_id)
            .bind(intake.generation).bind(lease.device).bind(point).bind(lease.event).bind(now)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)
    }

    /// Kiểm lại generation, deadline và head sau khi giữ tất cả khóa nghiệp vụ.
    pub(crate) async fn lock_rule_source_lease(
        &mut self,
        lease: RuleSourceLease,
    ) -> Result<bool, ApplicationError> {
        sqlx::query_scalar("SELECT public.lock_rule_source_lease_fixture_v1($1,$2,$3,$4,$5)")
            .bind(lease.workspace)
            .bind(lease.device)
            .bind(lease.kind.code())
            .bind(lease.event)
            .bind(lease.generation)
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)
    }

    /// Source chỉ ACK khi đủ terminal; mất lease sẽ rollback toàn bộ quyết định vừa stage.
    pub(crate) async fn finish_terminal_source(
        &mut self,
        lease: RuleSourceLease,
        id: Option<Uuid>,
    ) -> Result<RuleSourceDecision, ApplicationError> {
        let acknowledged: bool =
            sqlx::query_scalar("SELECT public.settle_rule_source_fixture_v1($1,$2,$3,$4,$5)")
                .bind(lease.workspace)
                .bind(lease.device)
                .bind(lease.kind.code())
                .bind(lease.event)
                .bind(lease.generation)
                .fetch_one(&mut *self.transaction)
                .await
                .map_err(storage_error)?;
        if !acknowledged && !self.lock_rule_source_lease(lease).await? {
            return Ok(RuleSourceDecision::Stale);
        }
        Ok(RuleSourceDecision::Terminal {
            execution_id: id,
            acknowledged,
        })
    }
}
