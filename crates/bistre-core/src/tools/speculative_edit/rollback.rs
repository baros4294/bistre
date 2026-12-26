//! Conflict-checked workspace file restoration and checkpoint pruning for rolled-back
//! speculative edit batches.

use std::collections::HashMap;

use bistre_protocol::{DiagnosticKey, RollbackAction, RollbackPlan, RollbackReport};
use bistre_storage::StorageHandle;

use super::session::PreImageEntry;
use crate::tools::rewind::{ConflictedRestoreOutcome, restore_file_checked};

pub(super) fn execute_rollback_plan(
    storage: &StorageHandle,
    plan: &RollbackPlan,
    pre_images: &HashMap<String, PreImageEntry>,
) -> RollbackReport {
    let mut report = RollbackReport::default();
    let mut prunable_ids: Vec<String> = Vec::new();
    for step in &plan.steps {
        let Some(entry) = pre_images
            .get(&step.file_path)
            .filter(|_| step.action != RollbackAction::Unknown)
        else {
            report.failed_files.push(step.file_path.clone());
            continue;
        };
        let res = restore_file_checked(
            &entry.root,
            &entry.rel,
            &step.expected_pre_blake3,
            &step.expected_after_blake3,
            entry.bytes.as_deref(),
        );
        match res {
            Ok(
                outcome @ (ConflictedRestoreOutcome::Restored
                | ConflictedRestoreOutcome::Deleted
                | ConflictedRestoreOutcome::AlreadyRestored),
            ) => {
                let target = match (outcome, step.action) {
                    (ConflictedRestoreOutcome::Deleted, _)
                    | (
                        ConflictedRestoreOutcome::AlreadyRestored,
                        RollbackAction::DeleteCreatedFile,
                    ) => &mut report.deleted_files,
                    _ => &mut report.restored_files,
                };
                target.push(step.file_path.clone());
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
