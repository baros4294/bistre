//! Durable WAL agent run recovery, rate-limit backoff watchdog, and suspension reconciliation.
//!
//! Guarantees zero lost state across forced sleep, lid-close, Wi-Fi->5G handoff, app crash,
//! or Android OEM kills while strictly enforcing Wallet Shield precedence and idempotency.

use std::collections::HashSet;

use crate::durability::build_tool_result_meta;
use crate::engine::engine_impl_agent::resolve_latest_branch_node;
use crate::engine::run_machine::recovery::{
    collect_replayable_intents, find_indeterminate_tool_evidence, is_indeterminate_tool_step,
};
use crate::engine::run_machine::transitions::transition_agent_run_emitting;
use crate::events::{emit, emit_logged};
use crate::replay_policy::{StoredToolCall, parse_turn_wire_meta};
use bistre_protocol::{
    AgentRunRecord, AppSettings, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord,
    NodeRole, RunStatus, SystemPowerEvent, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::{
    AgentRunUpdate, AtomicToolPostDispatch, StorageHandle, ToolIntentState, ToolStepSettlement,
};
use tokio::sync::broadcast;

/// Outcome of reconciling an interrupted durable run after wake, reconnect, or cold launch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RecoveryAction {
    /// Safe to resume execution automatically (LLM call, Tier-0 read, or verified Tier-1 edit).
    AutoResume { run_id: String, thread_id: String },
    /// Blocked by Wallet Shield daily spending ceiling (Wallet Shield unconditionally overrides recovery).
    BlockedByWalletShield { run_id: String },
    /// A Tier-2 external/side-effecting tool was in-flight during disruption; requires explicit user choice.
    IndeterminateHalt {
        run_id: String,
        tool_name: String,
        idempotency_key: String,
    },
    /// Run is still inside a bounded `Retry-After` backoff window.
    WaitUntil { run_id: String, retry_after_ms: i64 },
}

/// Maximum total seconds to wait across 429/5xx rate-limit backoffs before stopping a run.
pub(crate) const RETRY_WATCHDOG_MAX_WAIT_SECS: u32 = 1800;
/// Maximum seconds honored from a single provider `Retry-After` header hint.
const MAX_RETRY_AFTER_HINT_SECS: u64 = 120;

/// Computes jittered exponential backoff (in milliseconds) honoring `Retry-After` within the
/// `RETRY_WATCHDOG_MAX_WAIT_SECS` budget. `None` means give up: the budget is spent, or
/// the provider asked for longer than what is left (an early retry hits the same limit).
/// `jitter_seed` differs per run, so runs that failed together do not retry together.
pub(crate) fn compute_backoff_wait_ms(
    attempt: u32,
    retry_after_header_secs: Option<u64>,
    elapsed_wait_secs: u64,
    max_total_wait_secs: u32,
    jitter_seed: u64,
) -> Option<u64> {
    let budget = u64::from(max_total_wait_secs);
    if elapsed_wait_secs >= budget {
        return None;
    }
    let remaining_secs = budget.saturating_sub(elapsed_wait_secs);
    if retry_after_header_secs.is_some_and(|hint| hint > remaining_secs) {
        return None;
    }
    let exp_secs = 2_u64
        .saturating_pow(attempt.min(6))
        .saturating_mul(2)
        .min(180);
    let base_secs =
        retry_after_header_secs.map_or(exp_secs, |hdr| hdr.clamp(1, MAX_RETRY_AFTER_HINT_SECS));
    // Sub-second jitter from a per-run seed (splitmix64; no RNG crate needed).
    let mut z = jitter_seed
        .wrapping_add(u64::from(attempt).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        .wrapping_add(0x9E37_79B9_7F4A_7C15);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    let clamped_secs = base_secs.min(remaining_secs);
    let base_ms = clamped_secs.saturating_mul(1000);
    let spread = (base_ms / 5).max(500);
    let jitter_ms = (z ^ (z >> 31)) % spread;
    Some(
        base_ms
            .saturating_add(jitter_ms)
            .min(remaining_secs.saturating_mul(1000)),
    )
}

/// A stable per-run jitter seed (FNV-1a of the run id).
pub(crate) fn jitter_seed(run_id: &str) -> u64 {
    run_id.bytes().fold(0xCBF2_9CE4_8422_2325, |h, b| {
        (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01B3)
    })
}

/// What a run does with a tool call that needs approval. An interactive run records
/// `PauseAndNotify`, so it waits for the user; a scheduled run follows its job's policy.
/// `SandboxWorktreeAuto` runs the call only when `contained_in_sandbox` (the run works in its
/// own worktree and the tool's effects stay inside it); any other call waits.
pub(crate) const fn unattended_approval(
    policy: UnattendedPolicy,
    contained_in_sandbox: bool,
) -> UnattendedApproval {
    match policy {
        UnattendedPolicy::PauseAndNotify => UnattendedApproval::Wait,
        UnattendedPolicy::DenyTier2AndContinue => UnattendedApproval::Skip,
        UnattendedPolicy::SandboxWorktreeAuto => {
            if contained_in_sandbox {
                UnattendedApproval::RunInSandbox
            } else {
                UnattendedApproval::Wait
            }
        }
    }
}

/// [`unattended_approval`]'s answer for one tool call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum UnattendedApproval {
    /// Wait in the chat for the user's decision.
    Wait,
    /// Refuse the call and let the run go on.
    Skip,
    /// Run the call in the run's worktree.
    RunInSandbox,
}

/// A run's approval policy and worktree, read once from its run record. An unreadable or
/// missing record, or a worktree folder that is gone, waits for the user (fail closed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RunApprovalPolicy {
    pub policy: UnattendedPolicy,
    pub sandbox: Option<std::path::PathBuf>,
}

impl RunApprovalPolicy {
    /// Waits for the user on every call that needs approval, with no worktree.
    pub(crate) const INTERACTIVE: Self = Self {
        policy: UnattendedPolicy::PauseAndNotify,
        sandbox: None,
    };

    pub(crate) fn load(storage: &StorageHandle, run_id: &str) -> Self {
        let run = match storage.get_agent_run(run_id) {
            Ok(Some(run)) => run,
            Ok(None) => {
                tracing::warn!(
                    key = DiagnosticKey::StorageNotFound.as_key(),
                    "run record missing; approvals wait for the user"
                );
                return Self::INTERACTIVE;
            }
            Err(err) => {
                crate::events::warn_err(&err, "run record unreadable; approvals wait for the user");
                return Self::INTERACTIVE;
            }
        };
        let sandbox = run
            .worktree_path
            .map(std::path::PathBuf::from)
            .filter(|p| std::fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()));
        Self {
            policy: run.unattended_policy,
            sandbox,
        }
    }

    /// The decision for `tool_name`. Only the workspace file and shell tools work in the
    /// worktree; MCP, web, paid tools, and computer use act outside it, so they wait.
    pub(crate) fn decide(&self, tool_name: &str) -> UnattendedApproval {
        unattended_approval(
            self.policy,
            self.sandbox.is_some() && crate::tools::works_in_workspace(tool_name),
        )
    }
}

/// Handles a live `SystemPowerEvent` by flushing active runs cleanly on suspend/timeout
/// or reconciling recoverable runs immediately upon resume / network restoration.
pub(crate) fn handle_power_event(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    event: SystemPowerEvent,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
) -> BistreResult<Vec<RecoveryAction>> {
    match event {
        SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent => {
            let paused = storage.mark_active_runs_sleep_paused()?;
            if paused > 0 {
                tracing::info!(
                    paused_runs = paused,
                    "checkpointed active runs to sleep_paused before OS suspend/timeout"
                );
                match storage.list_agent_runs(None, true, 50) {
                    Ok(runs) => {
                        for run in runs {
                            let ev = EngineEvent::RunStateChanged { run };
                            emit_logged(storage, events_tx, None, ev);
                        }
                    }
                    // The runs are checkpointed; only the UI refresh is lost, and it reloads runs
                    // on resume.
                    Err(err) => crate::events::warn_err(
                        &err,
                        "listing runs after suspend checkpoint failed",
                    ),
                }
            }
            Ok(Vec::new())
        }
        SystemPowerEvent::DidResume => {
            crate::providers::note_app_resumed();
            reconcile_runs_filtered(
                storage,
                settings,
                events_tx,
                spent_today,
                ReconcileScope::LiveWake,
                live_worker_threads,
            )
        }
        SystemPowerEvent::NetworkRestored => {
            crate::providers::note_app_resumed();
            reconcile_runs_filtered(
                storage,
                settings,
                events_tx,
                spent_today,
                ReconcileScope::NetworkRestore,
                live_worker_threads,
            )
        }
        SystemPowerEvent::AppResumed => {
            crate::providers::note_app_resumed();
            Ok(Vec::new())
        }
        SystemPowerEvent::NetworkLost | SystemPowerEvent::PowerSourceChanged { .. } => {
            Ok(Vec::new())
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ReconcileScope {
    #[cfg(test)]
    ColdBoot,
    LiveWake,
    NetworkRestore,
}

impl ReconcileScope {
    const fn skip_waiting_for_tasks(self) -> bool {
        match self {
            #[cfg(test)]
            Self::ColdBoot => false,
            Self::LiveWake | Self::NetworkRestore => true,
        }
    }
}

/// Inspects unfinished SQLite WAL runs after wake/restart and computes deterministic safe recovery actions.
///
/// Safety invariants:
/// 1. Wallet Shield daily cap unconditionally overrides auto-resume.
/// 2. Any in-flight Tier-2 side-effecting tool transitions to `RunStatus::IndeterminateHalt`
///    and emits `DiagnosticKey::RunIndeterminateHalt` so paid/destructive actions NEVER double-run.
/// 3. Tier-0 reads, verified Tier-1 edits, and stateless LLM calls resume safely.
#[cfg(test)]
pub(crate) fn reconcile_interrupted_runs(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    spent_today: MoneyMicros,
) -> BistreResult<Vec<RecoveryAction>> {
    reconcile_runs_filtered(
        storage,
        settings,
        events_tx,
        spent_today,
        ReconcileScope::ColdBoot,
        &HashSet::new(),
    )
}

fn reconcile_runs_filtered(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    spent_today: MoneyMicros,
    scope: ReconcileScope,
    live_worker_threads: &HashSet<String>,
) -> BistreResult<Vec<RecoveryAction>> {
    let active_runs = storage.list_agent_runs(None, true, 100)?;
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let wallet_blocked = settings
        .wallet_daily_ceiling_micros
        .is_some_and(|cap| spent_today >= cap);

    let mut actions = Vec::new();
    let apply = |run: &AgentRunRecord, status: RunStatus, err_key: Option<DiagnosticKey>| {
        let patch = AgentRunUpdate {
            status: Some(status),
            retry_after_ms: (status == RunStatus::Running).then_some(None),
            error_key: Some(err_key.map(|k| k.as_key().to_owned())),
            ..AgentRunUpdate::default()
        };
        let tid = Some(run.thread_id.clone());
        transition_agent_run_emitting(storage, events_tx, tid, &run.id, patch, true).map(|_| ())
    };
    for run in active_runs {
        if matches!(
            run.status,
            RunStatus::WaitingApproval | RunStatus::IndeterminateHalt
        ) || (scope == ReconcileScope::NetworkRestore && run.status == RunStatus::Running)
            || (scope.skip_waiting_for_tasks() && run.status == RunStatus::WaitingForTasks)
            || (scope == ReconcileScope::LiveWake && live_worker_threads.contains(&run.thread_id))
        {
            continue;
        }

        if wallet_blocked {
            apply(
                &run,
                RunStatus::Failed,
                Some(DiagnosticKey::WalletCeilingExceeded),
            )?;
            crate::events::emit_diag(
                events_tx,
                DiagnosticKey::WalletCeilingExceeded,
                Some(run.id.clone()),
            );
            actions.push(RecoveryAction::BlockedByWalletShield { run_id: run.id });
            continue;
        }

        if let Some(retry_until) = run.retry_after_ms
            && matches!(run.status, RunStatus::BackoffWait | RunStatus::SleepPaused)
            && retry_until > now_ms
        {
            if run.status == RunStatus::SleepPaused {
                apply(&run, RunStatus::BackoffWait, None)?;
            }
            actions.push(RecoveryAction::WaitUntil {
                run_id: run.id,
                retry_after_ms: retry_until,
            });
            continue;
        }

        let steps = storage.list_run_steps(&run.id)?;
        let intents = storage.list_tool_execution_intents(&run.id)?;
        if let Some(in_flight) = find_indeterminate_tool_evidence(&intents, &steps) {
            for intent in intents
                .iter()
                .filter(|intent| !intent.replay_safe && intent.state == ToolIntentState::Executing)
            {
                storage.transition_tool_execution_intent(
                    intent.run_id.clone(),
                    intent.tool_call_id.clone(),
                    ToolIntentState::Indeterminate,
                    now_ms,
                )?;
            }
            apply(
                &run,
                RunStatus::IndeterminateHalt,
                Some(DiagnosticKey::RunIndeterminateHalt),
            )?;
            crate::events::emit_diag(
                events_tx,
                DiagnosticKey::RunIndeterminateHalt,
                Some(in_flight.tool_name.clone()),
            );
            actions.push(RecoveryAction::IndeterminateHalt {
                run_id: run.id,
                tool_name: in_flight.tool_name,
                idempotency_key: in_flight.idempotency_key,
            });
            continue;
        }

        for safe_intent in collect_replayable_intents(&intents) {
            if safe_intent.state == ToolIntentState::Executing {
                storage.transition_tool_execution_intent(
                    safe_intent.run_id,
                    safe_intent.tool_call_id,
                    ToolIntentState::Pending,
                    now_ms,
                )?;
            }
        }

        apply(&run, RunStatus::Running, None)?;
        actions.push(RecoveryAction::AutoResume {
            run_id: run.id,
            thread_id: run.thread_id,
        });
    }

    Ok(actions)
}

/// Resolves an `INDETERMINATE_HALT` run after explicit user reconciliation (`confirm_completed` or `retry`).
pub(crate) fn resolve_indeterminate_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run_id: &str,
    confirm_completed: bool,
) -> BistreResult<AgentRunRecord> {
    let run = storage
        .get_agent_run(run_id)?
        .ok_or_else(|| bistre_protocol::BistreError::new(DiagnosticKey::StorageNotFound))?;
    if run.status != RunStatus::IndeterminateHalt {
        return Err(crate::tool_spill::err_invalid("run_not_indeterminate"));
    }
    let settings = storage
        .load_settings()
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    let spent_today = storage
        .sum_wallet_spend_since_micros(crate::turn_context::utc_day_start_unix_ms())
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    if settings
        .wallet_daily_ceiling_micros
        .is_some_and(|cap| spent_today >= cap)
    {
        return Err(bistre_protocol::BistreError::new(
            DiagnosticKey::WalletCeilingExceeded,
        ));
    }

    let steps = storage.list_run_steps(run_id)?;
    let intents = storage.list_tool_execution_intents(run_id)?;
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let (next_step_status, reconciled_json, next_intent_state) = if confirm_completed {
        (
            "confirmed_by_user",
            "{\"reconciled\":\"confirmed_completed\"}",
            ToolIntentState::Completed,
        )
    } else {
        (
            "retry_authorized",
            "{\"reconciled\":\"retry_authorized\"}",
            ToolIntentState::Pending,
        )
    };
    let mut settled_step_ids = HashSet::new();
    let indeterminate_intents: Vec<_> = intents
        .iter()
        .filter(|intent| {
            !intent.replay_safe
                && matches!(
                    intent.state,
                    ToolIntentState::Executing | ToolIntentState::Indeterminate
                )
        })
        .collect();
    if confirm_completed && !indeterminate_intents.is_empty() {
        let nodes = storage.list_nodes(&run.thread_id)?;
        let existing_results: HashSet<String> = nodes
            .iter()
            .filter(|n| n.role == NodeRole::Tool)
            .filter_map(|n| {
                parse_turn_wire_meta(n.provider_meta_json.as_deref())
                    .tool_result
                    .map(|r| r.call_id)
            })
            .collect();
        let mut parent_id = resolve_latest_branch_node(&nodes, run.root_node_id.as_deref());
        for intent in indeterminate_intents {
            if existing_results.contains(&intent.tool_call_id) {
                storage.transition_tool_execution_intent(
                    intent.run_id.clone(),
                    intent.tool_call_id.clone(),
                    ToolIntentState::Completed,
                    now_ms,
                )?;
                continue;
            }
            let matched_step = steps.iter().rev().find(|s| {
                s.idempotency_key == intent.idempotency_key && is_indeterminate_tool_step(s)
            });
            let (tool_name, risk_tier) =
                resolve_confirmed_tool_info(matched_step, &nodes, &intent.tool_call_id);
            let step = matched_step.map_or(ToolStepSettlement::Skip, |s| {
                settled_step_ids.insert(s.id.clone());
                ToolStepSettlement::UpdateExisting {
                    step_id: s.id.clone(),
                    status: next_step_status.to_owned(),
                    output_json: reconciled_json.to_owned(),
                    duration_ms: 0,
                }
            });
            let call = StoredToolCall {
                call_id: intent.tool_call_id.clone(),
                name: tool_name.clone(),
                arguments_json: String::new(),
                thought_signature: None,
            };
            let meta = build_tool_result_meta(
                run_id,
                &call,
                risk_tier,
                false,
                Vec::new(),
                None,
                None,
                0,
                now_ms,
            );
            let content = format!(
                "User confirmed tool `{tool_name}` already completed before interruption; do not re-run this side effect."
            );
            let node = storage.commit_tool_post_dispatch(AtomicToolPostDispatch {
                run_id: run_id.to_owned(),
                thread_id: run.thread_id.clone(),
                parent_id: parent_id.clone(),
                tool_call_id: intent.tool_call_id.clone(),
                intent_state: Some(ToolIntentState::Completed),
                step,
                node_content: content,
                provider_meta_json: Some(meta),
                now_ms,
            })?;
            parent_id = Some(node.id.clone());
            emit(events_tx, EngineEvent::NodeCommitted { node });
        }
    } else {
        for intent in indeterminate_intents {
            storage.transition_tool_execution_intent(
                intent.run_id.clone(),
                intent.tool_call_id.clone(),
                next_intent_state,
                now_ms,
            )?;
        }
    }
    for step in steps
        .iter()
        .filter(|s| is_indeterminate_tool_step(s) && !settled_step_ids.contains(&s.id))
    {
        storage.complete_run_step(
            step.id.clone(),
            next_step_status.to_owned(),
            reconciled_json.to_owned(),
            0,
        )?;
    }

    let patch = AgentRunUpdate {
        status: Some(RunStatus::Running),
        error_key: Some(None),
        ..AgentRunUpdate::default()
    };
    transition_agent_run_emitting(storage, events_tx, Some(run.thread_id), run_id, patch, true)
}

fn resolve_confirmed_tool_info(
    matched_step: Option<&bistre_protocol::RunStepRecord>,
    nodes: &[NodeRecord],
    call_id: &str,
) -> (String, ToolRiskTier) {
    if let Some(step) = matched_step {
        return (step.tool_name.clone(), step.risk_tier);
    }
    let from_node = nodes
        .iter()
        .rev()
        .filter(|n| n.role == NodeRole::Assistant)
        .find_map(|n| {
            parse_turn_wire_meta(n.provider_meta_json.as_deref())
                .tool_calls
                .into_iter()
                .find(|c| c.call_id == call_id)
                .map(|c| c.name)
        });
    (
        from_node.unwrap_or_else(|| call_id.to_owned()),
        ToolRiskTier::Tier2ExternalSideEffect,
    )
}
