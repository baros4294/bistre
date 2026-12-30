//! Fail-closed lifecycle state machine, rollback planner, and outcome formatters
//! for checkpoint-verified speculative edits.

use crate::ThinDeserialize;
use std::collections::HashMap;

use serde::Serialize;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{
    CapturedSnapshot, PreEditFileState, RollbackAction, RollbackPlan, RollbackReport, RollbackStep,
    RollbackTrigger, VerificationCheckResult,
};

/// Lifecycle phase of a [`SpeculativeBatchMachine`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "phase", rename_all = "snake_case")]
pub enum SpeculativeEditPhase {
    Prepared,
    Applying,
    Verifying,
    Committed,
    RollingBack { reason: RollbackTrigger },
    RolledBack { reason: RollbackTrigger },
    RollbackIncomplete { reason: RollbackTrigger },
}

crate::impl_tagged_deserialize!(
    SpeculativeEditPhase,
    tag = "phase",
    variants = {
        Prepared => "prepared",
        Applying => "applying",
        Verifying => "verifying",
        Committed => "committed",
        RollingBack => "rolling_back" { reason: RollbackTrigger },
        RolledBack => "rolled_back" { reason: RollbackTrigger },
        RollbackIncomplete => "rollback_incomplete" { reason: RollbackTrigger },
    }
);

/// Pure, fail-closed state machine governing one checkpoint-verified speculative edit batch.
#[derive(Debug, Clone)]
pub struct SpeculativeBatchMachine {
    phase: SpeculativeEditPhase,
    snapshots: Vec<CapturedSnapshot>,
    checks: Vec<VerificationCheckResult>,
}

impl Default for SpeculativeBatchMachine {
    fn default() -> Self {
        Self::new()
    }
}

impl SpeculativeBatchMachine {
    /// Creates a new speculative batch machine in the `Prepared` phase.
    #[must_use]
    pub fn new() -> Self {
        Self {
            phase: SpeculativeEditPhase::Prepared,
            snapshots: Vec::new(),
            checks: Vec::new(),
        }
    }

    #[must_use]
    pub fn phase(&self) -> &SpeculativeEditPhase {
        &self.phase
    }

    #[must_use]
    pub fn snapshots(&self) -> &[CapturedSnapshot] {
        &self.snapshots
    }

    #[must_use]
    pub fn checks(&self) -> &[VerificationCheckResult] {
        &self.checks
    }

    /// Transitions `Prepared -> Applying`.
    pub fn begin_apply(&mut self) -> BistreResult<()> {
        if self.phase != SpeculativeEditPhase::Prepared {
            return Err(invalid_transition("begin_apply"));
        }
        self.phase = SpeculativeEditPhase::Applying;
        Ok(())
    }

    /// Records a pre-edit checkpoint snapshot during `Applying`.
    pub fn record_snapshot(&mut self, snapshot: CapturedSnapshot) -> BistreResult<()> {
        if self.phase != SpeculativeEditPhase::Applying {
            return Err(invalid_transition("record_snapshot"));
        }
        self.snapshots.push(snapshot);
        Ok(())
    }

    /// Transitions `Applying -> Verifying`.
    pub fn begin_verify(&mut self) -> BistreResult<()> {
        if self.phase != SpeculativeEditPhase::Applying {
            return Err(invalid_transition("begin_verify"));
        }
        self.phase = SpeculativeEditPhase::Verifying;
        Ok(())
    }

    /// Records one verification check result during `Verifying`.
    /// Returns `Ok(true)` if the check passed, `Ok(false)` if it failed/timed out/cancelled.
    pub fn record_check_result(&mut self, result: VerificationCheckResult) -> BistreResult<bool> {
        if self.phase != SpeculativeEditPhase::Verifying {
            return Err(invalid_transition("record_check_result"));
        }
        let passed = result.status.is_passed();
        self.checks.push(result);
        Ok(passed)
    }

    /// Transitions `Verifying -> Committed` after at least one check ran and all passed.
    pub fn commit(&mut self) -> BistreResult<()> {
        if self.phase != SpeculativeEditPhase::Verifying
            || self.checks.is_empty()
            || !self.checks.iter().all(|c| c.status.is_passed())
        {
            return Err(invalid_transition("commit"));
        }
        self.phase = SpeculativeEditPhase::Committed;
        Ok(())
    }

    /// Transitions `Applying | Verifying -> RollingBack` and returns the deterministic
    /// reverse-order [`RollbackPlan`].
    pub fn begin_rollback(&mut self, reason: RollbackTrigger) -> BistreResult<RollbackPlan> {
        if !matches!(
            self.phase,
            SpeculativeEditPhase::Applying | SpeculativeEditPhase::Verifying
        ) {
            return Err(invalid_transition("begin_rollback"));
        }
        self.phase = SpeculativeEditPhase::RollingBack { reason };
        Ok(self.build_rollback_plan())
    }

    /// Completes rollback, transitioning `RollingBack -> RolledBack | RollbackIncomplete`.
    pub fn finish_rollback(&mut self, report: &RollbackReport) -> BistreResult<()> {
        let SpeculativeEditPhase::RollingBack { reason } = self.phase.clone() else {
            return Err(invalid_transition("finish_rollback"));
        };
        self.phase = if report.is_clean() {
            SpeculativeEditPhase::RolledBack { reason }
        } else {
            SpeculativeEditPhase::RollbackIncomplete { reason }
        };
        Ok(())
    }

    /// Builds a deterministic reverse-order rollback plan keeping the earliest pre-edit state
    /// per touched file path and collecting all checkpoint IDs created for each file.
    #[must_use]
    pub fn build_rollback_plan(&self) -> RollbackPlan {
        let mut first_idx_by_path: HashMap<&str, usize> = HashMap::new();
        let mut grouped: Vec<RollbackStep> = Vec::new();
        for snap in &self.snapshots {
            if let Some(&pos) = first_idx_by_path.get(snap.file_path.as_str()) {
                if let Some(step) = grouped.get_mut(pos) {
                    step.expected_after_blake3.clone_from(&snap.after_blake3);
                    step.checkpoint_ids.push(snap.checkpoint_id.clone());
                }
                continue;
            }
            let action = match &snap.pre_state {
                PreEditFileState::Existing { .. } => RollbackAction::RestoreContent,
                PreEditFileState::Absent => RollbackAction::DeleteCreatedFile,
            };
            let pos = grouped.len();
            first_idx_by_path.insert(&snap.file_path, pos);
            grouped.push(RollbackStep {
                file_path: snap.file_path.clone(),
                action,
                expected_pre_blake3: snap.pre_state.digest().to_owned(),
                expected_after_blake3: snap.after_blake3.clone(),
                checkpoint_ids: vec![snap.checkpoint_id.clone()],
            });
        }
        grouped.reverse();
        RollbackPlan { steps: grouped }
    }

    /// Produces the final [`SpeculativeEditOutcome`] snapshot for diagnostics and reporting.
    #[must_use]
    pub fn into_outcome(self, rollback: Option<RollbackReport>) -> SpeculativeEditOutcome {
        let mut committed_files = Vec::new();
        let mut checkpoint_ids = Vec::new();
        if self.phase == SpeculativeEditPhase::Committed {
            for snap in &self.snapshots {
                if !committed_files.contains(&snap.file_path) {
                    committed_files.push(snap.file_path.clone());
                }
                checkpoint_ids.push(snap.checkpoint_id.clone());
            }
        }
        SpeculativeEditOutcome {
            phase: self.phase,
            committed_files,
            checkpoint_ids,
            verification_results: self.checks,
            rollback,
        }
    }
}

/// Complete structured outcome of a checkpoint-verified speculative edit batch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct SpeculativeEditOutcome {
    pub phase: SpeculativeEditPhase,
    pub committed_files: Vec<String>,
    pub checkpoint_ids: Vec<String>,
    pub verification_results: Vec<VerificationCheckResult>,
    pub rollback: Option<RollbackReport>,
}

/// Formats a concise one-line tool summary for timeline display.
#[must_use]
pub fn format_speculative_summary(outcome: &SpeculativeEditOutcome) -> String {
    match &outcome.phase {
        SpeculativeEditPhase::Committed => format!(
            "speculative_edit committed ({} files, {} checks passed)",
            outcome.committed_files.len(),
            outcome.verification_results.len()
        ),
        SpeculativeEditPhase::RolledBack { reason } => {
            format!(
                "speculative_edit rolled back ({})",
                trigger_short_label(reason)
            )
        }
        SpeculativeEditPhase::RollbackIncomplete { reason } => {
            format!(
                "speculative_edit rollback incomplete ({})",
                trigger_short_label(reason)
            )
        }
        _ => "speculative_edit incomplete".to_owned(),
    }
}

/// Formats trusted control metadata for a rollback report (without untrusted command output).
#[must_use]
pub fn format_rollback_confirmation(report: &RollbackReport) -> String {
    let mut lines = Vec::new();
    let status = if report.is_clean() {
        "clean"
    } else {
        "incomplete"
    };
    lines.push(format!("rollback_status: {status}"));
    if !report.restored_files.is_empty() {
        lines.push(format!(
            "restored_files: {}",
            report.restored_files.join(", ")
        ));
    }
    if !report.deleted_files.is_empty() {
        lines.push(format!(
            "deleted_created_files: {}",
            report.deleted_files.join(", ")
        ));
    }
    if !report.conflicted_files.is_empty() {
        lines.push(format!(
            "rollback_conflicted_files: {}",
            report.conflicted_files.join(", ")
        ));
    }
    if !report.failed_files.is_empty() {
        lines.push(format!(
            "rollback_failed_files: {}",
            report.failed_files.join(", ")
        ));
    }
    lines.push(format!(
        "pruned_checkpoints: {}",
        report.pruned_checkpoint_ids.len()
    ));
    if !report.unpruned_checkpoint_ids.is_empty() {
        lines.push(format!(
            "unpruned_checkpoints: {}",
            report.unpruned_checkpoint_ids.len()
        ));
    }
    lines.join("\n")
}

fn trigger_short_label(reason: &RollbackTrigger) -> String {
    match reason {
        RollbackTrigger::MidBatchApplyError {
            operation_index,
            detail,
            ..
        } => format!("apply error at op {operation_index}: {detail}"),
        RollbackTrigger::VerificationFailed { status, .. } => status.summary_label(),
        RollbackTrigger::Cancelled => "cancelled".to_owned(),
    }
}

fn invalid_transition(op: &'static str) -> BistreError {
    BistreError::with_detail(
        DiagnosticKey::InvalidInput,
        format!("speculative_invalid_transition:{op}"),
    )
}
