//! Candidate selection, deduplication, concurrency bounds, pre-dispatch journaling, and
//! drop-safe RAII settlement for read-only tool prefetching.

use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Instant,
};

use bistre_protocol::{BistreResult, ToolRiskTier, lock_or_recover};
use bistre_storage::{StorageHandle, ToolIntentState};
use serde_json::Value;

use super::PrefetchedToolCall;
use crate::{
    agent::{RunApprovalPolicy, UnattendedApproval},
    agent_tools::{ActiveToolCatalog, ToolPermission, parse_tool_arguments, permission_key},
    durability::{
        ToolPreDispatchInput, ToolPreDispatchOutcome, ToolReplaySafety, begin_tool_pre_dispatch,
        classify_tool_replay_safety,
    },
    engine_runs::StreamServices,
    off_worker::off_worker,
    replay_policy::StoredToolCall,
    tools::{ToolExecutionOutput, classify_tool_risk},
};

/// Upper bound on leading read-only tool calls prefetched concurrently in a single turn.
pub(crate) const MAX_PREFETCH_CALLS: usize = 8;

pub(super) type ReadyPrefetchCall = (usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome);

pub(super) struct PrefetchCtx<'a> {
    pub(super) storage: &'a Arc<StorageHandle>,
    pub(super) services: &'a StreamServices,
    pub(super) catalog: &'a ActiveToolCatalog,
    pub(super) thread_id: &'a str,
    pub(super) run_id: &'a str,
}

pub(super) fn elapsed_ms(started: Instant) -> i64 {
    i64::try_from(started.elapsed().as_millis()).unwrap_or(0)
}

pub(super) struct PendingPrefetch {
    call_id: String,
    step_seq: u32,
    pre_dispatch: ToolPreDispatchOutcome,
}

impl PendingPrefetch {
    pub(super) fn into_prefetched(
        self,
        outcome: BistreResult<ToolExecutionOutput>,
        duration_ms: i64,
    ) -> PrefetchedToolCall {
        PrefetchedToolCall {
            outcome,
            duration_ms,
            pre_dispatch: self.pre_dispatch,
            step_seq: self.step_seq,
        }
    }
}

/// Scoped RAII guard owning every pre-dispatched prefetch handle outside `JoinSet` tasks.
/// On normal return (including cancel or `JoinError`), callers drain `pending` for atomic
/// commit in `tool_batch/`. If the prefetch future is dropped before returning, `Drop` settles
/// every remaining SQLite step and intent row (offloaded via `spawn_blocking` inside Tokio).
pub(super) struct PrefetchSettlementGuard {
    storage: Arc<StorageHandle>,
    run_id: String,
    pub(super) started: Instant,
    pub(super) pending: HashMap<usize, PendingPrefetch>,
    #[cfg(test)]
    pub(super) on_settled: Option<Arc<tokio::sync::Notify>>,
}

impl PrefetchSettlementGuard {
    pub(super) fn new(storage: &Arc<StorageHandle>, run_id: &str, capacity: usize) -> Self {
        Self {
            storage: Arc::clone(storage),
            run_id: run_id.to_owned(),
            started: Instant::now(),
            pending: HashMap::with_capacity(capacity),
            #[cfg(test)]
            on_settled: None,
        }
    }

    pub(super) fn register(
        &mut self,
        idx: usize,
        call_id: String,
        step_seq: u32,
        pre_dispatch: ToolPreDispatchOutcome,
    ) {
        self.pending.insert(
            idx,
            PendingPrefetch {
                call_id,
                step_seq,
                pre_dispatch,
            },
        );
    }

    pub(super) fn drain_cancelled(&mut self) -> HashMap<usize, PrefetchedToolCall> {
        let fallback_dur = elapsed_ms(self.started);
        let mut out = HashMap::with_capacity(self.pending.len());
        for (idx, item) in std::mem::take(&mut self.pending) {
            out.insert(
                idx,
                item.into_prefetched(
                    Err(crate::tool_spill::err_stream("cancelled")),
                    fallback_dur,
                ),
            );
        }
        out
    }
}

impl Drop for PrefetchSettlementGuard {
    fn drop(&mut self) {
        if self.pending.is_empty() {
            return;
        }
        let pending = std::mem::take(&mut self.pending);
        let duration_ms = elapsed_ms(self.started);
        let storage = Arc::clone(&self.storage);
        let run_id = self.run_id.clone();
        #[cfg(test)]
        let on_settled = self.on_settled.take();
        let finish = move || {
            let now_ms = crate::turn_context::utc_now_unix_ms();
            let output_json = r#"{"error":"prefetch_dropped"}"#.to_owned();
            for (_, item) in pending {
                if let Some(step_id) = item.pre_dispatch.step_id {
                    let res = storage.complete_run_step(
                        step_id,
                        bistre_protocol::RunStepStatus::Cancelled,
                        output_json.clone(),
                        duration_ms,
                    );
                    crate::events::note_write("prefetch_drop_step_settle", res);
                }
                let res = storage.transition_tool_execution_intent(
                    run_id.clone(),
                    item.call_id,
                    ToolIntentState::Failed,
                    now_ms,
                );
                crate::events::note_write("prefetch_drop_intent_settle", res);
            }
            #[cfg(test)]
            if let Some(notify) = on_settled {
                notify.notify_one();
            }
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(crate::task_spawn::spawn_blocking_on_erased(&handle, finish));
        } else {
            finish();
        }
    }
}

/// Selects the leading contiguous, deduplicated, and resource-bounded prefix of eligible
/// read-only tool calls for concurrent pre-execution.
pub(super) fn select_eligible_prefetch_calls(
    ctx: &PrefetchCtx<'_>,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
    now_ms: i64,
) -> Vec<(usize, StoredToolCall, Value)> {
    let mut eligible = Vec::new();
    let mut seen_call_ids = HashSet::new();
    let mut seen_signatures = HashSet::new();

    for (idx, call) in calls.iter().enumerate() {
        if eligible.len() >= MAX_PREFETCH_CALLS {
            break;
        }
        if classify_tool_replay_safety(&call.name) != ToolReplaySafety::ReplaySafe
            || !matches!(call.name.as_str(), "read" | "grep" | "glob")
            || run_policy.decide(&call.name) == UnattendedApproval::Skip
        {
            break;
        }
        let Some(args) = parse_tool_arguments(&call.arguments_json) else {
            break;
        };
        let Ok(canonical_args) = serde_json::to_string(&args) else {
            break;
        };
        if !seen_call_ids.insert(call.call_id.as_str())
            || !seen_signatures.insert((call.name.as_str(), canonical_args))
        {
            break;
        }
        let tier = ToolRiskTier::Tier0ReadOnly;
        if classify_tool_risk(&call.name, &args) != tier
            || ctx
                .services
                .broker
                .verify_tool_capability(
                    ctx.catalog,
                    ctx.thread_id,
                    ctx.run_id,
                    &call.name,
                    tier,
                    &args,
                    now_ms,
                )
                .is_err()
            || matches!(
                ctx.catalog
                    .permissions
                    .get(permission_key(&call.name))
                    .copied(),
                Some(ToolPermission::Off | ToolPermission::Ask)
            )
            || lock_or_recover(&ctx.services.thread_auto_approvals, "approval_memory")
                .was_denied(ctx.run_id, &call.name, &args)
        {
            break;
        }
        eligible.push((idx, call.clone(), args));
    }
    eligible
}

pub(super) async fn collect_prefetch_candidates(
    ctx: &PrefetchCtx<'_>,
    base_step_seq: u32,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
) -> Vec<ReadyPrefetchCall> {
    let now_ms = ctx.services.now_unix_ms();
    let eligible = select_eligible_prefetch_calls(ctx, run_policy, calls, now_ms);
    if eligible.len() < 2 {
        return Vec::new();
    }
    let mut claimed = Vec::with_capacity(eligible.len());
    for (idx, call, args) in eligible {
        let permit = ctx.services.broker.issue(ctx.thread_id, &call.name, &args);
        if ctx
            .services
            .broker
            .claim(&permit, ctx.thread_id, &call.name, &args)
            .is_err()
        {
            break;
        }
        let step_seq = base_step_seq.saturating_add(u32::try_from(idx + 1).unwrap_or(u32::MAX));
        claimed.push((idx, call, args, step_seq));
    }
    if claimed.is_empty() {
        return Vec::new();
    }
    let rid = ctx.run_id.to_owned();
    let journal = off_worker(ctx.storage, move |s| {
        let mut ready = Vec::with_capacity(claimed.len());
        for (idx, call, args, step_seq) in claimed {
            let input = ToolPreDispatchInput {
                run_id: &rid,
                step_index: step_seq,
                call_id: &call.call_id,
                tool_name: &call.name,
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                arguments_json: &call.arguments_json,
                now_ms,
            };
            let Ok(pre_dispatch) = begin_tool_pre_dispatch(s, &input) else {
                break;
            };
            ready.push((idx, call, args, step_seq, pre_dispatch));
        }
        Ok(ready)
    });
    match journal.await {
        Ok(ready) => ready,
        Err(err) => {
            tracing::warn!(%err, "prefetch pre-dispatch journaling failed; skipping prefetch");
            Vec::new()
        }
    }
}
