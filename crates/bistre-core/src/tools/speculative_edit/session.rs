//! RAII speculative edit session, deterministic state transitions, and conflict-checked rollback.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use bistre_protocol::{
    BistreResult, CapturedSnapshot, DiagnosticKey, RollbackAction, RollbackPlan, RollbackReport,
    RollbackTrigger, SpeculativeBatchMachine, VerificationCheckResult,
};
use bistre_storage::StorageHandle;

use super::{build_commit_output, build_rollback_output};
use crate::tools::rewind::{ConflictedRestoreOutcome, restore_file_checked};
use crate::tools::{ReadLedger, ToolExecutionOutput};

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
    pub(super) pre_images: HashMap<String, PreImageEntry>,
    pub(super) final_digests: HashMap<String, Option<String>>,
    pub(super) diffs: Vec<String>,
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

    pub(super) fn record_snapshot(&mut self, snapshot: CapturedSnapshot) -> BistreResult<()> {
        self.machine.record_snapshot(snapshot)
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

fn execute_rollback_plan(
    storage: &StorageHandle,
    plan: &RollbackPlan,
    pre_images: &HashMap<String, PreImageEntry>,
) -> RollbackReport {
    let mut report = RollbackReport::default();
    let mut prunable_ids: Vec<String> = Vec::new();
    for step in &plan.steps {
        let Some(entry) = pre_images.get(&step.file_path) else {
            report.failed_files.push(step.file_path.clone());
            continue;
        };
        if step.action == RollbackAction::Unknown {
            report.failed_files.push(step.file_path.clone());
            continue;
        }
        let res = restore_file_checked(
            &entry.root,
            &entry.rel,
            &step.expected_pre_blake3,
            &step.expected_after_blake3,
            entry.bytes.as_deref(),
        );
        match res {
            Ok(ConflictedRestoreOutcome::Restored) => {
                report.restored_files.push(step.file_path.clone());
                prunable_ids.extend(step.checkpoint_ids.iter().cloned());
            }
            Ok(ConflictedRestoreOutcome::Deleted) => {
                report.deleted_files.push(step.file_path.clone());
                prunable_ids.extend(step.checkpoint_ids.iter().cloned());
            }
            Ok(ConflictedRestoreOutcome::AlreadyRestored) => {
                match step.action {
                    RollbackAction::RestoreContent => {
                        report.restored_files.push(step.file_path.clone());
                    }
                    RollbackAction::DeleteCreatedFile => {
                        report.deleted_files.push(step.file_path.clone());
                    }
                    RollbackAction::Unknown => {}
                }
                prunable_ids.extend(step.checkpoint_ids.iter().cloned());
            }
            Ok(ConflictedRestoreOutcome::Conflict) => {
                tracing::warn!(
                    key = DiagnosticKey::ToolStaleRead.as_key(),
                    file_path = %step.file_path,
                    "speculative_edit rollback skipped conflicted file; retaining checkpoint"
                );
                report.conflicted_files.push(step.file_path.clone());
            }
            Err(err) => {
                tracing::error!(
                    key = err.key.as_key(),
                    file_path = %step.file_path,
                    error = ?err,
                    "speculative_edit rollback failed for file; retaining checkpoint"
                );
                report.failed_files.push(step.file_path.clone());
            }
        }
    }
    if !prunable_ids.is_empty() {
        match storage.delete_workspace_checkpoints(prunable_ids.clone()) {
            Ok(_) => report.pruned_checkpoint_ids = prunable_ids,
            Err(err) => {
                tracing::error!(
                    key = err.key.as_key(),
                    %err,
                    "failed to prune rolled-back speculative checkpoints"
                );
                report.unpruned_checkpoint_ids = prunable_ids;
            }
        }
    }
    report
}
