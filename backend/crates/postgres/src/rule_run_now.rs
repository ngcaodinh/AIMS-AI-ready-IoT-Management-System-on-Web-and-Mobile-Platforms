//! RunNow do user xác nhận; replay có current auth, admission dùng cùng UoW với source TRUE.

use chrono::{DateTime, Utc};
use iot_application::{
    error::ApplicationError,
    ports::{IdentityStore, IdentityTransaction, WorkspaceTransaction},
    rule_evaluation::{RuleEvaluationTransaction, RuleTriggerIntake},
};
use iot_domain::{
    identity::{ClientType, SessionProof},
    rule_condition::{Truth, evaluate_conditions},
};
use sqlx::types::JsonValue;
use uuid::Uuid;

use crate::{
    ConditionTraceDocument, PgIdentityStore, RuleActionKeys,
    rule_runtime::{ExecutionAdmission, VerifiedExecution},
    storage_error,
};

/// Digest chỉ dựng tại boundary HTTP; không mang raw Idempotency-Key qua storage.
pub struct RunNowIntent<'a> {
    pub rule: Uuid,
    pub version: Option<Uuid>,
    pub key_digest: &'a [u8; 32],
    pub body_digest: &'a [u8; 32],
    pub correlation: Uuid,
}

#[derive(Debug)]
pub enum RunNowError {
    Application(ApplicationError),
    RuleDisabled,
    RuleNotPublished,
    VersionChanged,
}

impl From<ApplicationError> for RunNowError {
    /// Giữ nguyên lỗi session, scope, idempotency hoặc transaction của application.
    fn from(error: ApplicationError) -> Self {
        Self::Application(error)
    }
}

impl PgIdentityStore {
    /**
     * Chốt một RunNow hoặc replay receipt 24 giờ sau khi xác thực lại owner. Không gọi network.
     * Input: session proof, workspace selector, request digest và bộ tạo action key đã xác thực.
     * Output: body ADMITTED/SKIPPED gốc đã commit; lỗi version, lifecycle hoặc key không tạo action.
     */
    pub async fn admit_run_now(
        &self,
        proof: &SessionProof,
        workspace: Uuid,
        intent: RunNowIntent<'_>,
        action_keys: RuleActionKeys,
    ) -> Result<JsonValue, RunNowError> {
        let mut tx = self.begin().await?;
        let locked = tx.lock_session(proof).await?;
        let principal = locked
            .session
            .authorize(&locked.account, proof, locked.observed_at, false)
            .map_err(ApplicationError::from)?;
        let scope = tx
            .lock_workspace(workspace, principal.user_id())
            .await?
            .authorize(&principal, false)
            .map_err(ApplicationError::from)?;
        let owner = scope.user_id;
        let current: Option<(Option<Uuid>,Option<Uuid>,Option<i64>)> = sqlx::query_as("SELECT r.published_rule_version_id,
            CASE WHEN r.lifecycle_status='ENABLED' THEN r.active_rule_version_id END,t.active_generation
            FROM public.rules r LEFT JOIN public.rule_runtime t USING(workspace_id,rule_id)
            WHERE r.workspace_id=$1 AND r.rule_id=$2 AND r.owner_user_id=$3")
            .bind(workspace).bind(intent.rule).bind(owner).fetch_optional(&mut *tx.transaction).await.map_err(storage_error)?;
        let Some((published, active, generation)) = current else {
            return Err(ApplicationError::ResourceNotFound.into());
        };
        // Workspace serialize mọi mutation liên quan, nên scope và dữ liệu replay không thể đổi giữa hai bước.
        let route = format!("RULE_RUN_V1:{}", intent.rule);
        let now = tx.evaluation_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        let stored: Option<(Vec<u8>,JsonValue)> = sqlx::query_as("SELECT request_digest,sanitized_result
            FROM public.workspace_idempotency_records WHERE workspace_id=$1 AND user_id=$2 AND route_key=$3
              AND key_digest=$4 AND state='COMPLETED' AND response_status=202 AND expires_at>$5")
            .bind(workspace).bind(owner).bind(&route).bind(intent.key_digest.as_slice()).bind(now)
            .fetch_optional(&mut *tx.transaction).await.map_err(storage_error)?;
        if let Some((digest, response)) = stored {
            if digest != intent.body_digest.as_slice() {
                return Err(ApplicationError::IdempotencyConflict.into());
            }
            tx.commit().await?;
            return Ok(response);
        }
        if published.is_none() {
            return Err(RunNowError::RuleNotPublished);
        }
        let Some(version) = active else {
            return Err(RunNowError::RuleDisabled);
        };
        if intent.version.is_some_and(|selected| selected != version) {
            return Err(RunNowError::VersionChanged);
        }
        let intake = RuleTriggerIntake {
            workspace_id: workspace,
            rule_id: intent.rule,
            rule_version_id: version,
            generation: generation.ok_or(ApplicationError::Unavailable)?,
            stable_trigger_id: format!("MANUAL:{}", Uuid::new_v4()),
            intake_expires_at: DateTime::<Utc>::MAX_UTC,
        };
        let (fence, quota) = tx.lock_rule_admission(&intake).await?;
        if fence.owner != owner || !fence.current {
            return Err(RunNowError::VersionChanged);
        }
        let frame = tx.evaluation_snapshot(&intake, &fence).await?;
        let trace = evaluate_conditions(&frame.conditions, &frame.snapshot)
            .map_err(|_| ApplicationError::Unavailable)?;
        let now = tx.evaluation_now().await?;
        locked
            .session
            .authorize(&locked.account, proof, now, false)
            .map_err(ApplicationError::from)?;
        let trigger = object([
            ("type", "MANUAL".into()),
            ("ruleVersionId", version.to_string().into()),
        ]);
        let (execution, reason) = if trace.root_truth != Truth::True {
            let execution = tx
                .stage_no_match_execution(&intake, &fence, trace, frame.evidence)
                .await?;
            tx.stage_no_match_history(&intake, execution, Some(&trigger))
                .await?;
            (None, "NO_MATCH".to_owned())
        } else {
            let trace = ConditionTraceDocument::from(trace);
            let definition = tx
                .execution_definition(workspace, intent.rule, version)
                .await?;
            let candidate = VerifiedExecution {
                workspace,
                rule: intent.rule,
                version,
                owner,
                generation: intake.generation,
                stable_trigger: &intake.stable_trigger_id,
                source_expires_at: intake.intake_expires_at,
                owns_threshold_reservation: false,
                initiated_by_session: true,
                input_snapshot: &frame.evidence,
                trace: &trace,
                definition_snapshot: &definition,
                trigger_snapshot: &trigger,
            };
            match tx
                .stage_execution_admission(
                    quota,
                    &candidate,
                    |execution, definition| action_keys(version, execution, definition),
                    intent.correlation,
                )
                .await?
            {
                ExecutionAdmission::Started(id) => (Some(id), "ADMITTED".to_owned()),
                ExecutionAdmission::Skipped(id) => {
                    let reason = sqlx::query_scalar("SELECT failure_reason FROM public.rule_executions WHERE workspace_id=$1 AND rule_execution_id=$2")
                        .bind(workspace).bind(id).fetch_one(&mut *tx.transaction).await.map_err(storage_error)?;
                    (None, reason)
                }
                ExecutionAdmission::RateLimited => (None, "RULE_RATE_LIMITED".to_owned()),
                ExecutionAdmission::Replay(_) | ExecutionAdmission::Stale => {
                    return Err(ApplicationError::Conflict.into());
                }
            }
        };
        let response = if let Some(execution) = execution {
            object([
                ("status", "ADMITTED".into()),
                ("executionId", execution.to_string().into()),
                ("versionId", version.to_string().into()),
                ("triggerId", intake.stable_trigger_id.into()),
                ("correlationId", intent.correlation.to_string().into()),
            ])
        } else {
            object([
                ("status", "SKIPPED".into()),
                ("reasonCode", reason.clone().into()),
            ])
        };
        let changed = sqlx::query("INSERT INTO public.workspace_idempotency_records(workspace_id,idempotency_record_id,user_id,
            route_key,key_digest,request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
            VALUES($1,$2,$3,$4,$5,$6,$7,$7::timestamptz+interval '24 hours','COMPLETED',202,$8)
            ON CONFLICT(workspace_id,user_id,route_key,key_digest) WHERE user_id IS NOT NULL DO UPDATE
            SET request_digest=EXCLUDED.request_digest,admitted_at=EXCLUDED.admitted_at,expires_at=EXCLUDED.expires_at,
                state=EXCLUDED.state,response_status=EXCLUDED.response_status,sanitized_result=EXCLUDED.sanitized_result
            WHERE workspace_idempotency_records.expires_at<=EXCLUDED.admitted_at")
            .bind(workspace).bind(Uuid::new_v4()).bind(owner).bind(route).bind(intent.key_digest.as_slice())
            .bind(intent.body_digest.as_slice()).bind(now).bind(&response)
            .execute(&mut *tx.transaction).await.map_err(storage_error)?;
        if changed.rows_affected() != 1 {
            return Err(ApplicationError::Conflict.into());
        }
        // Audit lưu USER từ session; correlation và scoped execution do server tạo, không có raw key/definition.
        let client = match principal.client_type() {
            ClientType::Web => "WEB",
            ClientType::Android => "ANDROID",
            ClientType::Ios => "IOS",
        };
        sqlx::query("INSERT INTO public.audit_events(audit_event_id,workspace_id,actor_user_id,session_id,event_type,outcome,
            resource_type,resource_id,correlation_id,occurred_at,reason_code,redacted_diff,client_type)
            VALUES($1,$2,$3,$4,'RULE_RUN_NOW','SUCCESS','RULE',$5,$6,$7,$8,
                jsonb_build_object('schema_version',1,'entry_point','HTTP','actor_type','USER','phase','INTENT',
                 'result',CASE WHEN $9::uuid IS NULL THEN 'DENIED' ELSE 'ADMITTED' END,'executionId',$9::uuid,
                 'ruleVersionId',$10::uuid),$11)")
            .bind(Uuid::new_v4()).bind(workspace).bind(owner).bind(principal.session_id()).bind(intent.rule.to_string())
            .bind(intent.correlation).bind(now).bind(reason).bind(execution).bind(version).bind(client)
            .execute(&mut *tx.transaction).await.map_err(|_| ApplicationError::AuditUnavailable)?;
        tx.commit().await?;
        Ok(response)
    }
}

/// Tạo JSON nhỏ theo danh sách trường wire cố định, không serialize secret hay request gốc.
fn object<const N: usize>(fields: [(&str, JsonValue); N]) -> JsonValue {
    JsonValue::Object(
        fields
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect(),
    )
}
