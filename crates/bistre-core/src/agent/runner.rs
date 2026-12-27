//! Durable WAL agent run recovery, rate-limit backoff watchdog, and suspension reconciliation.
//!
//! Guarantees zero lost state across forced sleep, lid-close, Wi-Fi->5G handoff, app crash,
//! or Android OEM kills while strictly enforcing Wallet Shield precedence and idempotency.

use std::collections::HashSet;

use crate::engine::run_machine::recovery::{
    collect_replayable_intents, find_indeterminate_tool_evidence,
};
use crate::engine::run_machine::transitions::transition_non_terminal_run_emitting;
use crate::events::emit_logged;
use bistre_protocol::{
    AgentRunRecord, AppSettings, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, RunStatus,
    SystemPowerEvent, UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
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
    WaitUntil {
        run_id: String,
        thread_id: String,
        retry_after_ms: i64,
    },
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
#[cfg(test)]
pub(crate) fn handle_power_event(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    event: SystemPowerEvent,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
) -> BistreResult<Vec<RecoveryAction>> {
    handle_power_event_at(
        storage,
        settings,
        events_tx,
        event,
        spent_today,
        live_worker_threads,
        crate::turn_context::utc_now_unix_ms(),
    )
}

/// Handles a live `SystemPowerEvent` using an explicit `now_ms` timestamp so replay clocks
/// drive `retry_after_ms` deadlines deterministically.
pub(crate) fn handle_power_event_at(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    event: SystemPowerEvent,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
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
                now_ms,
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
                now_ms,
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
        crate::turn_context::utc_now_unix_ms(),
    )
}

fn reconcile_runs_filtered(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<EngineEvent>,
    spent_today: MoneyMicros,
    scope: ReconcileScope,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
) -> BistreResult<Vec<RecoveryAction>> {
    let active_runs = storage.list_agent_runs(None, true, 100)?;
    let wallet_blocked = settings
        .wallet_daily_ceiling_micros
        .is_some_and(|cap| spent_today >= cap);

    let mut actions = Vec::new();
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
        if let Some(action) = reconcile_single_run(storage, events_tx, run, now_ms, wallet_blocked)?
        {
            actions.push(action);
        }
    }

    Ok(actions)
}

fn apply_reconcile_transition(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run: &AgentRunRecord,
    status: RunStatus,
    err_key: Option<DiagnosticKey>,
) -> BistreResult<bool> {
    let patch = AgentRunUpdate {
        status: Some(status),
        retry_after_ms: (status == RunStatus::Running).then_some(None),
        error_key: Some(err_key.map(|k| k.as_key().to_owned())),
        ..AgentRunUpdate::default()
    };
    let tid = Some(run.thread_id.clone());
    transition_non_terminal_run_emitting(storage, events_tx, tid, &run.id, patch, true)
        .map(|updated| updated.is_some())
}

fn reconcile_single_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run: AgentRunRecord,
    now_ms: i64,
    wallet_blocked: bool,
) -> BistreResult<Option<RecoveryAction>> {
    if wallet_blocked {
        if !apply_reconcile_transition(
            storage,
            events_tx,
            &run,
            RunStatus::Failed,
            Some(DiagnosticKey::WalletCeilingExceeded),
        )? {
            return Ok(None);
        }
        crate::events::emit_diag(
            events_tx,
            DiagnosticKey::WalletCeilingExceeded,
            Some(run.id.clone()),
        );
        return Ok(Some(RecoveryAction::BlockedByWalletShield {
            run_id: run.id,
        }));
    }

    if let Some(retry_until) = run.retry_after_ms
        && matches!(run.status, RunStatus::BackoffWait | RunStatus::SleepPaused)
        && retry_until > now_ms
    {
        if run.status == RunStatus::SleepPaused
            && !apply_reconcile_transition(storage, events_tx, &run, RunStatus::BackoffWait, None)?
        {
            return Ok(None);
        }
        return Ok(Some(RecoveryAction::WaitUntil {
            run_id: run.id,
            thread_id: run.thread_id,
            retry_after_ms: retry_until,
        }));
    }

    let steps = storage.list_run_steps(&run.id)?;
    let intents = storage.list_tool_execution_intents(&run.id)?;
    if let Some(in_flight) = find_indeterminate_tool_evidence(&intents, &steps) {
        return halt_indeterminate_run(storage, events_tx, &run, &intents, in_flight, now_ms);
    }

    if !apply_reconcile_transition(storage, events_tx, &run, RunStatus::Running, None)? {
        return Ok(None);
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

    Ok(Some(RecoveryAction::AutoResume {
        run_id: run.id,
        thread_id: run.thread_id,
    }))
}

fn halt_indeterminate_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run: &AgentRunRecord,
    intents: &[bistre_storage::ToolExecutionIntent],
    in_flight: crate::engine::run_machine::recovery::IndeterminateToolEvidence,
    now_ms: i64,
) -> BistreResult<Option<RecoveryAction>> {
    if !apply_reconcile_transition(
        storage,
        events_tx,
        run,
        RunStatus::IndeterminateHalt,
        Some(DiagnosticKey::RunIndeterminateHalt),
    )? {
        return Ok(None);
    }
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
    crate::events::emit_diag(
        events_tx,
        DiagnosticKey::RunIndeterminateHalt,
        Some(in_flight.tool_name.clone()),
    );
    Ok(Some(RecoveryAction::IndeterminateHalt {
        run_id: run.id.clone(),
        tool_name: in_flight.tool_name,
        idempotency_key: in_flight.idempotency_key,
    }))
}
