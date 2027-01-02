//! Mid-stream speculative read-only tool prefetching.
//!
//! Spawns strictly pure, local, `Tier0ReadOnly` + `ReplaySafe` leading tool calls as soon as
//! their SSE arguments finalize mid-stream, without touching SQLite `run_steps` or
//! `tool_execution_intents` until the parent turn commits and enters `tool_batch`.
//! Dropping this handle aborts every in-flight speculative task with zero database residue.

use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Instant,
};

use bistre_protocol::TrustPreset;
use bistre_storage::StorageHandle;

use super::PrefetchTaskResult;
use super::plan::{MAX_PREFETCH_CALLS, PrefetchCtx, elapsed_ms, validate_prefetch_call};
use crate::{
    agent::RunApprovalPolicy, agent_tools::ActiveToolCatalog, engine_runs::StreamServices,
    off_worker::off_worker, providers::AtomicStopSignal, replay_policy::StoredToolCall,
};

#[derive(Debug, Clone, PartialEq, Eq)]
struct SpeculativeFingerprint {
    call_id: String,
    name: String,
    arguments_json: String,
}

impl SpeculativeFingerprint {
    fn from_call(call: &StoredToolCall) -> Self {
        Self {
            call_id: call.call_id.clone(),
            name: call.name.clone(),
            arguments_json: call.arguments_json.clone(),
        }
    }

    fn matches(&self, call: &StoredToolCall) -> bool {
        self.call_id == call.call_id
            && self.name == call.name
            && self.arguments_json == call.arguments_json
    }
}

/// Owns bounded mid-stream speculative read-only tool tasks launched during SSE decoding.
pub(crate) struct SpeculativePrefetcher {
    storage: Arc<StorageHandle>,
    services: StreamServices,
    catalog: ActiveToolCatalog,
    cancel_flag: Arc<AtomicStopSignal>,
    thread_id: String,
    run_id: String,
    run_policy: RunApprovalPolicy,
    seen_call_ids: HashSet<String>,
    seen_signatures: HashSet<(String, String)>,
    sealed: bool,
    fingerprints: HashMap<usize, SpeculativeFingerprint>,
    handles: HashMap<usize, tokio::task::AbortHandle>,
    join_set: crate::task_spawn::ErasedJoinSet<PrefetchTaskResult>,
}

impl SpeculativePrefetcher {
    /// Checks all turn-level safety preconditions (valid capability token, trust preset,
    /// no unreadable policy, no pending steer lane, no workspace pre-tool hooks, no replay
    /// recorder/transport) once before opening an SSE stream.
    pub(crate) async fn try_prepare(
        storage: &Arc<StorageHandle>,
        services: &StreamServices,
        catalog: &ActiveToolCatalog,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        run_policy: &RunApprovalPolicy,
    ) -> Option<Self> {
        #[cfg(any(test, feature = "replay-harness"))]
        if services.tool_transport.is_some() || services.replay_recorder.is_some() {
            return None;
        }
        let token = catalog.capability_token.as_ref()?;
        let Ok(verified) = services
            .broker
            .authority()
            .verify(token, services.now_unix_ms())
        else {
            return None;
        };
        let preset = verified.claims().trust_preset;
        if catalog.policy_unreadable
            || matches!(preset, TrustPreset::Off | TrustPreset::Strict)
            || cancel_flag.is_stopped()
        {
            return None;
        }
        let tid = thread_id.to_owned();
        let has_steer = match off_worker(storage, move |s| {
            Ok(crate::turn_context::has_pending_steer_lane(s, &tid))
        })
        .await
        {
            Ok(pending) => pending,
            Err(err) => {
                tracing::warn!(%err, "speculative prefetch steer-lane check failed; disabling");
                return None;
            }
        };
        if has_steer
            || crate::agent_approvals::has_any_workspace_hooks(catalog.effective_hook_roots()).await
        {
            return None;
        }
        Some(Self {
            storage: Arc::clone(storage),
            services: services.clone(),
            catalog: catalog.clone(),
            cancel_flag: Arc::clone(cancel_flag),
            thread_id: thread_id.to_owned(),
            run_id: run_id.to_owned(),
            run_policy: run_policy.clone(),
            seen_call_ids: HashSet::new(),
            seen_signatures: HashSet::new(),
            sealed: false,
            fingerprints: HashMap::new(),
            handles: HashMap::new(),
            join_set: crate::task_spawn::ErasedJoinSet::new(),
        })
    }

    /// Invoked synchronously from the SSE stream loop when a tool call finishes decoding.
    /// Launches only the leading contiguous prefix of pure read-only calls up to
    /// [`MAX_PREFETCH_CALLS`]; seals permanently on the first ineligible call.
    pub(crate) fn on_tool_call(&mut self, idx: usize, call: &StoredToolCall) {
        if self.sealed
            || self.fingerprints.len() >= MAX_PREFETCH_CALLS
            || idx != self.fingerprints.len()
            || self.cancel_flag.is_stopped()
        {
            self.sealed = true;
            return;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            self.sealed = true;
            return;
        }
        let ctx = PrefetchCtx {
            storage: &self.storage,
            services: &self.services,
            catalog: &self.catalog,
            thread_id: &self.thread_id,
            run_id: &self.run_id,
        };
        let now_ms = self.services.now_unix_ms();
        let Some(args) = validate_prefetch_call(
            &ctx,
            &self.run_policy,
            call,
            now_ms,
            &mut self.seen_call_ids,
            &mut self.seen_signatures,
        ) else {
            self.sealed = true;
            return;
        };
        self.fingerprints
            .insert(idx, SpeculativeFingerprint::from_call(call));
        let storage_c = Arc::clone(&self.storage);
        let services_c = self.services.clone();
        let catalog_c = self.catalog.clone();
        let cancel_c = Arc::clone(&self.cancel_flag);
        let tid_c = self.thread_id.clone();
        let rid_c = self.run_id.clone();
        let tool_name = call.name.clone();
        let handle = self.join_set.spawn(async move {
            let started = Instant::now();
            let (cancel, _guard) = crate::mcp::mcp_cancel::cancellation_token_from_flag(&cancel_c);
            let res = crate::agent_tools::dispatch_single_tool(
                &storage_c,
                &services_c,
                &catalog_c,
                &tid_c,
                &rid_c,
                None,
                &tool_name,
                &args,
                None,
                &cancel,
            )
            .await;
            (idx, 0_u64, res, elapsed_ms(started))
        });
        self.handles.insert(idx, handle);
    }

    /// Returns `true` when `idx` was launched speculatively with the exact committed call
    /// fingerprint (`call_id`, `name`, `arguments_json`).
    #[must_use]
    pub(crate) fn matches_call(&self, idx: usize, call: &StoredToolCall) -> bool {
        self.fingerprints
            .get(&idx)
            .is_some_and(|fp| fp.matches(call))
    }

    /// Counts how many committed leading calls match an already-launched speculative read.
    #[must_use]
    pub(crate) fn matching_prefix_len(&self, calls: &[StoredToolCall]) -> usize {
        calls
            .iter()
            .enumerate()
            .take_while(|(idx, call)| self.matches_call(*idx, call))
            .count()
    }

    /// Transfers ownership of the running speculative [`crate::task_spawn::ErasedJoinSet`] and
    /// the subset of matching indices that are already running so `execute_prefetch_concurrent`
    /// spawns only the remaining non-speculative calls into the same join set.
    pub(super) fn into_join_set(
        mut self,
        target_indices: &HashSet<usize>,
        calls: &[StoredToolCall],
    ) -> (
        HashSet<usize>,
        crate::task_spawn::ErasedJoinSet<PrefetchTaskResult>,
    ) {
        let adopted: HashSet<usize> = self
            .fingerprints
            .iter()
            .filter_map(|(&idx, fp)| {
                (target_indices.contains(&idx)
                    && calls.get(idx).is_some_and(|call| fp.matches(call)))
                .then_some(idx)
            })
            .collect();
        for (idx, handle) in std::mem::take(&mut self.handles) {
            if !adopted.contains(&idx) {
                handle.abort();
            }
        }
        let join_set = std::mem::take(&mut self.join_set);
        (adopted, join_set)
    }
}

impl Drop for SpeculativePrefetcher {
    fn drop(&mut self) {
        self.join_set.abort_all();
    }
}
