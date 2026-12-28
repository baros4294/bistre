//! Pre-execution pipeline for leading contiguous read-only tool calls, enforcing policy,
//! unattended-run rules, workspace-hook presence, and secondary-root confinement BEFORE
//! spawning any concurrent future.

use std::{collections::HashMap, sync::Arc, time::Instant};

use bistre_protocol::{BistreResult, ToolRiskTier, TrustPreset, lock_or_recover};
use bistre_storage::{StorageHandle, ToolIntentState};
use serde_json::Value;

use crate::{
    agent::{RunApprovalPolicy, UnattendedApproval},
    agent_tools::{ActiveToolCatalog, ToolPermission, parse_tool_arguments, permission_key},
    durability::{
        ToolPreDispatchInput, ToolPreDispatchOutcome, ToolReplaySafety, begin_tool_pre_dispatch,
        classify_tool_replay_safety,
    },
    engine_runs::StreamServices,
    off_worker::off_worker,
    providers::AtomicStopSignal,
    replay_policy::StoredToolCall,
    tools::{ToolExecutionOutput, classify_tool_risk},
};

/// Result of one prefetched read-only tool call that already claimed its single broker permit
/// and recorded `Executing` via [`begin_tool_pre_dispatch`] before running.
pub(crate) struct PrefetchedToolCall {
    pub outcome: BistreResult<ToolExecutionOutput>,
    pub duration_ms: i64,
    pub pre_dispatch: ToolPreDispatchOutcome,
    pub step_seq: u32,
}

type ReadyPrefetchCall = (usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome);
type PrefetchTaskResult = (usize, BistreResult<ToolExecutionOutput>, i64);

struct PrefetchCtx<'a> {
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    catalog: &'a ActiveToolCatalog,
    thread_id: &'a str,
    run_id: &'a str,
}

fn elapsed_ms(started: Instant) -> i64 {
    i64::try_from(started.elapsed().as_millis()).unwrap_or(0)
}

/// Pre-executes the leading contiguous run of auto-approved, replay-safe read-only calls
/// (`read`, `grep`, `glob`) concurrently when `calls.len() >= 2` and no pre-tool
/// workspace hooks are active across any workspace root.
/// Each prefetched call claims exactly one broker permit and journals `Executing` via
/// [`begin_tool_pre_dispatch`] BEFORE spawning execution.
/// Non-idempotent network tools (`web_fetch`, `web_search`) are excluded so they never
/// execute before `begin_tool_pre_dispatch` persists `tool_execution_intents`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context, approval policy, and call batch for read-only prefetch."
)]
pub(crate) async fn prefetch_parallel_reads(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    cancel_flag: &Arc<AtomicStopSignal>,
    thread_id: &str,
    run_id: &str,
    base_step_seq: u32,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
) -> HashMap<usize, PrefetchedToolCall> {
    let out = HashMap::new();
    let Some(token) = catalog.capability_token.as_ref() else {
        return out;
    };
    let Ok(verified) = services
        .broker
        .authority()
        .verify(token, services.now_unix_ms())
    else {
        return out;
    };
    let preset = verified.claims().trust_preset;
    if calls.len() < 2
        || catalog.policy_unreadable
        || matches!(preset, TrustPreset::Off | TrustPreset::Strict)
        || cancel_flag.is_stopped()
    {
        return out;
    }
    let tid = thread_id.to_owned();
    let steer_res = off_worker(storage, move |s| {
        Ok(crate::turn_context::has_pending_steer_lane(s, &tid))
    })
    .await;
    let has_steer = match steer_res {
        Ok(pending) => pending,
        Err(err) => {
            tracing::warn!(%err, "prefetch steer-lane check failed; skipping prefetch");
            return out;
        }
    };
    if has_steer
        || crate::agent_approvals::has_any_workspace_hooks(catalog.effective_hook_roots()).await
    {
        return out;
    }
    let ctx = PrefetchCtx {
        storage,
        services,
        catalog,
        thread_id,
        run_id,
    };
    let ready = collect_prefetch_candidates(&ctx, base_step_seq, run_policy, calls).await;
    if ready.is_empty() {
        return out;
    }
    execute_ready_prefetch(&ctx, cancel_flag, ready).await
}

struct PendingPrefetch {
    call_id: String,
    step_seq: u32,
    pre_dispatch: ToolPreDispatchOutcome,
}

impl PendingPrefetch {
    fn into_prefetched(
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
struct PrefetchSettlementGuard {
    storage: Arc<StorageHandle>,
    run_id: String,
    started: Instant,
    pending: HashMap<usize, PendingPrefetch>,
    #[cfg(test)]
    on_settled: Option<Arc<tokio::sync::Notify>>,
}

impl PrefetchSettlementGuard {
    fn new(storage: &Arc<StorageHandle>, run_id: &str, capacity: usize) -> Self {
        Self {
            storage: Arc::clone(storage),
            run_id: run_id.to_owned(),
            started: Instant::now(),
            pending: HashMap::with_capacity(capacity),
            #[cfg(test)]
            on_settled: None,
        }
    }

    fn register(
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

async fn execute_ready_prefetch(
    ctx: &PrefetchCtx<'_>,
    cancel_flag: &Arc<AtomicStopSignal>,
    ready: Vec<ReadyPrefetchCall>,
) -> HashMap<usize, PrefetchedToolCall> {
    #[cfg(any(test, feature = "replay-harness"))]
    let record_meta = ctx.services.replay_recorder.as_ref().map(|_| {
        ready
            .iter()
            .map(|(idx, call, args, _, _)| (*idx, call.clone(), args.clone()))
            .collect::<Vec<_>>()
    });
    #[cfg(any(test, feature = "replay-harness"))]
    let out = if let Some(transport) = &ctx.services.tool_transport {
        execute_prefetch_via_transport(ctx, transport.as_ref(), cancel_flag, ready).await
    } else {
        execute_prefetch_concurrent(ctx, cancel_flag, ready).await
    };
    #[cfg(not(any(test, feature = "replay-harness")))]
    let out = execute_prefetch_concurrent(ctx, cancel_flag, ready).await;
    #[cfg(any(test, feature = "replay-harness"))]
    if let (Some(rec), Some(meta)) = (&ctx.services.replay_recorder, &record_meta) {
        let priv_res = off_worker(ctx.storage, |s| {
            Ok(crate::privacy_policy::load_private_requests_fail_closed(s))
        })
        .await;
        let private_requests = match priv_res {
            Ok(private) => private,
            Err(err) => {
                tracing::warn!(%err, "prefetch privacy-policy load failed; defaulting fail-closed");
                true
            }
        };
        let is_cancelled = cancel_flag.is_stopped();
        for (idx, call, args) in meta {
            if let Some(hit) = out.get(idx) {
                let tier = ToolRiskTier::Tier0ReadOnly;
                crate::run_machine::wire_replay::record_tool_outcome(
                    rec,
                    call,
                    args,
                    tier,
                    &hit.outcome,
                    is_cancelled,
                    private_requests,
                );
            }
        }
    }
    out
}

#[cfg(any(test, feature = "replay-harness"))]
async fn execute_prefetch_via_transport(
    ctx: &PrefetchCtx<'_>,
    transport: &dyn crate::run_machine::ToolExecutionTransport,
    cancel_flag: &Arc<AtomicStopSignal>,
    ready: Vec<ReadyPrefetchCall>,
) -> HashMap<usize, PrefetchedToolCall> {
    let mut guard = PrefetchSettlementGuard::new(ctx.storage, ctx.run_id, ready.len());
    let mut ordered = Vec::with_capacity(ready.len());
    for (idx, call, args, step_seq, pre_dispatch) in ready {
        guard.register(idx, call.call_id.clone(), step_seq, pre_dispatch);
        ordered.push((idx, call, args));
    }
    let mut out = HashMap::with_capacity(ordered.len());
    for (idx, call, args) in ordered {
        let started = Instant::now();
        let outcome = if cancel_flag.is_stopped() {
            Err(crate::tool_spill::err_stream("cancelled"))
        } else {
            transport
                .execute_tool(&call, &args, ToolRiskTier::Tier0ReadOnly, cancel_flag)
                .await
        };
        if let Some(item) = guard.pending.remove(&idx) {
            out.insert(idx, item.into_prefetched(outcome, elapsed_ms(started)));
        }
    }
    out
}

async fn execute_prefetch_concurrent(
    ctx: &PrefetchCtx<'_>,
    cancel_flag: &Arc<AtomicStopSignal>,
    ready: Vec<ReadyPrefetchCall>,
) -> HashMap<usize, PrefetchedToolCall> {
    let mut guard = PrefetchSettlementGuard::new(ctx.storage, ctx.run_id, ready.len());
    let mut join_set = crate::task_spawn::ErasedJoinSet::new();
    for (idx, call, args, step_seq, pre_dispatch) in ready {
        guard.register(idx, call.call_id.clone(), step_seq, pre_dispatch);
        let storage_c = Arc::clone(ctx.storage);
        let services_c = ctx.services.clone();
        let catalog_c = ctx.catalog.clone();
        let cancel_c = Arc::clone(cancel_flag);
        let tid_c = ctx.thread_id.to_owned();
        let rid_c = ctx.run_id.to_owned();
        join_set.spawn(async move {
            let started = Instant::now();
            let (cancel, _guard) =
                crate::mcp::mcp_cancel::CancellationToken::from_cancel_flag(&cancel_c);
            let res = super::agent_tools::dispatch_single_tool(
                &storage_c,
                &services_c,
                &catalog_c,
                &tid_c,
                &rid_c,
                None,
                &call.name,
                &args,
                None,
                &cancel,
            )
            .await;
            (idx, res, elapsed_ms(started))
        });
    }
    drive_prefetch_join_set(&mut guard, &mut join_set, cancel_flag).await
}

async fn drive_prefetch_join_set(
    guard: &mut PrefetchSettlementGuard,
    join_set: &mut crate::task_spawn::ErasedJoinSet<PrefetchTaskResult>,
    cancel_flag: &Arc<AtomicStopSignal>,
) -> HashMap<usize, PrefetchedToolCall> {
    let mut out = HashMap::with_capacity(guard.pending.len());
    let mut aborted_for_cancel = false;
    loop {
        tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                aborted_for_cancel = true;
                join_set.abort_all();
                break;
            }
            next = join_set.join_next() => match next {
                Some(Ok((idx, outcome, duration_ms))) => {
                    if let Some(item) = guard.pending.remove(&idx) {
                        out.insert(idx, item.into_prefetched(outcome, duration_ms));
                    }
                }
                Some(Err(join_err)) => {
                    tracing::warn!(%join_err, "read-only prefetch task panicked or aborted");
                }
                None => break,
            }
        }
    }
    let fallback_dur = elapsed_ms(guard.started);
    let cancelled = aborted_for_cancel || cancel_flag.is_stopped();
    for (idx, item) in std::mem::take(&mut guard.pending) {
        let outcome = Err(if cancelled {
            crate::tool_spill::err_stream("cancelled")
        } else {
            crate::tool_spill::err_internal("prefetch_task_failed")
        });
        out.insert(idx, item.into_prefetched(outcome, fallback_dur));
    }
    out
}

fn select_eligible_prefetch_calls(
    ctx: &PrefetchCtx<'_>,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
    now_ms: i64,
) -> Vec<(usize, StoredToolCall, Value)> {
    let mut eligible = Vec::new();
    for (idx, call) in calls.iter().enumerate() {
        if classify_tool_replay_safety(&call.name) != ToolReplaySafety::ReplaySafe
            || !matches!(call.name.as_str(), "read" | "grep" | "glob")
            || run_policy.decide(&call.name) == UnattendedApproval::Skip
        {
            break;
        }
        let Some(args) = parse_tool_arguments(&call.arguments_json) else {
            break;
        };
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

async fn collect_prefetch_candidates(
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

#[cfg(test)]
#[path = "tool_prefetch_tests.rs"]
mod tests;
