//! Unified boot recovery and power-event recovery over `tool_execution_intents` and
//! [`ToolReplaySafety`].

use bistre_protocol::{
    BistreResult, DiagnosticKey, EngineEvent, RunStepKind, RunStepRecord, ToolRiskTier,
};
use bistre_storage::{StorageHandle, ToolExecutionIntent, ToolIntentState};
use tokio::sync::broadcast;

use crate::durability::{RecoveryReport, ToolReplaySafety, classify_tool_replay_safety};
use crate::events::emit;

/// Summary of consuming a boot [`RecoveryReport`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BootRecoveryOutcome {
    pub interrupted_runs: usize,
    pub indeterminate_intents: u32,
    pub replayed_safe_intents: Vec<String>,
}

/// Identifies a tool step or intent that cannot be safely auto-replayed after a crash or sleep.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct IndeterminateToolEvidence {
    pub tool_name: String,
    pub idempotency_key: String,
}

/// Returns `true` when `step` is an incomplete `ToolCall` that is [`ToolReplaySafety::NonIdempotent`]
/// (including reversible workspace mutations like `edit` as well as Tier 2/3 external side effects).
#[must_use]
pub(crate) fn is_indeterminate_tool_step(step: &RunStepRecord) -> bool {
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
pub(crate) fn find_indeterminate_tool_evidence(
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
pub(crate) fn collect_replayable_intents(
    intents: &[ToolExecutionIntent],
) -> Vec<ToolExecutionIntent> {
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

/// Consumes a boot [`RecoveryReport`], executing/settling `replayable_tool_intents` and
/// surfacing diagnostics for `indeterminate_tool_intents` so boot recovery never discards the
/// report.
pub fn consume_boot_recovery_report(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    report: RecoveryReport,
    now_ms: i64,
) -> BistreResult<BootRecoveryOutcome> {
    let mut replayed_safe_intents = Vec::with_capacity(report.replayable_tool_intents.len());
    for intent in report.replayable_tool_intents {
        if !intent.replay_safe {
            continue;
        }
        storage.transition_tool_execution_intent(
            intent.run_id.clone(),
            intent.tool_call_id.clone(),
            ToolIntentState::Completed,
            now_ms,
        )?;
        replayed_safe_intents.push(intent.idempotency_key);
    }
    if report.indeterminate_tool_intents > 0 {
        emit(
            events_tx,
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::RunIndeterminateHalt,
                detail_code: Some(format!(
                    "boot_indeterminate_intents={}",
                    report.indeterminate_tool_intents
                )),
            },
        );
    }
    Ok(BootRecoveryOutcome {
        interrupted_runs: report.interrupted_run_ids.len(),
        indeterminate_intents: report.indeterminate_tool_intents,
        replayed_safe_intents,
    })
}
