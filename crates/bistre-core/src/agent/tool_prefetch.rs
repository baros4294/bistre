//! Pre-execution pipeline for leading contiguous read-only tool calls, enforcing policy,
//! unattended-run rules, workspace-hook presence, and secondary-root confinement BEFORE
//! spawning any concurrent future.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{BistreResult, ToolRiskTier, TrustPreset, lock_or_recover};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent::{RunApprovalPolicy, UnattendedApproval};
use crate::agent_tools::{ActiveToolCatalog, ToolPermission, parse_tool_arguments, permission_key};
use crate::durability::{
    ToolPreDispatchInput, ToolPreDispatchOutcome, ToolReplaySafety, begin_tool_pre_dispatch,
    classify_tool_replay_safety,
};
use crate::engine_runs::StreamServices;
use crate::replay_policy::StoredToolCall;
use crate::tools::classify_tool_risk;

/// Result of one prefetched read-only tool call that already claimed its single broker permit
/// and recorded `Executing` via [`begin_tool_pre_dispatch`] before running.
pub(crate) struct PrefetchedToolCall {
    pub outcome: BistreResult<crate::tools::ToolExecutionOutput>,
    pub duration_ms: i64,
    pub pre_dispatch: ToolPreDispatchOutcome,
    pub step_seq: u32,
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
    cancel_flag: &Arc<AtomicBool>,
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
    if calls.len() < 2
        || catalog.policy_unreadable
        || verified.claims().trust_preset == TrustPreset::Off
        || verified.claims().trust_preset == TrustPreset::Strict
        || cancel_flag.load(Ordering::SeqCst)
        || crate::turn_context::has_pending_steer_lane(storage, thread_id)
        || crate::agent_approvals::has_any_workspace_hooks(catalog.effective_hook_roots())
    {
        return out;
    }
    let ready = collect_prefetch_candidates(
        storage,
        services,
        catalog,
        thread_id,
        run_id,
        base_step_seq,
        run_policy,
        calls,
    );
    if ready.is_empty() {
        return out;
    }
    execute_ready_prefetch(
        storage,
        services,
        catalog,
        cancel_flag,
        thread_id,
        run_id,
        ready,
    )
    .await
}

struct PendingPrefetch {
    call_id: String,
    step_seq: u32,
    pre_dispatch: ToolPreDispatchOutcome,
}

/// Scoped RAII guard owning every pre-dispatched prefetch handle outside `JoinSet` tasks.
/// On normal return (including cancel or `JoinError`), callers drain `pending` via
/// [`Self::take_pending`] for atomic commit in `tool_batch.rs`. If the prefetch future is
/// dropped before returning, `Drop` settles every remaining SQLite step and intent row.
struct PrefetchSettlementGuard<'a> {
    storage: &'a StorageHandle,
    run_id: &'a str,
    started: Instant,
    pending: HashMap<usize, PendingPrefetch>,
}

impl<'a> PrefetchSettlementGuard<'a> {
    fn new(storage: &'a StorageHandle, run_id: &'a str, capacity: usize) -> Self {
        Self {
            storage,
            run_id,
            started: Instant::now(),
            pending: HashMap::with_capacity(capacity),
        }
    }

    fn insert(&mut self, idx: usize, item: PendingPrefetch) {
        self.pending.insert(idx, item);
    }

    fn remove(&mut self, idx: usize) -> Option<PendingPrefetch> {
        self.pending.remove(&idx)
    }

    fn take_pending(&mut self) -> HashMap<usize, PendingPrefetch> {
        std::mem::take(&mut self.pending)
    }
}

impl Drop for PrefetchSettlementGuard<'_> {
    fn drop(&mut self) {
        if self.pending.is_empty() {
            return;
        }
        let duration_ms = i64::try_from(self.started.elapsed().as_millis()).unwrap_or(0);
        let now_ms = crate::turn_context::utc_now_unix_ms();
        let output_json = serde_json::json!({ "error": "prefetch_dropped" }).to_string();
        for (_, item) in std::mem::take(&mut self.pending) {
            if let Some(step_id) = item.pre_dispatch.step_id {
                crate::events::note_write(
                    "prefetch_drop_step_settle",
                    self.storage.complete_run_step(
                        step_id,
                        "cancelled".to_owned(),
                        output_json.clone(),
                        duration_ms,
                    ),
                );
            }
            crate::events::note_write(
                "prefetch_drop_intent_settle",
                self.storage.transition_tool_execution_intent(
                    self.run_id.to_owned(),
                    item.call_id,
                    bistre_storage::ToolIntentState::Failed,
                    now_ms,
                ),
            );
        }
    }
}

type PrefetchTaskResult = (usize, BistreResult<crate::tools::ToolExecutionOutput>, i64);

async fn execute_ready_prefetch(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    ready: Vec<(usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome)>,
) -> HashMap<usize, PrefetchedToolCall> {
    let record_meta: Vec<(usize, StoredToolCall, Value)> = if services.replay_recorder.is_some() {
        ready
            .iter()
            .map(|(idx, call, args, _, _)| (*idx, call.clone(), args.clone()))
            .collect()
    } else {
        Vec::new()
    };
    let out = if let Some(transport) = &services.tool_transport {
        execute_prefetch_via_transport(storage, transport.as_ref(), cancel_flag, run_id, ready)
            .await
    } else {
        execute_prefetch_concurrent(
            storage,
            services,
            catalog,
            cancel_flag,
            thread_id,
            run_id,
            ready,
        )
        .await
    };
    if let Some(rec) = &services.replay_recorder {
        let private_requests = crate::privacy_policy::load_private_requests_fail_closed(storage);
        let is_cancelled = cancel_flag.load(Ordering::SeqCst);
        for (idx, call, args) in &record_meta {
            if let Some(prefetched) = out.get(idx) {
                crate::run_machine::wire_replay::record_tool_outcome(
                    rec,
                    call,
                    args,
                    ToolRiskTier::Tier0ReadOnly,
                    &prefetched.outcome,
                    is_cancelled,
                    private_requests,
                );
            }
        }
    }
    out
}

async fn execute_prefetch_via_transport(
    storage: &Arc<StorageHandle>,
    transport: &dyn crate::run_machine::ToolExecutionTransport,
    cancel_flag: &Arc<AtomicBool>,
    run_id: &str,
    ready: Vec<(usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome)>,
) -> HashMap<usize, PrefetchedToolCall> {
    let mut guard = PrefetchSettlementGuard::new(storage, run_id, ready.len());
    let mut ordered = Vec::with_capacity(ready.len());
    for (idx, call, args, step_seq, pre_dispatch) in ready {
        guard.insert(
            idx,
            PendingPrefetch {
                call_id: call.call_id.clone(),
                step_seq,
                pre_dispatch,
            },
        );
        ordered.push((idx, call, args));
    }
    let mut out = HashMap::with_capacity(ordered.len());
    for (idx, call, args) in ordered {
        let started = Instant::now();
        let outcome = if cancel_flag.load(Ordering::SeqCst) {
            Err(crate::tool_spill::err_stream("cancelled"))
        } else {
            transport
                .execute_tool(&call, &args, ToolRiskTier::Tier0ReadOnly, cancel_flag)
                .await
        };
        let duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
        if let Some(item) = guard.remove(idx) {
            out.insert(
                idx,
                PrefetchedToolCall {
                    outcome,
                    duration_ms,
                    pre_dispatch: item.pre_dispatch,
                    step_seq: item.step_seq,
                },
            );
        }
    }
    out
}

async fn execute_prefetch_concurrent(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    ready: Vec<(usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome)>,
) -> HashMap<usize, PrefetchedToolCall> {
    let mut guard = PrefetchSettlementGuard::new(storage, run_id, ready.len());
    let mut join_set = tokio::task::JoinSet::new();
    for (idx, call, args, step_seq, pre_dispatch) in ready {
        guard.insert(
            idx,
            PendingPrefetch {
                call_id: call.call_id.clone(),
                step_seq,
                pre_dispatch,
            },
        );
        let storage_c = Arc::clone(storage);
        let services_c = services.clone();
        let catalog_c = catalog.clone();
        let cancel_c = Arc::clone(cancel_flag);
        let tid_c = thread_id.to_owned();
        let rid_c = run_id.to_owned();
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
            let dur = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
            (idx, res, dur)
        });
    }
    drive_prefetch_join_set(&mut guard, &mut join_set, cancel_flag).await
}

async fn drive_prefetch_join_set(
    guard: &mut PrefetchSettlementGuard<'_>,
    join_set: &mut tokio::task::JoinSet<PrefetchTaskResult>,
    cancel_flag: &Arc<AtomicBool>,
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
                    if let Some(item) = guard.remove(idx) {
                        out.insert(
                            idx,
                            PrefetchedToolCall {
                                outcome,
                                duration_ms,
                                pre_dispatch: item.pre_dispatch,
                                step_seq: item.step_seq,
                            },
                        );
                    }
                }
                Some(Err(join_err)) => {
                    tracing::warn!(%join_err, "read-only prefetch task panicked or aborted");
                }
                None => break,
            }
        }
    }
    let fallback_dur = i64::try_from(guard.started.elapsed().as_millis()).unwrap_or(0);
    let is_cancelled = aborted_for_cancel || cancel_flag.load(Ordering::SeqCst);
    for (idx, item) in guard.take_pending() {
        let outcome = if is_cancelled {
            Err(crate::tool_spill::err_stream("cancelled"))
        } else {
            Err(crate::tool_spill::err_internal("prefetch_task_failed"))
        };
        out.insert(
            idx,
            PrefetchedToolCall {
                outcome,
                duration_ms: fallback_dur,
                pre_dispatch: item.pre_dispatch,
                step_seq: item.step_seq,
            },
        );
    }
    out
}

#[expect(
    clippy::too_many_arguments,
    reason = "Collects eligible leading read-only calls, claiming one permit and journaling Executing before dispatch."
)]
fn collect_prefetch_candidates(
    storage: &StorageHandle,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    base_step_seq: u32,
    run_policy: &RunApprovalPolicy,
    calls: &[StoredToolCall],
) -> Vec<(usize, StoredToolCall, Value, u32, ToolPreDispatchOutcome)> {
    let now_ms = services.now_unix_ms();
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
        if classify_tool_risk(&call.name, &args) != ToolRiskTier::Tier0ReadOnly
            || services
                .broker
                .verify_tool_capability(
                    catalog,
                    thread_id,
                    run_id,
                    &call.name,
                    ToolRiskTier::Tier0ReadOnly,
                    &args,
                    now_ms,
                )
                .is_err()
        {
            break;
        }
        let explicit_perm = catalog.permissions.get(permission_key(&call.name)).copied();
        if matches!(
            explicit_perm,
            Some(ToolPermission::Off | ToolPermission::Ask)
        ) {
            break;
        }
        let denied = lock_or_recover(&services.thread_auto_approvals, "approval_memory")
            .was_denied(run_id, &call.name, &args);
        if denied {
            break;
        }
        eligible.push((idx, call.clone(), args));
    }
    if eligible.len() < 2 {
        return Vec::new();
    }
    let mut ready = Vec::with_capacity(eligible.len());
    for (idx, call, args) in eligible {
        let permit = services.broker.issue(thread_id, &call.name, &args);
        if services
            .broker
            .claim(&permit, thread_id, &call.name, &args)
            .is_err()
        {
            break;
        }
        let step_seq = base_step_seq.saturating_add(u32::try_from(idx + 1).unwrap_or(u32::MAX));
        let Ok(pre_dispatch) = begin_tool_pre_dispatch(
            storage,
            &ToolPreDispatchInput {
                run_id,
                step_index: step_seq,
                call_id: &call.call_id,
                tool_name: &call.name,
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                arguments_json: &call.arguments_json,
                now_ms,
            },
        ) else {
            break;
        };
        ready.push((idx, call, args, step_seq, pre_dispatch));
    }
    ready
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent_tools::ActiveToolCatalog;
    use std::path::PathBuf;

    fn test_call(id: &str, name: &str, args_json: &str) -> StoredToolCall {
        StoredToolCall {
            call_id: id.to_owned(),
            name: name.to_owned(),
            arguments_json: args_json.to_owned(),
            thought_signature: None,
        }
    }

    #[test]
    fn non_idempotent_web_tools_are_excluded_from_speculative_prefetch()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let client = crate::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![
                serde_json::json!({"name": "read"}),
                serde_json::json!({"name": "glob"}),
            ],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_roots: vec![PathBuf::from(dir.path())],
            ..ActiveToolCatalog::default()
        };
        catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &catalog,
            "t1",
            "r1",
            "turn:test".to_owned(),
            services.now_unix_ms(),
        )?);
        let policy = RunApprovalPolicy::load(&engine.storage, "r1");

        let web_calls = vec![
            test_call("c1", "web_fetch", r#"{"url":"https://example.com/a"}"#),
            test_call("c2", "web_search", r#"{"query":"bistre"}"#),
        ];
        let web_candidates = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &catalog,
            "t1",
            "r1",
            0,
            &policy,
            &web_calls,
        );
        assert!(
            web_candidates.is_empty(),
            "web_fetch/web_search must never prefetch before intent persistence"
        );

        let local_reads = vec![
            test_call("c3", "read", r#"{"path":"a.txt"}"#),
            test_call("c4", "glob", r#"{"pattern":"*.txt"}"#),
        ];
        let local_candidates = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &catalog,
            "t1",
            "r1",
            0,
            &policy,
            &local_reads,
        );
        assert_eq!(local_candidates.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn prefetch_checks_effective_hook_roots_and_executes_partial_ready()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        let hook_root = dir.path().join("hooks_root");
        std::fs::create_dir_all(&ws)?;
        std::fs::create_dir_all(hook_root.join(".bistre"))?;
        bistre_protocol::atomic_write_bytes(&ws.join("a.txt"), b"alpha\n")?;
        bistre_protocol::atomic_write_bytes(&ws.join("b.txt"), b"beta\n")?;
        bistre_protocol::atomic_write_bytes(
            &hook_root.join(".bistre/hooks.json"),
            br#"[{"event":"pre_tool_use","command":"echo ok","tool_filter":"read","timeout_secs":5}]"#,
        )?;

        let client = crate::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let cancel = Arc::new(AtomicBool::new(false));
        let policy = RunApprovalPolicy::load(&engine.storage, "r1");
        let calls = vec![
            test_call("c1", "read", r#"{"path":"a.txt"}"#),
            test_call("c2", "read", r#"{"path":"b.txt"}"#),
        ];

        let mut hooked_catalog = ActiveToolCatalog {
            canonical_schemas: vec![serde_json::json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws.clone()],
            hook_roots: vec![hook_root],
            ..ActiveToolCatalog::default()
        };
        hooked_catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &hooked_catalog,
            "t1",
            "r1",
            "turn:test".to_owned(),
            services.now_unix_ms(),
        )?);
        let skipped = prefetch_parallel_reads(
            &engine.storage,
            &services,
            &hooked_catalog,
            &cancel,
            "t1",
            "r1",
            0,
            &policy,
            &calls,
        )
        .await;
        assert!(skipped.is_empty());

        let mut clean_catalog = ActiveToolCatalog {
            canonical_schemas: vec![serde_json::json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        clean_catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &clean_catalog,
            "t1",
            "r1",
            "turn:test".to_owned(),
            services.now_unix_ms(),
        )?);
        let mut ready = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &clean_catalog,
            "t1",
            "r1",
            0,
            &policy,
            &calls,
        );
        ready.truncate(1);
        let partial = execute_ready_prefetch(
            &engine.storage,
            &services,
            &clean_catalog,
            &cancel,
            "t1",
            "r1",
            ready,
        )
        .await;
        assert_eq!(partial.len(), 1);
        assert!(partial.get(&0).is_some_and(|hit| hit.outcome.is_ok()));

        assert_eq!(
            classify_tool_risk("fs_list", &serde_json::json!({})),
            ToolRiskTier::Tier0ReadOnly
        );
        assert_eq!(
            classify_tool_risk("fs_multi_edit", &serde_json::json!({ "path": "a.txt" })),
            ToolRiskTier::Tier1ReversibleEdit
        );
        assert!(crate::tools::works_in_workspace("fs_multi_edit"));
        Ok(())
    }

    #[tokio::test]
    async fn execute_ready_prefetch_preserves_pre_dispatch_metadata_when_cancelled()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("a.txt"), b"alpha\n")?;
        bistre_protocol::atomic_write_bytes(&ws.join("b.txt"), b"beta\n")?;

        let client = crate::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let thread = engine.storage.create_thread(
            None,
            "prefetch-cancel",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let run = engine
            .storage
            .create_agent_run(bistre_storage::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: None,
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 8,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![serde_json::json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &catalog,
            &thread.id,
            &run.id,
            "turn:cancel".to_owned(),
            services.now_unix_ms(),
        )?);
        let policy = RunApprovalPolicy::load(&engine.storage, &run.id);
        let calls = vec![
            test_call("c1", "read", r#"{"path":"a.txt"}"#),
            test_call("c2", "read", r#"{"path":"b.txt"}"#),
        ];
        let ready = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &catalog,
            &thread.id,
            &run.id,
            0,
            &policy,
            &calls,
        );
        assert_eq!(ready.len(), 2);

        let cancel = Arc::new(AtomicBool::new(false));
        crate::providers::trigger_cancel(&cancel);
        let settled = execute_ready_prefetch(
            &engine.storage,
            &services,
            &catalog,
            &cancel,
            &thread.id,
            &run.id,
            ready,
        )
        .await;
        assert_eq!(settled.len(), 2);
        for idx in [0, 1] {
            let hit = settled.get(&idx).ok_or("missing prefetched hit")?;
            assert!(hit.outcome.is_err());
            assert!(hit.pre_dispatch.step_id.is_some());
        }
        Ok(())
    }

    #[tokio::test]
    async fn dropped_prefetch_future_settles_rows() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("a.txt"), b"alpha\n")?;
        bistre_protocol::atomic_write_bytes(&ws.join("b.txt"), b"beta\n")?;

        let client = crate::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let thread = engine.storage.create_thread(
            None,
            "prefetch-drop",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let run = engine
            .storage
            .create_agent_run(bistre_storage::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: None,
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 8,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![serde_json::json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &catalog,
            &thread.id,
            &run.id,
            "turn:drop".to_owned(),
            services.now_unix_ms(),
        )?);
        let policy = RunApprovalPolicy::load(&engine.storage, &run.id);
        let calls = vec![
            test_call("c_drop_1", "read", r#"{"path":"a.txt"}"#),
            test_call("c_drop_2", "read", r#"{"path":"b.txt"}"#),
        ];
        let ready = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &catalog,
            &thread.id,
            &run.id,
            0,
            &policy,
            &calls,
        );
        assert_eq!(ready.len(), 2);

        let cancel = Arc::new(AtomicBool::new(false));
        let mut guard = PrefetchSettlementGuard::new(&engine.storage, &run.id, ready.len());
        let mut join_set = tokio::task::JoinSet::new();
        for (idx, call, _, step_seq, pre_dispatch) in ready {
            guard.insert(
                idx,
                PendingPrefetch {
                    call_id: call.call_id,
                    step_seq,
                    pre_dispatch,
                },
            );
            join_set.spawn(async move { std::future::pending::<PrefetchTaskResult>().await });
        }
        {
            let fut = drive_prefetch_join_set(&mut guard, &mut join_set, &cancel);
            tokio::pin!(fut);
            tokio::select! {
                biased;
                _ = &mut fut => {}
                () = tokio::task::yield_now() => {}
            }
        }
        drop(guard);

        let steps = engine.storage.list_run_steps(&run.id)?;
        assert_eq!(steps.len(), 2);
        assert!(steps.iter().all(|s| s.status == "cancelled"));
        let intents = engine.storage.list_tool_execution_intents(&run.id)?;
        assert_eq!(intents.len(), 2);
        assert!(
            intents
                .iter()
                .all(|i| i.state == bistre_storage::ToolIntentState::Failed)
        );
        Ok(())
    }

    #[tokio::test]
    async fn panicked_prefetch_task_preserves_handle() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("a.txt"), b"alpha\n")?;
        bistre_protocol::atomic_write_bytes(&ws.join("b.txt"), b"beta\n")?;

        let client = crate::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let thread = engine.storage.create_thread(
            None,
            "prefetch-panic",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let assistant = engine.storage.append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::Assistant,
            "prefetch".to_owned(),
            None,
        )?;
        let run = engine
            .storage
            .create_agent_run(bistre_storage::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: Some(assistant.id.clone()),
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 8,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![serde_json::json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &catalog,
            &thread.id,
            &run.id,
            "turn:panic".to_owned(),
            services.now_unix_ms(),
        )?);
        let policy = RunApprovalPolicy::load(&engine.storage, &run.id);
        let calls = vec![
            test_call("c_panic_1", "read", r#"{"path":"a.txt"}"#),
            test_call("c_panic_2", "read", r#"{"path":"b.txt"}"#),
        ];
        let ready = collect_prefetch_candidates(
            &engine.storage,
            &services,
            &catalog,
            &thread.id,
            &run.id,
            0,
            &policy,
            &calls,
        );
        assert_eq!(ready.len(), 2);

        let mut guard = PrefetchSettlementGuard::new(&engine.storage, &run.id, ready.len());
        let mut join_set = tokio::task::JoinSet::new();
        for (idx, call, _, step_seq, pre_dispatch) in ready {
            guard.insert(
                idx,
                PendingPrefetch {
                    call_id: call.call_id,
                    step_seq,
                    pre_dispatch,
                },
            );
            join_set.spawn(async move {
                if idx == 0 {
                    std::panic::resume_unwind(Box::new("simulated prefetch panic"));
                }
                (
                    idx,
                    Ok(crate::tools::ToolExecutionOutput::simple(
                        "read",
                        ToolRiskTier::Tier0ReadOnly,
                        true,
                        "ok".to_owned(),
                        "beta\n".to_owned(),
                    )),
                    1,
                )
            });
        }
        let cancel = Arc::new(AtomicBool::new(false));
        let settled = drive_prefetch_join_set(&mut guard, &mut join_set, &cancel).await;
        assert_eq!(settled.len(), 2);
        let panicked = settled.get(&0).ok_or("missing panicked prefetch handle")?;
        assert!(panicked.outcome.is_err());
        assert!(panicked.pre_dispatch.step_id.is_some());

        let mut parent_id = assistant.id;
        for (idx, call) in calls.iter().enumerate() {
            let hit = settled.get(&idx).ok_or("missing settled hit")?;
            let is_err = hit.outcome.is_err();
            let status = if is_err { "failed" } else { "completed" };
            let intent_state = if is_err {
                bistre_storage::ToolIntentState::Failed
            } else {
                bistre_storage::ToolIntentState::Completed
            };
            let step = hit.pre_dispatch.step_id.clone().map_or(
                bistre_storage::ToolStepSettlement::Skip,
                |step_id| bistre_storage::ToolStepSettlement::UpdateExisting {
                    step_id,
                    status: status.to_owned(),
                    output_json: serde_json::json!({ "status": status }).to_string(),
                    duration_ms: hit.duration_ms,
                },
            );
            parent_id = crate::durability::finish_tool_post_dispatch(
                &engine.storage,
                &engine.events_tx,
                crate::durability::PostDispatchCommit {
                    thread_id: &thread.id,
                    run_id: &run.id,
                    parent_id: &parent_id,
                    call,
                    risk_tier: ToolRiskTier::Tier0ReadOnly,
                    intent_state: Some(intent_state),
                    step,
                    output_text: status,
                    is_error: is_err,
                    media_attachments: Vec::new(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms: hit.duration_ms,
                },
            );
        }
        let steps = engine.storage.list_run_steps(&run.id)?;
        assert!(steps.iter().all(|s| s.status != "running"));
        let intents = engine.storage.list_tool_execution_intents(&run.id)?;
        assert!(
            intents
                .iter()
                .all(|i| i.state != bistre_storage::ToolIntentState::Executing)
        );
        Ok(())
    }
}
