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

/// Upper bound on read-only tool calls prefetched concurrently in a single segment.
pub(crate) const MAX_PREFETCH_CALLS: usize = 8;

/// Returns `true` strictly for pure, local, `Tier0ReadOnly` + `ReplaySafe` tools that have
/// zero external network or state-mutating side effects and dispatch via `dispatch_single_tool`.
#[must_use]
pub(crate) fn is_prefetchable_readonly_tool(name: &str) -> bool {
    matches!(
        name,
        "read" | "grep" | "glob" | "diff" | "history_search" | "history_open" | "mcp_schema"
    )
}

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
    pub(super) expected_gen: u64,
}

impl PendingPrefetch {
    pub(super) fn into_prefetched(
        self,
        outcome: BistreResult<ToolExecutionOutput>,
        duration_ms: i64,
    ) -> PrefetchedToolCall {
        PrefetchedToolCall {
            call_id: self.call_id,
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
                expected_gen: 1,
            },
        );
    }

    pub(super) fn mark_adopted(&mut self, idx: usize) {
        if let Some(entry) = self.pending.get_mut(&idx) {
            entry.expected_gen = 0;
        }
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

/// Validates a single tool call against all fail-closed read-only prefetch invariants:
/// replay safety, local read-only allowlist, unattended policy, valid JSON arguments,
/// per-segment call-id and canonical-signature deduplication, `Tier0ReadOnly` risk,
/// capability token scope, explicit tool permissions, and prior-denial memory.
pub(super) fn validate_prefetch_call(
    ctx: &PrefetchCtx<'_>,
    run_policy: &RunApprovalPolicy,
    call: &StoredToolCall,
    now_ms: i64,
    seen_call_ids: &mut HashSet<String>,
    seen_signatures: &mut HashSet<(String, String)>,
) -> Option<Value> {
    if classify_tool_replay_safety(&call.name) != ToolReplaySafety::ReplaySafe
        || !is_prefetchable_readonly_tool(&call.name)
        || run_policy.decide(&call.name) == UnattendedApproval::Skip
    {
        return None;
    }
    let args = parse_tool_arguments(&call.arguments_json)?;
    let Ok(canonical_args) = serde_json::to_string(&args) else {
        return None;
    };
    if !seen_call_ids.insert(call.call_id.clone())
        || !seen_signatures.insert((call.name.clone(), canonical_args))
    {
        return None;
    }
    let tier = ToolRiskTier::Tier0ReadOnly;
    let risk = if call.name == "mcp_schema" {
        ToolRiskTier::Tier0ReadOnly
    } else {
        classify_tool_risk(&call.name, &args)
    };
    if risk != tier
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
        return None;
    }
    Some(args)
}

/// Selects a contiguous, deduplicated, and resource-bounded segment of eligible read-only
/// tool calls starting at `start_idx` for concurrent pre-execution.
pub(super) fn select_eligible_prefetch_segment(
    ctx: &PrefetchCtx<'_>,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
    start_idx: usize,
    now_ms: i64,
    allowed_tools: Option<&[String]>,
) -> Vec<(usize, StoredToolCall, Value)> {
    let mut eligible = Vec::new();
    let mut seen_call_ids = HashSet::new();
    let mut seen_signatures = HashSet::new();

    for (offset, call) in calls.get(start_idx..).into_iter().flatten().enumerate() {
        if eligible.len() >= MAX_PREFETCH_CALLS {
            break;
        }
        if let Some(allowed) = allowed_tools
            && !allowed.iter().any(|name| name == &call.name)
        {
            break;
        }
        let Some(args) = validate_prefetch_call(
            ctx,
            run_policy,
            call,
            now_ms,
            &mut seen_call_ids,
            &mut seen_signatures,
        ) else {
            break;
        };
        eligible.push((start_idx + offset, call.clone(), args));
    }
    eligible
}

#[cfg(test)]
pub(super) async fn collect_prefetch_candidates(
    ctx: &PrefetchCtx<'_>,
    base_step_seq: u32,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
) -> Vec<ReadyPrefetchCall> {
    collect_prefetch_segment(ctx, base_step_seq, run_policy, calls, 0, 2).await
}

pub(super) async fn collect_prefetch_segment(
    ctx: &PrefetchCtx<'_>,
    base_step_seq: u32,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
    start_idx: usize,
    min_calls: usize,
) -> Vec<ReadyPrefetchCall> {
    let now_ms = ctx.services.now_unix_ms();
    let eligible =
        select_eligible_prefetch_segment(ctx, run_policy, calls, start_idx, now_ms, None);
    if eligible.len() < min_calls.max(1) {
        return Vec::new();
    }
    let mut claimed = Vec::with_capacity(eligible.len());
    for (seq_offset, (idx, call, args)) in eligible.into_iter().enumerate() {
        let permit = ctx.services.broker.issue(ctx.thread_id, &call.name, &args);
        if ctx
            .services
            .broker
            .claim(&permit, ctx.thread_id, &call.name, &args)
            .is_err()
        {
            break;
        }
        let step_seq =
            base_step_seq.saturating_add(u32::try_from(seq_offset + 1).unwrap_or(u32::MAX));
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
