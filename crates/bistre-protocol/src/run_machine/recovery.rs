//! Pure recovery decision rule shared by cold boot, `LiveWake`, and `NetworkRestore`.
//!
//! Enforces Wallet Shield ceiling precedence, `WaitingApproval` interruption, `BackoffWait`
//! and `SleepPaused` deadline preservation, `IndeterminateHalt` preservation, subagent
//! interruption on cold boot, and non-idempotent tool halt checks.

use crate::storage_dto::{ToolExecutionIntent, ToolIntentState};
use crate::{AgentRunRecord, DiagnosticKey, RunStatus, RunStepKind, RunStepRecord, ToolRiskTier};

use super::{ToolReplaySafety, classify_tool_replay_safety};

/// Scope under which unfinished durable runs are being reconciled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReconcileScope {
    ColdBoot,
    LiveWake,
    NetworkRestore,
}

impl ReconcileScope {
    #[must_use]
    pub const fn skip_waiting_for_tasks(self) -> bool {
        match self {
            Self::ColdBoot => false,
            Self::LiveWake | Self::NetworkRestore => true,
        }
    }
}

/// Outcome of reconciling an interrupted durable run after cold boot, wake, or reconnect.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecoveryAction {
    /// Safe to resume execution automatically (LLM call, Tier-0 read, or verified Tier-1 edit).
    AutoResume { run_id: String, thread_id: String },
    /// Blocked by Wallet Shield daily spending ceiling (unconditionally overrides recovery).
    BlockedByWalletShield { run_id: String },
    /// A non-idempotent tool was in flight during disruption; requires explicit user reconciliation.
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

/// Identifies a tool step or intent that cannot be safely auto-replayed after a crash or sleep.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndeterminateToolEvidence {
    pub tool_name: String,
    pub idempotency_key: String,
}

/// Status and metadata update to persist for a reconciled `agent_runs` row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunRecoveryTransition {
    pub status: RunStatus,
    pub error_key: Option<DiagnosticKey>,
    pub stop_reason: Option<String>,
    pub clear_retry_after: bool,
}

/// How unfinished `tool_execution_intents` for the run must be settled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IntentSettlementPolicy {
    None,
    ResetReplaySafeToPending,
    FailPending,
    SettleWalletBlock,
    MarkNonIdempotentIndeterminate,
}

/// Pure reconciliation decision for a single active run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunRecoveryDecision {
    pub transition: Option<RunRecoveryTransition>,
    pub intent_policy: IntentSettlementPolicy,
    pub diagnostic: Option<(DiagnosticKey, Option<String>)>,
    pub action: Option<RecoveryAction>,
}

/// Returns `true` when `step` is an incomplete `ToolCall` that is [`ToolReplaySafety::NonIdempotent`]
/// or Tier 2/3 external side effect.
#[must_use]
pub fn is_indeterminate_tool_step(step: &RunStepRecord) -> bool {
    step.kind == RunStepKind::ToolCall
        && step.completed_at_ms.is_none()
        && (classify_tool_replay_safety(&step.tool_name) == ToolReplaySafety::NonIdempotent
            || matches!(
                step.risk_tier,
                ToolRiskTier::Tier2ExternalSideEffect | ToolRiskTier::Tier3Blocked
            ))
}

/// Inspects both `tool_execution_intents` and `run_steps` for a run, returning evidence of any
/// in-flight non-idempotent tool call that must halt in `RunStatus::IndeterminateHalt`.
#[must_use]
pub fn find_indeterminate_tool_evidence(
    intents: &[ToolExecutionIntent],
    steps: &[RunStepRecord],
) -> Option<IndeterminateToolEvidence> {
    if let Some(intent) = intents.iter().rev().find(|intent| {
        !intent.replay_safe
            && matches!(
                intent.state,
                ToolIntentState::Executing | ToolIntentState::Indeterminate
            )
    }) {
        let tool_name = steps
            .iter()
            .rev()
            .find(|s| s.idempotency_key == intent.idempotency_key)
            .map_or_else(|| intent.tool_call_id.clone(), |s| s.tool_name.clone());
        return Some(IndeterminateToolEvidence {
            tool_name,
            idempotency_key: intent.idempotency_key.clone(),
        });
    }
    steps
        .iter()
        .rev()
        .find(|s| is_indeterminate_tool_step(s))
        .map(|s| IndeterminateToolEvidence {
            tool_name: s.tool_name.clone(),
            idempotency_key: s.idempotency_key.clone(),
        })
}

/// Returns all replay-safe tool intents for a run that are eligible for automatic replay.
#[must_use]
pub fn collect_replayable_intents(intents: &[ToolExecutionIntent]) -> Vec<ToolExecutionIntent> {
    intents
        .iter()
        .filter(|intent| {
            intent.replay_safe
                && matches!(
                    intent.state,
                    ToolIntentState::Pending | ToolIntentState::Executing
                )
        })
        .cloned()
        .collect()
}

/// Pure shared recovery decision rule for cold boot, `LiveWake`, and `NetworkRestore`.
///
/// Returns `None` when the run must be left untouched (for example `IndeterminateHalt`,
/// `Running` during `NetworkRestore`, or `WaitingForTasks` during live wake/reconnect).
#[must_use]
pub fn decide_run_recovery(
    run: &AgentRunRecord,
    steps: &[RunStepRecord],
    intents: &[ToolExecutionIntent],
    scope: ReconcileScope,
    wallet_blocked: bool,
    now_ms: i64,
) -> Option<RunRecoveryDecision> {
    if run.status == RunStatus::IndeterminateHalt
        || (scope == ReconcileScope::NetworkRestore && run.status == RunStatus::Running)
        || (scope.skip_waiting_for_tasks() && run.status == RunStatus::WaitingForTasks)
    {
        return None;
    }

    if scope == ReconcileScope::ColdBoot && run.worktree_owner.as_deref() == Some("subagent") {
        return Some(RunRecoveryDecision {
            transition: Some(RunRecoveryTransition {
                status: RunStatus::Interrupted,
                error_key: Some(DiagnosticKey::RunInterrupted),
                stop_reason: Some("daemon_restart".to_owned()),
                clear_retry_after: true,
            }),
            intent_policy: IntentSettlementPolicy::FailPending,
            diagnostic: None,
            action: None,
        });
    }

    if wallet_blocked {
        return Some(RunRecoveryDecision {
            transition: Some(RunRecoveryTransition {
                status: RunStatus::Failed,
                error_key: Some(DiagnosticKey::WalletCeilingExceeded),
                stop_reason: None,
                clear_retry_after: true,
            }),
            intent_policy: IntentSettlementPolicy::SettleWalletBlock,
            diagnostic: Some((DiagnosticKey::WalletCeilingExceeded, Some(run.id.clone()))),
            action: Some(RecoveryAction::BlockedByWalletShield {
                run_id: run.id.clone(),
            }),
        });
    }

    if run.status == RunStatus::WaitingApproval {
        return Some(RunRecoveryDecision {
            transition: Some(RunRecoveryTransition {
                status: RunStatus::Interrupted,
                error_key: Some(DiagnosticKey::ToolApprovalRequired),
                stop_reason: None,
                clear_retry_after: true,
            }),
            intent_policy: IntentSettlementPolicy::FailPending,
            diagnostic: Some((DiagnosticKey::ToolApprovalRequired, Some(run.id.clone()))),
            action: None,
        });
    }

    if let Some(retry_until) = run.retry_after_ms
        && matches!(run.status, RunStatus::BackoffWait | RunStatus::SleepPaused)
        && retry_until > now_ms
    {
        let transition = (run.status == RunStatus::SleepPaused).then_some(RunRecoveryTransition {
            status: RunStatus::BackoffWait,
            error_key: None,
            stop_reason: None,
            clear_retry_after: false,
        });
        return Some(RunRecoveryDecision {
            transition,
            intent_policy: IntentSettlementPolicy::None,
            diagnostic: None,
            action: Some(RecoveryAction::WaitUntil {
                run_id: run.id.clone(),
                thread_id: run.thread_id.clone(),
                retry_after_ms: retry_until,
            }),
        });
    }

    if let Some(in_flight) = find_indeterminate_tool_evidence(intents, steps) {
        return Some(RunRecoveryDecision {
            transition: Some(RunRecoveryTransition {
                status: RunStatus::IndeterminateHalt,
                error_key: Some(DiagnosticKey::RunIndeterminateHalt),
                stop_reason: None,
                clear_retry_after: true,
            }),
            intent_policy: IntentSettlementPolicy::MarkNonIdempotentIndeterminate,
            diagnostic: Some((
                DiagnosticKey::RunIndeterminateHalt,
                Some(in_flight.tool_name.clone()),
            )),
            action: Some(RecoveryAction::IndeterminateHalt {
                run_id: run.id.clone(),
                tool_name: in_flight.tool_name,
                idempotency_key: in_flight.idempotency_key,
            }),
        });
    }

    Some(RunRecoveryDecision {
        transition: Some(RunRecoveryTransition {
            status: RunStatus::Running,
            error_key: None,
            stop_reason: None,
            clear_retry_after: true,
        }),
        intent_policy: IntentSettlementPolicy::ResetReplaySafeToPending,
        diagnostic: None,
        action: Some(RecoveryAction::AutoResume {
            run_id: run.id.clone(),
            thread_id: run.thread_id.clone(),
        }),
    })
}
