//! Concurrent read-only tool-segment prefetching for ephemeral subagent turns.
//!
//! Runs bounded (`<= MAX_PREFETCH_CALLS`) contiguous read-only calls inside a subagent's
//! `allowed_tools` allowlist concurrently without creating parent SQLite `run_steps` or
//! `tool_execution_intents` rows.

use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Instant,
};

use bistre_protocol::BistreResult;
use bistre_storage::StorageHandle;

use super::plan::{PrefetchCtx, elapsed_ms, select_eligible_prefetch_segment};
use super::prefetch_turn_preconditions_met;
use crate::{
    agent::RunApprovalPolicy, agent_tools::ActiveToolCatalog, engine_runs::StreamServices,
    providers::AtomicStopSignal, replay_policy::StoredToolCall, tools::ToolExecutionOutput,
};

/// Pre-executes a contiguous segment of `>= 2` allowlisted read-only calls for an ephemeral
/// subagent turn concurrently without writing parent SQLite `run_steps` or intent rows.
pub(crate) async fn prefetch_subagent_segment_reads(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    cancel_flag: &Arc<AtomicStopSignal>,
    thread_id: &str,
    run_id: &str,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
    start_idx: usize,
    allowed_tools: &[String],
) -> HashMap<usize, BistreResult<ToolExecutionOutput>> {
    let out = HashMap::new();
    #[cfg(any(test, feature = "replay-harness"))]
    if services.tool_transport.is_some() || services.replay_recorder.is_some() {
        return out;
    }
    if calls.len().saturating_sub(start_idx) < 2
        || !prefetch_turn_preconditions_met(
            storage,
            services,
            catalog,
            cancel_flag,
            thread_id,
            false,
        )
        .await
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
    let now_ms = services.now_unix_ms();
    let eligible = select_eligible_prefetch_segment(
        &ctx,
        run_policy,
        calls,
        start_idx,
        now_ms,
        Some(allowed_tools),
    );
    if eligible.len() < 2 {
        return out;
    }
    let mut claimed = Vec::with_capacity(eligible.len());
    for (idx, call, args) in eligible {
        let permit = services.broker.issue(thread_id, &call.name, &args);
        if services
            .broker
            .claim(&permit, thread_id, &call.name, &args)
            .is_err()
        {
            break;
        }
        claimed.push((idx, call, args));
    }
    if claimed.is_empty() {
        return out;
    }
    let mut pending: HashSet<usize> = claimed.iter().map(|(idx, _, _)| *idx).collect();
    let mut join_set = crate::task_spawn::ErasedJoinSet::new();
    for (idx, call, args) in claimed {
        let storage_c = Arc::clone(storage);
        let services_c = services.clone();
        let catalog_c = catalog.clone();
        let cancel_c = Arc::clone(cancel_flag);
        let tid_c = thread_id.to_owned();
        let rid_c = run_id.to_owned();
        join_set.spawn(async move {
            let started = Instant::now();
            let (cancel, _guard) = crate::mcp::mcp_cancel::cancellation_token_from_flag(&cancel_c);
            let res = crate::agent_tools::dispatch_single_tool(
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
    let mut results = HashMap::with_capacity(pending.len());
    let mut aborted = false;
    while !pending.is_empty() {
        tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                aborted = true;
                join_set.abort_all();
                while join_set.join_next().await.is_some() {}
                break;
            }
            next = join_set.join_next() => match next {
                Some(Ok((idx, outcome, _))) => {
                    if pending.remove(&idx) {
                        results.insert(idx, outcome);
                    }
                }
                Some(Err(err)) => {
                    tracing::warn!(%err, "subagent read-only prefetch task panicked or aborted");
                }
                None => break,
            }
        }
    }
    let cancelled = aborted || cancel_flag.is_stopped();
    for idx in pending {
        let err = if cancelled {
            crate::tool_spill::err_stream("cancelled")
        } else {
            crate::tool_spill::err_internal("prefetch_task_failed")
        };
        results.insert(idx, Err(err));
    }
    results
}
