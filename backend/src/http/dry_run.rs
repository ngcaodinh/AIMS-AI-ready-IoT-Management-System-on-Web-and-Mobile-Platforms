//! HTTP FEAT029 chỉ gắn ở composition được cấp budget từ bên ngoài.

use std::{
    collections::BTreeMap,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use axum::{
    Extension, Json, Router,
    extract::{Path, Request, State},
    response::{IntoResponse, Response},
    routing::post,
};
use iot_application::{
    rule_draft::MAX_RULE_REVISION,
    rule_dry_run::{DryRunInputMode, DryRunReadRequest, DryRunSource},
};
use serde_json::{Value, json, value::RawValue};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use super::{
    HttpError, HttpState, allowed_fields, no_store, owner_config, parse_json_object,
    read_json_bytes, rules, templates,
};
use crate::{
    adapters::rule_version_digest::canonical_definition,
    rule_preview::{self, PreviewError, PreviewRequest, PreviewSource, SampleInput},
};

#[derive(Clone)]
pub struct DryRunBudget {
    limit: Duration,
    permits: Arc<Semaphore>,
}

impl DryRunBudget {
    /// Nhận timeout và concurrency từ composition đã định mức; không dùng default ngầm.
    pub fn new(limit: Duration, concurrency: usize) -> Option<Self> {
        if limit.is_zero() || !(1..=Semaphore::MAX_PERMITS).contains(&concurrency) {
            return None;
        }
        Some(Self {
            limit,
            permits: Arc::new(Semaphore::new(concurrency)),
        })
    }
}

/// Lắp route riêng để public provider không thừa hưởng budget của fixture.
pub(super) fn routes(budget: DryRunBudget) -> Router<HttpState> {
    Router::new()
        .route("/api/v1/rules/{id}/dry-run", post(handle))
        .layer(Extension(budget))
}

struct CancelOnDrop(Arc<AtomicBool>);

impl Drop for CancelOnDrop {
    /// Khi caller rời request hoặc hết deadline, báo evaluator dừng tại checkpoint kế tiếp.
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// Bao toàn bộ request trong một deadline và trả no-store cho mọi outcome.
async fn handle(
    State(state): State<HttpState>,
    Extension(budget): Extension<DryRunBudget>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    let mut reply = run(state, budget, id, request).await.into_response();
    no_store(&mut reply);
    reply
}

/// Giữ permit từ parse tới CPU completion, kể cả nếu worker đã tách khỏi response.
async fn run(
    state: HttpState,
    budget: DryRunBudget,
    id: String,
    request: Request,
) -> Result<Json<Value>, HttpError> {
    let cutoff = Instant::now()
        .checked_add(budget.limit)
        .ok_or_else(budget_error)?;
    let permit = budget
        .permits
        .try_acquire_owned()
        .map_err(|_| budget_error())?;
    let cancel = CancelOnDrop(Arc::new(AtomicBool::new(false)));
    let result = tokio::time::timeout_at(
        tokio::time::Instant::from_std(cutoff),
        prepare_and_evaluate(state, id, request, cutoff, permit, cancel.0.clone()),
    )
    .await;
    result.map_err(|_| budget_error())?
}

/// Parse strict body, kiểm scope/CAS trong read-only snapshot rồi gọi evaluator thuần.
async fn prepare_and_evaluate(
    state: HttpState,
    id: String,
    request: Request,
    cutoff: Instant,
    permit: OwnedSemaphorePermit,
    cancelled: Arc<AtomicBool>,
) -> Result<Json<Value>, HttpError> {
    let headers = request.headers().clone();
    let (proof, workspace_id) = rules::rule_session(&state, &headers, true).await?;
    let rule_id = templates::exact_uuid(&id, "/id", 400)?;
    let bytes = read_json_bytes(request).await?;
    let mut fields = parse_json_object(&bytes)?;
    allowed_fields(
        &fields,
        &[
            "draft",
            "versionId",
            "samples",
            "liveSnapshot",
            "simulatedClock",
        ],
    )?;
    // Giữ lexeme số từ đúng object đã kiểm duplicate và giới hạn size.
    let raw: BTreeMap<String, Box<RawValue>> =
        serde_json::from_slice(&bytes).map_err(|_| invalid_input("/"))?;
    let (source, draft_hash, published_id) =
        match (fields.remove("draft"), fields.remove("versionId")) {
            (Some(Value::Object(draft)), None) => {
                let (definition, _) = rules::candidate(None, draft)?;
                let mut normalized = canonical_definition(
                    raw.get("draft").ok_or_else(|| invalid_input("/draft"))?,
                    None,
                )
                .map_err(|_| invalid_input("/draft"))?;
                normalized["name"] = json!(definition.name);
                (DryRunSource::Draft { definition }, Some(normalized), None)
            }
            (None, Some(Value::String(version))) => {
                let version_id = templates::exact_uuid(&version, "/versionId", 422)?;
                (
                    DryRunSource::Published { version_id },
                    None,
                    Some(version_id),
                )
            }
            _ => return Err(invalid_input("/draft")),
        };
    let (mode, samples) = match (fields.remove("liveSnapshot"), fields.remove("samples")) {
        (Some(Value::Bool(true)), None) => (DryRunInputMode::LiveSnapshot, Vec::new()),
        (None, Some(Value::Array(array))) if array.len() <= 1000 => {
            let original = raw
                .get("samples")
                .ok_or_else(|| invalid_input("/samples"))?;
            let samples: Vec<SampleInput> =
                serde_json::from_str(original.get()).map_err(|_| invalid_input("/samples"))?;
            (DryRunInputMode::Samples, samples)
        }
        _ => return Err(invalid_input("/samples")),
    };
    let simulated_at = match fields.remove("simulatedClock") {
        None => None,
        Some(Value::String(wire)) => {
            Some(rule_preview::parse_utc(&wire).ok_or_else(|| invalid_input("/simulatedClock"))?)
        }
        _ => return Err(invalid_input("/simulatedClock")),
    };
    let remaining = cutoff
        .checked_duration_since(Instant::now())
        .ok_or_else(budget_error)?;
    let captured = state
        .dry_run
        .capture(
            DryRunReadRequest {
                proof: &proof,
                workspace_id,
                rule_id,
                source,
                mode,
                simulated_at,
                maximum_db_time: remaining,
            },
            || owner_config::if_match(&headers, MAX_RULE_REVISION),
        )
        .await?;
    let source = match (draft_hash, published_id, captured.source_revision) {
        (Some(normalized), None, Some(revision)) => PreviewSource::Draft {
            rule_id,
            revision,
            normalized,
        },
        (None, Some(version_id), None) => PreviewSource::Published {
            rule_id,
            version_id,
        },
        _ => return Err(HttpError::unavailable()),
    };
    let response = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        rule_preview::evaluate(
            PreviewRequest {
                workspace_id,
                source,
                mode,
                samples,
            },
            captured,
            || cancelled.load(Ordering::Relaxed) || Instant::now() >= cutoff,
        )
    })
    .await
    .map_err(|_| HttpError::unavailable())?;
    response.map(Json).map_err(|error| match error {
        PreviewError::BudgetExceeded => budget_error(),
        PreviewError::InvalidInput => invalid_input("/samples"),
        PreviewError::StorageFacts => HttpError::unavailable(),
    })
}

/// Mã timeout thống nhất giữa hết deadline và instance đang đầy, không trả kết quả một phần.
fn budget_error() -> HttpError {
    HttpError {
        details: json!({"reason":"SIMULATION_BUDGET_EXCEEDED"}),
        ..HttpError::unavailable()
    }
}

/// Giữ lỗi input mô phỏng hữu hạn và tránh phản chiếu sample.
fn invalid_input(path: &'static str) -> HttpError {
    HttpError {
        details: json!({"fieldErrors":[{"path":path,"code":"INVALID"}]}),
        ..HttpError::code(422, "SIMULATION_INPUT_INVALID")
    }
}
