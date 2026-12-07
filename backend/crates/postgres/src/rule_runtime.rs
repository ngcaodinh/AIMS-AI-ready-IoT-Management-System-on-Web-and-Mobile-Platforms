//! DB writer dùng chung cho admission TRUE và RunNow dưới fence nguồn của Batch 2A.

use crate::{
    AutomationProgress, ConditionTraceDocument, PgIdentityStore, PgUnitOfWork,
    event_producer::RuleEventIntent, rule_evaluation::Evidence, rule_wait::WaitProgress,
    storage_error,
};
use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
    rule_evaluation::RuleTriggerIntake,
};
use iot_domain::rule_execution::{
    CapacityDecision, ExecutionRateKind, WORKSPACE_EXECUTION_CAP, execution_capacity, rate_bounds,
};
use sqlx::{
    Row,
    types::{Json, JsonValue},
};
use uuid::Uuid;

/// Input chỉ dựng từ evaluator đã kiểm source/lease, immutable rule content và current IAM.
pub(crate) struct VerifiedExecution<'a> {
    pub workspace: Uuid,
    pub rule: Uuid,
    pub version: Uuid,
    pub owner: Uuid,
    pub generation: i64,
    pub stable_trigger: &'a str,
    pub source_expires_at: DateTime<Utc>,
    pub owns_threshold_reservation: bool,
    pub initiated_by_session: bool,
    pub input_snapshot: &'a Evidence,
    pub trace: &'a ConditionTraceDocument,
    pub definition_snapshot: &'a JsonValue,
    pub trigger_snapshot: &'a JsonValue,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ExecutionAdmission {
    Replay(Uuid),
    Skipped(Uuid),
    Started(Uuid),
    RateLimited,
    Stale,
}

pub(crate) struct PendingExecutionCapacity {
    workspace: Uuid,
    recorded: i64,
}

struct RateRule {
    workspace: Uuid,
    rule: Uuid,
    version: Uuid,
    generation: i64,
}

impl PgIdentityStore {
    /**
     * Đối chiếu quota với execution bền vững sau mất điện hoặc lỗi vận hành.
     * Param: workspace — tenant của reconciler theo cấu hình.
     * Output: true nếu sửa drift dưới khóa Workspace/quota; active count vượt cap làm worker fail closed.
     */
    pub async fn reconcile_rule_capacity(&self, workspace: Uuid) -> Result<bool, ApplicationError> {
        let mut tx = self.begin().await?;
        sqlx::query("SELECT workspace_id FROM public.workspaces WHERE workspace_id=$1 FOR UPDATE")
            .bind(workspace)
            .fetch_one(&mut *tx.transaction)
            .await
            .map_err(storage_error)?;
        let quota = tx.lock_execution_capacity(workspace).await?;
        let count: i32 = sqlx::query_scalar(
            "SELECT count(*)::integer FROM public.rule_executions
            WHERE workspace_id=$1 AND state IN ('RUNNING','WAITING')",
        )
        .bind(workspace)
        .fetch_one(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        if !(0..=WORKSPACE_EXECUTION_CAP).contains(&i64::from(count)) {
            return Err(ApplicationError::Unavailable);
        }
        let drift = i64::from(count) != quota.recorded;
        if drift {
            // Không ghi đè transition đã commit vì admission và trigger delta giữ cùng khóa.
            sqlx::query("UPDATE public.workspace_runtime_quotas SET active_execution_count=$2,revision=revision+1
                WHERE workspace_id=$1")
                .bind(workspace).bind(count)
                .execute(&mut *tx.transaction).await.map_err(storage_error)?;
        }
        tx.commit().await?;
        Ok(drift)
    }

    /**
     * Thực hiện một vòng runtime bounded cho tenant của worker, phục hồi từ DB sau restart.
     * Param: workspace — scope do composition worker cấp, không nhận từ user session.
     * Output: true khi có tiến độ đã commit. Mỗi loại việc dùng transaction riêng để giữ lease ngắn.
     * MQTT dùng publisher final-claim của Command, tách khỏi vòng admission và history này.
     */
    pub async fn advance_rule_runtime(&self, workspace: Uuid) -> Result<bool, ApplicationError> {
        let cancelled = self.advance_rule_runtime_invalidation(workspace).await?;
        let overridden = self.advance_rule_manual_override(workspace).await?;
        let commands = self.advance_rule_command_results(workspace).await?;
        let local = self.advance_rule_local_action(workspace).await? != WaitProgress::Idle;
        let automation = self.advance_rule_automation(workspace).await?;
        let evidence = self.advance_rule_late_evidence(workspace).await?;
        Ok(cancelled
            || overridden
            || commands
            || local
            || evidence
            || matches!(
                automation,
                AutomationProgress::Admitted(_) | AutomationProgress::FinishedWithoutCommand
            ))
    }
}

impl PgUnitOfWork {
    /**
     * Khóa quota sau Workspace nhưng trước RuleRuntime, cùng thứ tự trigger 0007 giữ lúc ghi execution.
     * Input: workspace từ current authority transaction; không cấp quyền từ quota.
     * Output: fence quota để caller đọc lại rule/condition/source; drift được xử lý trước admission.
     */
    pub(crate) async fn lock_execution_capacity(
        &mut self,
        workspace: Uuid,
    ) -> Result<PendingExecutionCapacity, ApplicationError> {
        // Workspace fence đã giữ ngăn một admission khác đổi counter; seed thiếu không thay hàng hiện hành.
        sqlx::query("INSERT INTO public.workspace_runtime_quotas(workspace_id) VALUES($1) ON CONFLICT DO NOTHING")
            .bind(workspace).execute(&mut *self.transaction).await.map_err(storage_error)?;
        let recorded = sqlx::query_scalar(
            "SELECT active_execution_count::bigint FROM public.workspace_runtime_quotas
            WHERE workspace_id=$1 FOR UPDATE",
        )
        .bind(workspace)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(PendingExecutionCapacity {
            workspace,
            recorded,
        })
    }

    /**
     * Ghi durable decision hoặc execution + action rows + first job + rate unit trong cùng transaction.
     * Input: quota đã khóa đúng thứ tự, pin từ source/evaluator, mint_keys dùng canonical action-runtime v1.
     * Output: replay/skip/start/rate-limited/stale; caller finalize rule_trigger_receipt và source lease trước commit.
     */
    pub(crate) async fn stage_execution_admission(
        &mut self,
        quota: PendingExecutionCapacity,
        candidate: &VerifiedExecution<'_>,
        mint_keys: impl FnOnce(Uuid, &JsonValue) -> Result<Vec<String>, ApplicationError>,
        correlation: Uuid,
    ) -> Result<ExecutionAdmission, ApplicationError> {
        if candidate.workspace != quota.workspace
            || candidate.generation <= 0
            || candidate.stable_trigger.is_empty()
            || !candidate.definition_snapshot.is_object()
            || !candidate.trigger_snapshot.is_object()
        {
            return Err(ApplicationError::InvalidInput);
        }
        // Replay chỉ đọc row của đúng rule/version/key sau IAM. Không tạo quota slot hay rate unit mới.
        let existing = sqlx::query_scalar(
            "SELECT rule_execution_id FROM public.rule_executions
                WHERE workspace_id=$1 AND rule_id=$2 AND rule_version_id=$3 AND trigger_key=$4",
        )
        .bind(candidate.workspace)
        .bind(candidate.rule)
        .bind(candidate.version)
        .bind(candidate.stable_trigger)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if let Some(execution) = existing {
            return Ok(ExecutionAdmission::Replay(execution));
        }

        // Đọc quyền/version từ DB và giữ RuleRuntime đến khi receipt đã finalize; không tin job snapshot.
        let authority: Option<(i64, i64, Option<DateTime<Utc>>, bool)> = sqlx::query_as(
            "SELECT m.current_grant_generation,m.authorization_version,t.cooldown_until,
                coalesce((t.cooldown_rule_version_id,t.cooldown_trigger_key,t.cooldown_generation)
                    =($4,$6,$5),false)
            FROM public.rules r JOIN public.rule_runtime t USING(workspace_id,rule_id)
            JOIN public.workspaces w USING(workspace_id)
            JOIN public.memberships m ON (m.workspace_id,m.user_id)=(r.workspace_id,r.owner_user_id)
            JOIN public.membership_grants g ON (g.workspace_id,g.user_id,g.grant_generation)
                =(m.workspace_id,m.user_id,m.current_grant_generation)
            JOIN public.users u ON u.user_id=m.user_id
            WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3
              AND r.lifecycle_status='ENABLED' AND r.active_rule_version_id=$4
              AND t.current_rule_version_id=$4 AND t.active_generation=$5
              AND w.status='ACTIVE' AND u.account_status='ACTIVE' AND NOT u.must_change_password
              AND m.status='ACTIVE' AND g.revoked_at IS NULL FOR UPDATE OF r,t",
        )
        .bind(candidate.workspace)
        .bind(candidate.rule)
        .bind(candidate.owner)
        .bind(candidate.version)
        .bind(candidate.generation)
        .bind(candidate.stable_trigger)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let Some((grant, authorization_version, cooldown_until, matches_reservation)) = authority
        else {
            return Ok(ExecutionAdmission::Stale);
        };
        let (active_count, rule_busy): (i64, bool) = sqlx::query_as(
            "SELECT count(*),coalesce(bool_or(rule_id=$2),false)
             FROM public.rule_executions WHERE workspace_id=$1 AND state IN ('RUNNING','WAITING')",
        )
        .bind(candidate.workspace)
        .bind(candidate.rule)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let now: DateTime<Utc> = sqlx::query_scalar("SELECT clock_timestamp()")
            .fetch_one(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        if now > candidate.source_expires_at {
            return Ok(ExecutionAdmission::Stale);
        }
        // Một rule đang WAIT giữ slot của chính nó, nên distinct trigger cần receipt SKIPPED_BUSY.
        let skip = match execution_capacity(rule_busy, quota.recorded, active_count) {
            CapacityDecision::SkippedBusy => Some("SKIPPED_BUSY"),
            CapacityDecision::SkippedWorkspaceCap => Some("SKIPPED_WORKSPACE_CAP"),
            CapacityDecision::Reconciling => return Err(ApplicationError::Unavailable),
            CapacityDecision::Available
                if cooldown_until.is_some_and(|until| until > now)
                    && !(candidate.owns_threshold_reservation && matches_reservation) =>
            {
                Some("SKIPPED_COOLDOWN")
            }
            CapacityDecision::Available => None,
        };
        let rate = if skip.is_none() {
            let rate = self
                .rule_rate_window(
                    candidate.workspace,
                    candidate.rule,
                    ExecutionRateKind::Execution,
                    now,
                )
                .await?;
            if rate.0 >= ExecutionRateKind::Execution.cap() {
                self.disable_for_rate(
                    RateRule {
                        workspace: candidate.workspace,
                        rule: candidate.rule,
                        version: candidate.version,
                        generation: candidate.generation,
                    },
                    ExecutionRateKind::Execution,
                    rate.0,
                    now,
                    correlation,
                )
                .await?;
                return Ok(ExecutionAdmission::RateLimited);
            }
            Some(rate.1)
        } else {
            None
        };

        let execution = Uuid::new_v4();
        // Trigger 0007 sở hữu counter delta, nên adapter không tăng quota thêm lần thứ hai.
        sqlx::query("INSERT INTO public.rule_executions(workspace_id,rule_execution_id,rule_id,rule_version_id,
            trigger_key,state,admitted_at,deadline_at,ended_at,owner_user_id_snapshot,failure_reason,
            history_revision,history_updated_at,rule_generation_snapshot,owner_grant_generation_snapshot,owner_authorization_version)
            VALUES($1,$2,$3,$4,$5,CASE WHEN $8::text IS NULL THEN 'RUNNING' ELSE 'SKIPPED' END,
            $6,$6::timestamptz+interval '15 minutes',CASE WHEN $8 IS NOT NULL THEN $6 END,$7,$8,1,$6,$9,$10,$11)")
            .bind(candidate.workspace).bind(execution).bind(candidate.rule).bind(candidate.version)
            .bind(candidate.stable_trigger).bind(now).bind(candidate.owner).bind(skip).bind(candidate.generation)
            .bind(grant).bind(authorization_version).execute(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query("INSERT INTO public.rule_execution_snapshots(workspace_id,rule_execution_id,input_snapshot,
            condition_trace,definition_snapshot,trigger_snapshot) VALUES($1,$2,$3,$4,$5,$6)")
            .bind(candidate.workspace).bind(execution).bind(Json(candidate.input_snapshot)).bind(Json(candidate.trace))
            .bind(candidate.definition_snapshot).bind(candidate.trigger_snapshot)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        let Some(rate_time) = rate else {
            if !candidate.initiated_by_session {
                self.stage_source_execution_audit(candidate, execution, now, correlation, skip)
                    .await?;
            }
            self.stage_execution_wake(candidate.workspace, execution, now)
                .await?;
            return Ok(ExecutionAdmission::Skipped(execution));
        };

        let keys = mint_keys(execution, candidate.definition_snapshot)?;
        self.stage_execution_actions(
            candidate.workspace,
            candidate.version,
            execution,
            &keys,
            now,
        )
        .await?;
        sqlx::query(
            "INSERT INTO public.rule_rate_admissions(workspace_id,rule_id,rule_version_id,kind,
            stable_intent_id,episode_generation,admitted_at) VALUES($1,$2,$3,'EXECUTION',$4,$5,$6)",
        )
        .bind(candidate.workspace)
        .bind(candidate.rule)
        .bind(candidate.version)
        .bind(candidate.stable_trigger)
        .bind(candidate.generation)
        .bind(rate_time)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if !candidate.owns_threshold_reservation {
            // Chỉ admission mới trả cooldown chung từ mốc nhận đã khóa, không động vào armed/hold.
            sqlx::query("UPDATE public.rule_runtime t SET cooldown_until=$4::timestamptz+make_interval(secs=>v.cooldown_seconds),
                runtime_revision=t.runtime_revision+1,cooldown_rule_version_id=NULL,cooldown_trigger_key=NULL,cooldown_generation=NULL
                FROM public.rule_versions v WHERE (t.workspace_id,t.rule_id,t.current_rule_version_id)
                  =(v.workspace_id,v.rule_id,v.rule_version_id) AND t.workspace_id=$1 AND t.rule_id=$2 AND t.current_rule_version_id=$3")
                .bind(candidate.workspace).bind(candidate.rule).bind(candidate.version).bind(now)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        }
        if !candidate.initiated_by_session {
            self.stage_source_execution_audit(candidate, execution, now, correlation, None)
                .await?;
        }
        self.stage_execution_wake(candidate.workspace, execution, now)
            .await?;
        Ok(ExecutionAdmission::Started(execution))
    }

    /// Chuyển ERROR_DISABLED ở cap Command từ cùng RuleRuntime fence của cap execution.
    pub(crate) async fn disable_rule_command_rate(
        &mut self,
        intake: &RuleTriggerIntake,
        count: i64,
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        self.disable_for_rate(
            RateRule {
                workspace: intake.workspace_id,
                rule: intake.rule_id,
                version: intake.rule_version_id,
                generation: intake.generation,
            },
            ExecutionRateKind::Command,
            count,
            now,
            Uuid::new_v4(),
        )
        .await
    }

    /// Lưu audit quyết định nguồn trong cùng transaction, chỉ chứa resource và owner đã xác minh.
    async fn stage_source_execution_audit(
        &mut self,
        candidate: &VerifiedExecution<'_>,
        execution: Uuid,
        now: DateTime<Utc>,
        correlation: Uuid,
        skip: Option<&str>,
    ) -> Result<(), ApplicationError> {
        sqlx::query("INSERT INTO public.audit_events(audit_event_id,workspace_id,event_type,outcome,resource_type,
            resource_id,correlation_id,occurred_at,reason_code,redacted_diff,client_type)
            VALUES($1,$2,CASE WHEN $8::text IS NULL THEN 'RULE_EXECUTION_ADMITTED' ELSE 'RULE_EXECUTION_SKIPPED' END,
                'SUCCESS','RULE_EXECUTION',$3,$4,$5,coalesce($8,'ADMITTED'),
                jsonb_build_object('schema_version',1,'actor_type','SYSTEM','phase','INTENT',
                    'result',CASE WHEN $8 IS NULL THEN 'ADMITTED' ELSE 'DENIED' END,'entry_point','WORKER',
                    'sourceEventId',$3::text,'ruleOwnerId',$6::uuid,'ruleVersionId',$7::uuid), 'UNKNOWN')")
            .bind(Uuid::new_v4()).bind(candidate.workspace).bind(execution.to_string()).bind(correlation)
            .bind(now).bind(candidate.owner).bind(candidate.version).bind(skip)
            .execute(&mut *self.transaction).await.map_err(|_| ApplicationError::AuditUnavailable)?;
        Ok(())
    }

    /**
     * Đếm cửa sổ FEAT036 sau current rule lock; khóa theo rule thay vì phiên bản publish.
     * Input: workspace/rule, loại admission và DB clock sau lock.
     * Output: số hàng đã commit trong cửa sổ và mốc monotonic để ghi candidate mới.
     */
    pub(crate) async fn rule_rate_window(
        &mut self,
        workspace: Uuid,
        rule: Uuid,
        kind: ExecutionRateKind,
        observed_at: DateTime<Utc>,
    ) -> Result<(i64, DateTime<Utc>), ApplicationError> {
        let previous: Option<DateTime<Utc>> = sqlx::query_scalar(
            "SELECT max(admitted_at)
            FROM public.rule_rate_admissions WHERE workspace_id=$1 AND rule_id=$2",
        )
        .bind(workspace)
        .bind(rule)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let (from, to) = rate_bounds(observed_at, previous);
        let count = sqlx::query_scalar("SELECT count(*) FROM public.rule_rate_admissions
            WHERE workspace_id=$1 AND rule_id=$2 AND kind=$3 AND admitted_at>$4 AND admitted_at<=$5")
            .bind(workspace).bind(rule).bind(kind.as_str()).bind(from).bind(to)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        Ok((count, to))
    }

    /**
     * Chuyển rule tới ERROR_DISABLED và ghi diagnostic, audit, cancel wake cùng commit khi chạm cap.
     * Input: nguồn đã giữ rule/runtime fence, kind/count và correlation của quyết định đã kiểm.
     * Output: barrier bền vững cho pending action; lệnh đã final claim vẫn được đối soát độc lập.
     */
    async fn disable_for_rate(
        &mut self,
        candidate: RateRule,
        kind: ExecutionRateKind,
        count: i64,
        now: DateTime<Utc>,
        correlation: Uuid,
    ) -> Result<(), ApplicationError> {
        // Rule published pointer giữ nguyên. Runtime đổi generation để final gate thấy mọi action pending đã cũ.
        let revision: i64 = sqlx::query_scalar("UPDATE public.rules SET lifecycle_status='ERROR_DISABLED',
            active_rule_version_id=NULL,revision=revision+1,updated_at=$4
            WHERE workspace_id=$1 AND rule_id=$2 AND lifecycle_status='ENABLED' AND active_rule_version_id=$3
            RETURNING revision")
            .bind(candidate.workspace).bind(candidate.rule).bind(candidate.version).bind(now)
            .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        let changed = sqlx::query(
            "UPDATE public.rule_runtime SET current_rule_version_id=NULL,
            active_generation=active_generation+1,error_disabled_reason='RULE_RATE_LIMITED'
            WHERE workspace_id=$1 AND rule_id=$2 AND active_generation=$3",
        )
        .bind(candidate.workspace)
        .bind(candidate.rule)
        .bind(candidate.generation)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Conflict);
        }
        crate::rule_draft::append_rule_invalidation(
            self,
            candidate.workspace,
            candidate.rule,
            revision,
            now,
            correlation,
        )
        .await
        .map_err(|_| ApplicationError::Unavailable)?;
        let event = self
            .stage_rule_event(
                candidate.workspace,
                candidate.rule,
                RuleEventIntent::RateLimited {
                    kind,
                    generation: candidate.generation,
                },
                now,
            )
            .await
            .map_err(|_| ApplicationError::Unavailable)?;
        // SYSTEM audit chỉ chứa metadata cố định, không gắn phiên hoặc text của rule vào chẩn đoán.
        sqlx::query("INSERT INTO public.audit_events(audit_event_id,workspace_id,event_type,outcome,resource_type,
            resource_id,correlation_id,occurred_at,reason_code,redacted_diff,client_type)
            VALUES($1,$2,'RULE_RATE_LIMITED','SUCCESS','RULE',$3,$4,$5,'RULE_RATE_LIMITED',
                jsonb_build_object('schema_version',1,'actor_type','SYSTEM','phase','MUTATION','result','COMMITTED',
                    'rateKind',$6::text,'count',$7::bigint,'windowSeconds',60,'eventId',$8::uuid,'revision',$9::bigint),
                'UNKNOWN')")
            .bind(Uuid::new_v4()).bind(candidate.workspace).bind(candidate.rule.to_string()).bind(correlation)
            .bind(now).bind(kind.as_str()).bind(count).bind(event.event_id).bind(revision)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        let outbox = Uuid::new_v4();
        sqlx::query("WITH wake AS (
            INSERT INTO public.outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload,created_at)
            VALUES($1,$2,$3,'RULE_RUNTIME_INVALIDATED',1,
                jsonb_build_object('workspaceId',$2::uuid,'ruleId',$4::uuid,'ruleGeneration',$5::bigint,
                    'reason','RULE_RATE_LIMITED'),$6) RETURNING outbox_event_id
            ) INSERT INTO public.outbox_consumptions(outbox_event_id,consumer_code,available_at)
              SELECT outbox_event_id,'RULE_RUNTIME_CANCELLATION',$6 FROM wake")
            .bind(outbox).bind(candidate.workspace).bind(format!("rule-runtime-invalidated:{}:{}",candidate.rule,candidate.generation))
            .bind(candidate.rule).bind(candidate.generation).bind(now)
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }

    /// Tạo snapshot history và nguồn stable key chỉ từ version đã publish, kể cả thứ tự action.
    pub(crate) async fn execution_definition(
        &mut self,
        workspace: Uuid,
        rule: Uuid,
        version: Uuid,
    ) -> Result<JsonValue, ApplicationError> {
        sqlx::query_scalar("SELECT jsonb_build_object(
            'schemaVersion',v.schema_version,'ruleVersionId',v.rule_version_id,
            'trigger',v.trigger_config||jsonb_build_object('type',v.trigger_type),
            'conditions',v.condition_ast,'policy',jsonb_build_object('priority',v.priority,
                'cooldownSeconds',v.cooldown_seconds,'onFailure',v.on_failure,'executionDeadlineSeconds',900),
            'actions',coalesce((SELECT jsonb_agg(jsonb_build_object('id',a.action_definition_id,'type',a.action_type)
                || CASE a.action_type
                  WHEN 'WAIT' THEN jsonb_build_object('seconds',a.wait_seconds)
                  WHEN 'SET_VALUE' THEN jsonb_build_object('deviceId',a.target_device_id,'stream',a.target_stream_key,'value',a.target_value)
                  WHEN 'NOTIFY' THEN jsonb_build_object('message',a.notification_config->'message')
                END ORDER BY a.action_position)
              FROM public.rule_version_actions a WHERE (a.workspace_id,a.rule_version_id)=(v.workspace_id,v.rule_version_id)), '[]'::jsonb))
            FROM public.rule_versions v WHERE (v.workspace_id,v.rule_id,v.rule_version_id)=($1,$2,$3)")
            .bind(workspace).bind(rule).bind(version).fetch_one(&mut *self.transaction).await.map_err(storage_error)
    }

    /**
     * Pin actuator epochs có thứ tự và stage toàn chuỗi action trước khi một job có thể claim.
     * Input: workspace/version/execution đã kiểm từ admission, stable keys theo index, DB clock.
     * Output: đúng một READY và các successor BLOCKED hoặc rollback khi mất input pin.
     */
    async fn stage_execution_actions(
        &mut self,
        workspace: Uuid,
        version: Uuid,
        execution: Uuid,
        keys: &[String],
        now: DateTime<Utc>,
    ) -> Result<(), ApplicationError> {
        // Khóa device trước actuator theo tuple cố định để manual/auto không chụp epoch giữa một mutation.
        sqlx::query("SELECT d.device_id FROM public.devices d WHERE d.workspace_id=$1 AND EXISTS (
            SELECT 1 FROM public.rule_version_actions v WHERE v.workspace_id=$1 AND v.rule_version_id=$2
              AND (v.target_device_id,v.target_template_version_id)=(d.device_id,d.template_version_id))
            ORDER BY d.device_id FOR SHARE OF d")
            .bind(workspace).bind(version).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        sqlx::query("WITH epoch AS MATERIALIZED (
            SELECT s.device_id,s.stream_key,s.manual_epoch FROM public.actuator_states s
            WHERE s.workspace_id=$1 AND EXISTS (SELECT 1 FROM public.rule_version_actions v
               WHERE v.workspace_id=$1 AND v.rule_version_id=$2 AND
                 (v.target_device_id,v.target_stream_key)=(s.device_id,s.stream_key))
            ORDER BY s.device_id,s.stream_key FOR SHARE OF s
            ) INSERT INTO public.execution_actuator_snapshots(workspace_id,rule_execution_id,device_id,stream_key,manual_epoch_at_start)
              SELECT $1,$3,device_id,stream_key,manual_epoch FROM epoch")
            .bind(workspace).bind(version).bind(execution).execute(&mut *self.transaction).await.map_err(storage_error)?;
        let rows = sqlx::query("SELECT v.action_position,v.action_type,s.device_id IS NOT NULL AS epoch_present
            FROM public.rule_version_actions v LEFT JOIN public.execution_actuator_snapshots s
              ON(s.workspace_id,s.rule_execution_id,s.device_id,s.stream_key)=(v.workspace_id,$3,v.target_device_id,v.target_stream_key)
            WHERE v.workspace_id=$1 AND v.rule_version_id=$2 ORDER BY v.action_position")
            .bind(workspace).bind(version).bind(execution).fetch_all(&mut *self.transaction).await.map_err(storage_error)?;
        if rows.len() != keys.len() || !(1..=5).contains(&rows.len()) {
            return Err(ApplicationError::Unavailable);
        }
        for (index, (key, row)) in keys.iter().zip(&rows).enumerate() {
            let position: i32 = row.try_get("action_position").map_err(storage_error)?;
            let kind: &str = row.try_get("action_type").map_err(storage_error)?;
            let epoch: bool = row.try_get("epoch_present").map_err(storage_error)?;
            if usize::try_from(position).ok() != Some(index) || (kind == "SET_VALUE" && !epoch) {
                return Err(ApplicationError::Unavailable);
            }
            sqlx::query("INSERT INTO public.action_executions(workspace_id,rule_execution_id,action_position,
                action_execution_id,rule_version_id,state,stable_action_id)
                VALUES($1,$2,$3,$4,$5,CASE WHEN $3=0 THEN 'READY' ELSE 'BLOCKED' END,$6)")
                .bind(workspace).bind(execution).bind(position).bind(Uuid::new_v4()).bind(version).bind(key)
                .execute(&mut *self.transaction).await.map_err(storage_error)?;
        }
        sqlx::query("INSERT INTO public.action_jobs(workspace_id,rule_execution_id,action_position,state,due_at)
            VALUES($1,$2,0,'READY',$3)")
            .bind(workspace).bind(execution).bind(now).execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}
