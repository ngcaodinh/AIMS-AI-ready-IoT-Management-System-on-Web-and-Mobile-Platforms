//! Chuyển occurrence lịch đã pin vào cùng admission transaction với các trigger khác.

use chrono::{DateTime, TimeDelta, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction},
    rule_evaluation::{RuleEvaluationTransaction, RuleTriggerIntake},
};
use iot_domain::{
    rule_condition::{Truth, evaluate_conditions},
    rule_schedule::{DueDecision, check_schedule_due},
};
use sqlx::types::JsonValue;
use uuid::Uuid;

use crate::{
    ConditionTraceDocument, PgIdentityStore, RuleActionKeys,
    rule_runtime::{ExecutionAdmission, VerifiedExecution},
    storage_error,
};

impl PgIdentityStore {
    /**
     * Chốt tối đa một occurrence đã lưu từ scheduler FEAT026, không chạy bù khi quá grace.
     * Param: workspace — tenant do worker cấu hình, không nhận từ client.
     * Param: action_keys — hàm tạo stable ID từ version và definition đã snapshot.
     * Output: true khi occurrence và quyết định admission đã commit; lock wait không kéo dài grace.
     */
    pub async fn advance_rule_schedule(
        &self,
        workspace: Uuid,
        action_keys: RuleActionKeys,
    ) -> Result<bool, ApplicationError> {
        // Đọc locator ngoài transaction để không giữ occurrence trước account hoặc Runtime lock.
        let locator: Option<(Uuid, Uuid, String, DateTime<Utc>, i64)> = sqlx::query_as(
            "SELECT r.rule_id,o.rule_version_id,o.occurrence_key,o.scheduled_at,t.active_generation
             FROM public.schedule_occurrences o
             JOIN public.rule_versions v USING(workspace_id,rule_version_id)
             JOIN public.rules r ON (r.workspace_id,r.rule_id)=(v.workspace_id,v.rule_id)
             JOIN public.rule_runtime t ON (t.workspace_id,t.rule_id)=(r.workspace_id,r.rule_id)
             WHERE o.workspace_id=$1 AND v.trigger_type='SCHEDULE' AND o.state='PENDING'
               AND t.current_rule_version_id=o.rule_version_id
               AND o.scheduled_at<=clock_timestamp() AND o.occurrence_key ~ '^[0-9a-f]{64}$'
             ORDER BY o.scheduled_at,o.occurrence_key LIMIT 1",
        )
        .bind(workspace)
        .fetch_optional(&self.pool)
        .await
        .map_err(storage_error)?;
        let Some((rule, version, key, due_at, generation)) = locator else {
            return Ok(false);
        };
        // FEAT026 dùng grace 5 giây, tính từ instant gốc thay vì clock sau khi claim.
        let expires = due_at
            .checked_add_signed(TimeDelta::seconds(5))
            .ok_or(ApplicationError::Unavailable)?;
        let intake = RuleTriggerIntake {
            workspace_id: workspace,
            rule_id: rule,
            rule_version_id: version,
            stable_trigger_id: key,
            intake_expires_at: expires,
            generation,
        };
        let mut tx = self.begin().await?;
        let authorization = match tx.lock_rule_admission(&intake).await {
            Ok(fence) => Some(fence),
            Err(ApplicationError::Forbidden) => None,
            Err(error) => return Err(error),
        };
        // Claim và chốt trong cùng transaction, nên mất process trước commit giữ đúng occurrence PENDING.
        let due: Option<DateTime<Utc>> = sqlx::query_scalar(
            "SELECT scheduled_at FROM public.schedule_occurrences
             WHERE workspace_id=$1 AND rule_version_id=$2 AND occurrence_key=$3 AND state='PENDING'
             FOR UPDATE",
        )
        .bind(workspace)
        .bind(version)
        .bind(&intake.stable_trigger_id)
        .fetch_optional(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        if due != Some(due_at) {
            return Ok(false);
        }
        let now = tx.evaluation_now().await?;
        let (state, execution) = match (authorization, check_schedule_due(due_at, now)) {
            (_, DueDecision::NotDue) => return Ok(false),
            (Some((fence, quota)), DueDecision::WithinGrace) if fence.current => {
                let frame = tx.evaluation_snapshot(&intake, &fence).await?;
                let trace = evaluate_conditions(&frame.conditions, &frame.snapshot)
                    .map_err(|_| ApplicationError::Unavailable)?;
                let trigger: JsonValue = sqlx::types::JsonValue::Object(
                    [
                        ("type".into(), "SCHEDULE".into()),
                        (
                            "occurrenceId".into(),
                            intake.stable_trigger_id.clone().into(),
                        ),
                        ("dueAt".into(), due_at.to_rfc3339().into()),
                    ]
                    .into_iter()
                    .collect(),
                );
                if tx.evaluation_now().await? > expires {
                    ("SKIPPED", None)
                } else if trace.root_truth != Truth::True {
                    let id = tx
                        .stage_no_match_execution(&intake, &fence, trace, frame.evidence)
                        .await?;
                    tx.stage_no_match_history(&intake, id, Some(&trigger))
                        .await?;
                    ("SKIPPED", Some(id))
                } else {
                    let trace = ConditionTraceDocument::from(trace);
                    let definition = tx.execution_definition(workspace, rule, version).await?;
                    let candidate = VerifiedExecution {
                        workspace,
                        rule,
                        version,
                        owner: fence.owner,
                        generation,
                        stable_trigger: &intake.stable_trigger_id,
                        source_expires_at: expires,
                        owns_threshold_reservation: false,
                        initiated_by_session: false,
                        input_snapshot: &frame.evidence,
                        trace: &trace,
                        definition_snapshot: &definition,
                        trigger_snapshot: &trigger,
                    };
                    match tx
                        .stage_execution_admission(
                            quota,
                            &candidate,
                            |id, definition| action_keys(version, id, definition),
                            Uuid::new_v4(),
                        )
                        .await?
                    {
                        ExecutionAdmission::Started(id) => ("ADMITTED", Some(id)),
                        ExecutionAdmission::Skipped(id) => ("SKIPPED", Some(id)),
                        ExecutionAdmission::Stale | ExecutionAdmission::RateLimited => {
                            ("SKIPPED", None)
                        }
                        ExecutionAdmission::Replay(_) => return Err(ApplicationError::Conflict),
                    }
                }
            }
            _ => ("SKIPPED", None),
        };
        sqlx::query(
            "UPDATE public.schedule_occurrences SET state=$4,rule_execution_id=$5
            WHERE (workspace_id,rule_version_id,occurrence_key)=($1,$2,$3) AND state='PENDING'",
        )
        .bind(workspace)
        .bind(version)
        .bind(&intake.stable_trigger_id)
        .bind(state)
        .bind(execution)
        .execute(&mut *tx.transaction)
        .await
        .map_err(storage_error)?;
        tx.commit().await?;
        Ok(true)
    }
}
