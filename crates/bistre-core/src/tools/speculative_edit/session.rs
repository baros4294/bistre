//! RAII transaction session, state-machine ownership, and framed tool output builders
//! for checkpoint-verified speculative edits.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use bistre_protocol::{
    BistreResult, CapturedSnapshot, DiagnosticKey, RollbackReport, RollbackTrigger,
    SpeculativeBatchMachine, SpeculativeEditOutcome, ToolRiskTier, VerificationCheckResult,
    format_rollback_confirmation, format_speculative_summary,
};
use bistre_storage::StorageHandle;

use super::rollback::execute_rollback_plan;
use crate::tools::untrusted::wrap_untrusted;
use crate::tools::{OutputTrustPolicy, ReadLedger, ToolExecutionOutput};

pub(super) struct PreImageEntry {
    pub(super) root: PathBuf,
    pub(super) rel: String,
    pub(super) bytes: Option<Vec<u8>>,
}

/// RAII transaction owner for one speculative edit batch.
/// Dropping an uncommitted session automatically triggers conflict-checked rollback,
/// checkpoint pruning, and `ReadLedger` invalidation for all normalized paths.
pub(super) struct SpeculativeEditSession {
    pub(super) storage: Arc<StorageHandle>,
    pub(super) read_ledger: Arc<ReadLedger>,
    thread_id: String,
    machine: SpeculativeBatchMachine,
    pre_images: HashMap<String, PreImageEntry>,
    final_digests: HashMap<String, Option<String>>,
    diffs: Vec<String>,
    started: Instant,
    settled: bool,
}

impl SpeculativeEditSession {
    pub(super) fn begin(
        storage: Arc<StorageHandle>,
        read_ledger: Arc<ReadLedger>,
        thread_id: String,
        started: Instant,
    ) -> BistreResult<Self> {
        let mut machine = SpeculativeBatchMachine::new();
        machine.begin_apply()?;
        Ok(Self {
            storage,
            read_ledger,
            thread_id,
            machine,
            pre_images: HashMap::new(),
            final_digests: HashMap::new(),
            diffs: Vec::new(),
            started,
            settled: false,
        })
    }

    pub(super) fn has_pre_image(&self, snap_key: &str) -> bool {
        self.pre_images.contains_key(snap_key)
    }

    pub(super) fn insert_pre_image(&mut self, snap_key: String, entry: PreImageEntry) {
        self.pre_images.insert(snap_key, entry);
    }

    pub(super) fn record_snapshot(&mut self, snapshot: CapturedSnapshot) -> BistreResult<()> {
        self.machine.record_snapshot(snapshot)
    }

    pub(super) fn record_final_digest(&mut self, snap_key: String, digest: Option<String>) {
        self.final_digests.insert(snap_key, digest);
    }

    pub(super) fn push_diff(&mut self, diff: String) {
        self.diffs.push(diff);
    }

    pub(super) fn begin_verify(&mut self) -> BistreResult<()> {
        self.machine.begin_verify()
    }

    pub(super) fn record_check_result(
        &mut self,
        result: VerificationCheckResult,
    ) -> BistreResult<bool> {
        self.machine.record_check_result(result)
    }

    fn execute_rollback(&mut self, trigger: RollbackTrigger) -> RollbackReport {
        let plan = match self.machine.begin_rollback(trigger) {
            Ok(plan) => plan,
            Err(err) => {
                tracing::error!(
                    key = err.key.as_key(),
                    %err,
                    "speculative_edit state transition failed during rollback"
                );
                self.machine.build_rollback_plan()
            }
        };
        let report = execute_rollback_plan(&self.storage, &plan, &self.pre_images);
        for snap_key in self.pre_images.keys() {
            self.read_ledger.invalidate_path(snap_key);
        }
        if let Err(err) = self.machine.finish_rollback(&report) {
            tracing::error!(
                key = err.key.as_key(),
                %err,
                "speculative_edit finish_rollback transition failed"
            );
        }
        report
    }

    pub(super) fn rollback(mut self, trigger: RollbackTrigger) -> ToolExecutionOutput {
        self.settled = true;
        let report = self.execute_rollback(trigger);
        let machine = std::mem::take(&mut self.machine);
        let outcome = machine.into_outcome(Some(report));
        build_rollback_output(&outcome, self.started)
    }

    pub(super) fn commit(mut self) -> BistreResult<ToolExecutionOutput> {
        self.machine.commit()?;
        self.settled = true;
        let mut keys: Vec<&String> = self.final_digests.keys().collect();
        keys.sort_unstable();
        for snap_key in keys {
            match self.final_digests.get(snap_key).and_then(Option::as_deref) {
                Some(digest) => self.read_ledger.record(&self.thread_id, snap_key, digest),
                None => self.read_ledger.invalidate_path(snap_key),
            }
        }
        let machine = std::mem::take(&mut self.machine);
        let outcome = machine.into_outcome(None);
        Ok(build_commit_output(&outcome, &self.diffs, self.started))
    }
}

impl Drop for SpeculativeEditSession {
    fn drop(&mut self) {
        if !self.settled && !self.pre_images.is_empty() {
            self.settled = true;
            let report = self.execute_rollback(RollbackTrigger::Cancelled);
            if !report.is_clean() {
                tracing::error!(
                    key = DiagnosticKey::StorageIoError.as_key(),
                    failed = report.failed_files.len(),
                    conflicted = report.conflicted_files.len(),
                    unpruned = report.unpruned_checkpoint_ids.len(),
                    "speculative_edit drop-guard rollback incomplete"
                );
            }
        }
    }
}

fn build_commit_output(
    outcome: &SpeculativeEditOutcome,
    diffs: &[String],
    started: Instant,
) -> ToolExecutionOutput {
    let summary = format_speculative_summary(outcome);
    let sections = vec![
        "status: committed".to_owned(),
        format!("files: {}", outcome.committed_files.join(", ")),
        format!("checkpoints: {}", outcome.checkpoint_ids.join(", ")),
    ];
    let mut out = build_speculative_output(
        true,
        summary,
        sections,
        &outcome.verification_results,
        started,
    );
    out.checkpoint_id = outcome.checkpoint_ids.first().cloned();
    if !diffs.is_empty() {
        out.diff_text = Some(diffs.join("\n"));
    }
    out
}

fn build_rollback_output(
    outcome: &SpeculativeEditOutcome,
    started: Instant,
) -> ToolExecutionOutput {
    let summary = format_speculative_summary(outcome);
    let mut sections = vec![format!("status: {summary}")];
    if let Some(ref rb) = outcome.rollback {
        sections.push(format_rollback_confirmation(rb));
    }
    build_speculative_output(
        false,
        summary,
        sections,
        &outcome.verification_results,
        started,
    )
}

fn build_speculative_output(
    ok: bool,
    summary: String,
    mut sections: Vec<String>,
    checks: &[VerificationCheckResult],
    started: Instant,
) -> ToolExecutionOutput {
    append_framed_checks(&mut sections, checks);
    let mut out = ToolExecutionOutput::simple(
        "speculative_edit",
        ToolRiskTier::Tier2ExternalSideEffect,
        ok,
        summary,
        sections.join("\n"),
    )
    .with_duration(started);
    out.trust_policy = OutputTrustPolicy::AlreadyFramed;
    out
}

fn append_framed_checks(sections: &mut Vec<String>, checks: &[VerificationCheckResult]) {
    for (idx, check) in checks.iter().enumerate() {
        sections.push(format!(
            "verify[{idx}]: {} | command: {} | duration_ms: {} | truncated: {}",
            check.status.summary_label(),
            check.command,
            check.duration_ms,
            check.truncated
        ));
        if !check.bounded_output.trim().is_empty() {
            let source = format!("speculative_edit:verify:{idx}");
            sections.push(wrap_untrusted(&source, &check.bounded_output));
        }
    }
}
