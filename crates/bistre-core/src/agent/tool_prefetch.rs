//! Pre-execution pipeline for leading contiguous read-only tool calls, enforcing policy,
//! unattended-run rules, workspace-hook presence, and secondary-root confinement BEFORE
//! spawning any concurrent future.

mod plan;

use std::{collections::HashMap, sync::Arc, time::Instant};

#[cfg(any(test, feature = "replay-harness"))]
use bistre_protocol::ToolRiskTier;
use bistre_protocol::{BistreResult, TrustPreset};
use bistre_storage::StorageHandle;
#[cfg(test)]
use bistre_storage::ToolIntentState;

#[cfg(test)]
use crate::tools::classify_tool_risk;
use crate::{
    agent::RunApprovalPolicy, agent_tools::ActiveToolCatalog, durability::ToolPreDispatchOutcome,
    engine_runs::StreamServices, off_worker::off_worker, providers::AtomicStopSignal,
    replay_policy::StoredToolCall, tools::ToolExecutionOutput,
};
#[cfg(test)]
use plan::MAX_PREFETCH_CALLS;
use plan::{
    PrefetchCtx, PrefetchSettlementGuard, ReadyPrefetchCall, collect_prefetch_candidates,
    elapsed_ms,
};

/// Result of one prefetched read-only tool call that already claimed its single broker permit
/// and recorded `Executing` via `begin_tool_pre_dispatch` before running.
pub(crate) struct PrefetchedToolCall {
    pub outcome: BistreResult<ToolExecutionOutput>,
    pub duration_ms: i64,
    pub pre_dispatch: ToolPreDispatchOutcome,
    pub step_seq: u32,
}

type PrefetchTaskResult = (usize, BistreResult<ToolExecutionOutput>, i64);

/// Pre-executes the leading contiguous run of auto-approved, replay-safe read-only calls
/// (`read`, `grep`, `glob`) concurrently when `calls.len() >= 2` and no pre-tool
/// workspace hooks are active across any workspace root.
/// Each prefetched call claims exactly one broker permit and journals `Executing` via
/// `begin_tool_pre_dispatch` BEFORE spawning execution.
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
    if cancel_flag.is_stopped() {
        return guard.drain_cancelled();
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
    let mut to_spawn = Vec::with_capacity(ready.len());
    for (idx, call, args, step_seq, pre_dispatch) in ready {
        guard.register(idx, call.call_id.clone(), step_seq, pre_dispatch);
        to_spawn.push((idx, call, args));
    }
    if cancel_flag.is_stopped() {
        return guard.drain_cancelled();
    }
    let mut join_set = crate::task_spawn::ErasedJoinSet::new();
    for (idx, call, args) in to_spawn {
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
                while join_set.join_next().await.is_some() {}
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

#[cfg(test)]
#[path = "tool_prefetch_tests.rs"]
mod tests;
