//! Pure, storage-independent state machine, snapshot/rollback planner, and verification
//! classification for checkpoint-verified speculative edits.

use std::collections::HashMap;

use serde::Serialize;

use crate::{BistreError, BistreResult, DiagnosticKey};

/// Canonical digest sentinel recording that a file did not exist before a speculative edit.
pub const SPECULATIVE_ABSENT_DIGEST: &str = "absent";
/// Maximum file operations allowed in one speculative edit batch.
pub const MAX_SPECULATIVE_OPERATIONS: usize = 32;
/// Maximum explicit verification commands allowed in one speculative edit batch.
pub const MAX_SPECULATIVE_VERIFICATION_CHECKS: usize = 8;
/// Maximum raw output bytes retained per verification command before untrusted framing.
pub const MAX_VERIFICATION_OUTPUT_BYTES: usize = 16 * 1024;
/// Default per-command verification timeout in seconds.
pub const DEFAULT_VERIFY_TIMEOUT_SECS: u64 = 120;
/// Maximum per-command verification timeout in seconds.
pub const MAX_VERIFY_TIMEOUT_SECS: u64 = 600;

/// One file mutation inside a speculative edit batch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum SpeculativeFileOp {
    /// Replace `target` with `replacement` in an existing UTF-8 workspace file.
    Edit {
        path: String,
        target: String,
        replacement: String,
        #[serde(default)]
        replace_all: bool,
    },
    /// Create a new UTF-8 file or overwrite an existing workspace file.
    Write { path: String, content: String },
    /// Delete an existing regular workspace file.
    Delete { path: String },
}

crate::impl_tagged_deserialize!(
    SpeculativeFileOp,
    tag = "op",
    variants = {
        Edit => "edit" {
            path: String,
            target: String,
            replacement: String,
            #[default]
            replace_all: bool,
        },
        Write => "write" {
            path: String,
            content: String,
        },
        Delete => "delete" {
            path: String,
        },
    }
);

impl SpeculativeFileOp {
    /// Returns the raw workspace-relative path targeted by this operation.
    #[must_use]
    pub fn path(&self) -> &str {
        match self {
            Self::Edit { path, .. } | Self::Write { path, .. } | Self::Delete { path } => path,
        }
    }
}

/// Explicit verification command executed against the speculative workspace state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct VerificationCommand {
    /// Explicit command string (no implicit auto-detection or fallback heuristics).
    pub command: String,
    /// Optional short label identifying the check (for example `"tests"` or `"lint"`).
    #[serde(default)]
    pub label: Option<String>,
    /// Optional per-command timeout in seconds (clamped to `1..=MAX_VERIFY_TIMEOUT_SECS`).
    #[serde(default)]
    pub timeout_secs: Option<u64>,
}

impl VerificationCommand {
    /// Returns the bounded timeout in seconds for this verification check.
    #[must_use]
    pub fn effective_timeout_secs(&self) -> u64 {
        self.timeout_secs
            .unwrap_or(DEFAULT_VERIFY_TIMEOUT_SECS)
            .clamp(1, MAX_VERIFY_TIMEOUT_SECS)
    }

    /// Returns the display label, falling back to the trimmed command string.
    #[must_use]
    pub fn display_label(&self) -> &str {
        self.label
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.command.trim())
    }
}

/// Request payload for a checkpoint-verified speculative edit batch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct SpeculativeEditRequest {
    pub operations: Vec<SpeculativeFileOp>,
    pub verify: Vec<VerificationCommand>,
}

/// Validates structural invariants of a [`SpeculativeEditRequest`] before any disk I/O.
pub fn validate_speculative_request(req: &SpeculativeEditRequest) -> BistreResult<()> {
    if req.operations.is_empty() || req.operations.len() > MAX_SPECULATIVE_OPERATIONS {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "speculative_operations_count",
        ));
    }
    if req.verify.is_empty() || req.verify.len() > MAX_SPECULATIVE_VERIFICATION_CHECKS {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "speculative_verify_count",
        ));
    }
    for (idx, op) in req.operations.iter().enumerate() {
        if op.path().trim().is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                format!("speculative_empty_path={idx}"),
            ));
        }
        if let SpeculativeFileOp::Edit { target, .. } = op
            && target.is_empty()
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                format!("speculative_empty_target={idx}"),
            ));
        }
    }
    for (idx, check) in req.verify.iter().enumerate() {
        if check.command.trim().is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                format!("speculative_empty_verify_command={idx}"),
            ));
        }
    }
    Ok(())
}

/// Observed state of a workspace file immediately before a speculative mutation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PreEditFileState {
    /// File existed on disk with this exact BLAKE3 digest and byte length.
    Existing { blake3: String, byte_len: usize },
    /// File did not exist before the edit batch; rollback must delete it.
    Absent,
}

crate::impl_tagged_deserialize!(
    PreEditFileState,
    tag = "kind",
    variants = {
        Existing => "existing" { blake3: String, byte_len: usize },
        Absent => "absent",
    }
);

impl PreEditFileState {
    /// Returns the canonical `before_blake3` digest stored in `workspace_checkpoints`.
    #[must_use]
    pub fn digest(&self) -> &str {
        match self {
            Self::Existing { blake3, .. } => blake3.as_str(),
            Self::Absent => SPECULATIVE_ABSENT_DIGEST,
        }
    }
}

/// Checkpoint record captured before mutating a workspace file in a speculative batch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct CapturedSnapshot {
    pub file_path: String,
    pub pre_state: PreEditFileState,
    pub after_blake3: String,
    pub checkpoint_id: String,
}

/// Disk operation needed to restore one file during speculative rollback.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
#[serde(rename_all = "snake_case")]
pub enum RollbackAction {
    /// Restore exact pre-edit bytes (handles both modified and deleted files).
    RestoreContent,
    /// Remove a file that did not exist before the speculative batch.
    DeleteCreatedFile,
    #[serde(other)]
    Unknown,
}

/// One deterministic step in a [`RollbackPlan`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct RollbackStep {
    pub file_path: String,
    pub action: RollbackAction,
    pub expected_pre_blake3: String,
    /// Final BLAKE3 digest written by this speculative batch for `file_path`
    /// (`SPECULATIVE_ABSENT_DIGEST` when the batch deleted the file).
    pub expected_after_blake3: String,
    /// All checkpoint IDs created for `file_path` during this speculative batch.
    pub checkpoint_ids: Vec<String>,
}

/// Ordered rollback plan that restores all files touched by a speculative batch.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize,
)]
pub struct RollbackPlan {
    pub steps: Vec<RollbackStep>,
}

impl RollbackPlan {
    /// Returns every checkpoint ID covered by this rollback plan.
    #[must_use]
    pub fn all_checkpoint_ids(&self) -> Vec<String> {
        self.steps
            .iter()
            .flat_map(|s| s.checkpoint_ids.iter().cloned())
            .collect()
    }
}

/// Summary of executing a [`RollbackPlan`] on disk and pruning speculative checkpoints.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize,
)]
pub struct RollbackReport {
    pub restored_files: Vec<String>,
    pub deleted_files: Vec<String>,
    pub conflicted_files: Vec<String>,
    pub failed_files: Vec<String>,
    pub pruned_checkpoint_ids: Vec<String>,
    pub unpruned_checkpoint_ids: Vec<String>,
}

impl RollbackReport {
    /// Returns `true` only when every rollback step and checkpoint prune succeeded with zero
    /// failures, zero external-edit conflicts, and zero unpruned checkpoints.
    #[must_use]
    pub fn is_clean(&self) -> bool {
        self.failed_files.is_empty()
            && self.conflicted_files.is_empty()
            && self.unpruned_checkpoint_ids.is_empty()
    }
}

/// Outcome status of a single explicit verification check.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum VerificationCheckStatus {
    Passed,
    Failed { exit_code: i32 },
    TimedOut,
    Cancelled,
    SpawnError { detail: String },
}

crate::impl_tagged_deserialize!(
    VerificationCheckStatus,
    tag = "kind",
    variants = {
        Passed => "passed",
        Failed => "failed" { exit_code: i32 },
        TimedOut => "timed_out",
        Cancelled => "cancelled",
        SpawnError => "spawn_error" { detail: String },
    }
);

impl VerificationCheckStatus {
    /// Returns `true` only when the verification command exited with status 0.
    #[must_use]
    pub fn is_passed(&self) -> bool {
        matches!(self, Self::Passed)
    }

    /// Short machine-readable status label for structured diagnostics.
    #[must_use]
    pub fn summary_label(&self) -> String {
        match self {
            Self::Passed => "passed (exit 0)".to_owned(),
            Self::Failed { exit_code } => format!("failed (exit {exit_code})"),
            Self::TimedOut => "timed_out".to_owned(),
            Self::Cancelled => "cancelled".to_owned(),
            Self::SpawnError { detail } => format!("spawn_error ({detail})"),
        }
    }
}

/// Classifies raw process execution outcome into a [`VerificationCheckStatus`].
#[must_use]
pub fn classify_verification_outcome(
    exit_code: Option<i32>,
    timed_out: bool,
    cancelled: bool,
    spawn_err: Option<&str>,
) -> VerificationCheckStatus {
    if cancelled {
        return VerificationCheckStatus::Cancelled;
    }
    if timed_out {
        return VerificationCheckStatus::TimedOut;
    }
    if let Some(detail) = spawn_err {
        return VerificationCheckStatus::SpawnError {
            detail: detail.to_owned(),
        };
    }
    match exit_code {
        Some(0) => VerificationCheckStatus::Passed,
        Some(code) => VerificationCheckStatus::Failed { exit_code: code },
        None => VerificationCheckStatus::Failed { exit_code: -1 },
    }
}

/// Truncates `raw` on UTF-8 char boundaries to at most `max_bytes`, preserving head and tail
/// when clipped so both initial context and trailing failure diagnostics survive.
#[must_use]
pub fn bound_verification_output(raw: &str, max_bytes: usize) -> (String, bool) {
    const MARKER: &str = "\n[...output truncated...]\n";
    if raw.len() <= max_bytes {
        return (raw.to_owned(), false);
    }
    if max_bytes <= MARKER.len() {
        let cut = raw.floor_char_boundary(max_bytes);
        return (raw.get(..cut).unwrap_or("").to_owned(), true);
    }
    let budget = max_bytes - MARKER.len();
    let head_budget = budget / 3;
    let tail_budget = budget - head_budget;
    let head_end = raw.floor_char_boundary(head_budget);
    let tail_start = raw.ceil_char_boundary(raw.len().saturating_sub(tail_budget));
    let head = raw.get(..head_end).unwrap_or("");
    let tail = raw.get(tail_start..).unwrap_or("");
    let mut out = String::with_capacity(head.len() + MARKER.len() + tail.len());
    out.push_str(head);
    out.push_str(MARKER);
    out.push_str(tail);
    (out, true)
}

/// Recorded result of one verification check executed against the speculative workspace state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct VerificationCheckResult {
    pub label: String,
    pub command: String,
    pub status: VerificationCheckStatus,
    pub duration_ms: i64,
    pub bounded_output: String,
    pub truncated: bool,
}

/// Reason a speculative edit batch triggered automatic rollback.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RollbackTrigger {
    MidBatchApplyError {
        operation_index: usize,
        file_path: String,
        detail: String,
    },
    VerificationFailed {
        check_index: usize,
        command: String,
        status: VerificationCheckStatus,
    },
    Cancelled,
}

crate::impl_tagged_deserialize!(
    RollbackTrigger,
    tag = "kind",
    variants = {
        MidBatchApplyError => "mid_batch_apply_error" {
            operation_index: usize,
            file_path: String,
            detail: String,
        },
        VerificationFailed => "verification_failed" {
            check_index: usize,
            command: String,
            status: VerificationCheckStatus,
        },
        Cancelled => "cancelled",
    }
);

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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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

#[cfg(test)]
#[path = "speculative_edit_tests.rs"]
mod tests;
