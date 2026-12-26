//! Checkpoint-verified speculative edits: pre-edit BLAKE3 snapshots, confined multi-file apply,
//! explicit verification command execution, and automatic rollback with checkpoint pruning.

#[cfg(feature = "desktop-host")]
use std::collections::HashMap;
#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
#[cfg(feature = "desktop-host")]
use std::time::{Duration, Instant};

#[cfg(feature = "desktop-host")]
use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::BistreResult;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{
    CapturedSnapshot, DiagnosticKey, MAX_VERIFICATION_OUTPUT_BYTES, PreEditFileState,
    RollbackAction, RollbackPlan, RollbackReport, RollbackTrigger, SPECULATIVE_ABSENT_DIGEST,
    SpeculativeBatchMachine, SpeculativeEditOutcome, SpeculativeEditRequest, SpeculativeFileOp,
    ToolRiskTier, VerificationCheckResult, VerificationCheckStatus, VerificationCommand,
    bound_verification_output, classify_verification_outcome, format_rollback_confirmation,
    format_speculative_summary, validate_speculative_request,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::err_invalid;
#[cfg(feature = "desktop-host")]
use crate::tool_spill::{err_internal, err_not_found, err_tier};
#[cfg(feature = "desktop-host")]
use crate::tools::rewind::{ConflictedRestoreOutcome, restore_file_checked};
#[cfg(feature = "desktop-host")]
use crate::tools::secret_paths::{
    atomic_write_in_workspace, normalize_rel, read_workspace_file_confined,
    verify_no_reparse_ancestors, verify_workspace_target_writable,
};
use crate::tools::secret_paths::{is_forbidden_secret_path, shell_command_targets_secret_path};
#[cfg(feature = "desktop-host")]
use crate::tools::untrusted::wrap_untrusted;
#[cfg(feature = "desktop-host")]
use crate::tools::{
    MAX_READ_FILE_BYTES, OutputTrustPolicy, apply_replacement_with_mode, bytes_blake3,
    compute_unified_diff,
};
use crate::tools::{ReadLedger, ToolExecutionOutput};

#[cfg(feature = "desktop-host")]
const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;

/// Canonical JSON schema for the `speculative_edit` built-in tool.
pub(crate) fn speculative_edit_schema() -> Value {
    crate::tools::dispatch::parse_schema(
        r#"{"name":"speculative_edit","description":"Apply multi-file edits with pre-edit checkpoints, run explicit verify commands, and auto-rollback on failure.","parameters":{"type":"object","properties":{"operations":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["edit","write","delete"]},"path":{"type":"string"},"target":{"type":"string"},"replacement":{"type":"string"},"replace_all":{"type":"boolean"},"content":{"type":"string"}},"required":["op","path"]}},"verify":{"type":"array","items":{"type":"object","properties":{"command":{"type":"string"},"label":{"type":"string"},"timeout_secs":{"type":"integer"}},"required":["command"]}}},"required":["operations","verify"]}}"#,
    )
}

/// Returns `true` when any operation path or verification command targets a forbidden secret or
/// traversal path (used by `classify_tool_risk` to fail closed with `Tier3Blocked`).
#[must_use]
pub(crate) fn has_forbidden_speculative_args(args: &Value) -> bool {
    let bad_path = args
        .get("operations")
        .and_then(Value::as_array)
        .is_some_and(|ops| {
            ops.iter().any(|op| {
                op.get("path")
                    .and_then(Value::as_str)
                    .is_some_and(is_forbidden_secret_path)
            })
        });
    let bad_cmd = args
        .get("verify")
        .and_then(Value::as_array)
        .is_some_and(|checks| {
            checks.iter().any(|c| {
                c.get("command")
                    .and_then(Value::as_str)
                    .is_some_and(shell_command_targets_secret_path)
            })
        });
    bad_path || bad_cmd
}

#[cfg(feature = "desktop-host")]
struct PreImageEntry {
    root: PathBuf,
    rel: String,
    bytes: Option<Vec<u8>>,
}

/// RAII transaction owner for one speculative edit batch.
/// Dropping an uncommitted session automatically triggers conflict-checked rollback,
/// checkpoint pruning, and `ReadLedger` invalidation for all normalized paths.
#[cfg(feature = "desktop-host")]
struct SpeculativeEditSession {
    storage: Arc<StorageHandle>,
    read_ledger: Arc<ReadLedger>,
    thread_id: String,
    machine: SpeculativeBatchMachine,
    pre_images: HashMap<String, PreImageEntry>,
    final_digests: HashMap<String, Option<String>>,
    diffs: Vec<String>,
    started: Instant,
    settled: bool,
}

#[cfg(feature = "desktop-host")]
impl SpeculativeEditSession {
    fn begin(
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

    fn rollback(mut self, trigger: RollbackTrigger) -> ToolExecutionOutput {
        self.settled = true;
        let report = self.execute_rollback(trigger);
        let machine = std::mem::take(&mut self.machine);
        let outcome = machine.into_outcome(Some(report));
        build_rollback_output(&outcome, self.started)
    }

    fn commit(mut self) -> BistreResult<ToolExecutionOutput> {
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

#[cfg(feature = "desktop-host")]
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

/// Executes a checkpoint-verified speculative edit batch:
/// 1. Validates request, workspace confinement, and verification command safety.
/// 2. Snapshots each file into `workspace_checkpoints` before mutating disk.
/// 3. Runs each explicit verification command against the speculative workspace.
/// 4. Commits on pass, or automatically rolls back disk + prunes speculative checkpoints on error,
///    verification failure, or cancellation.
#[cfg(not(feature = "desktop-host"))]
pub(crate) async fn run_speculative_edit(
    _storage: &Arc<StorageHandle>,
    _read_ledger: &Arc<ReadLedger>,
    _roots: &[PathBuf],
    _ids: (&str, Option<&str>, Option<&str>),
    _args: &Value,
    _cancel: &CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    std::future::ready(Err(err_invalid("desktop_host_required"))).await
}

#[cfg(feature = "desktop-host")]
pub(crate) async fn run_speculative_edit(
    storage: &Arc<StorageHandle>,
    read_ledger: &Arc<ReadLedger>,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    args: &Value,
    cancel: &CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let req: SpeculativeEditRequest = bistre_protocol::from_json_value(args)
        .map_err(|_| err_invalid("invalid_speculative_request"))?;
    validate_speculative_request(&req)?;
    let primary = preflight_confinement(roots, &req, cancel)?;

    let mut session = SpeculativeEditSession::begin(
        Arc::clone(storage),
        Arc::clone(read_ledger),
        ids.0.to_owned(),
        started,
    )?;

    if let Some(trigger) = apply_operations(roots, ids, &req.operations, cancel, &mut session) {
        return Ok(session.rollback(trigger));
    }

    session.machine.begin_verify()?;
    for (idx, check) in req.verify.iter().enumerate() {
        if cancel.is_cancelled() {
            return Ok(session.rollback(RollbackTrigger::Cancelled));
        }
        let res = run_verification_check(primary, check, cancel).await;
        let status = res.status.clone();
        let passed = session.machine.record_check_result(res)?;
        if !passed {
            let trigger = if status == VerificationCheckStatus::Cancelled {
                RollbackTrigger::Cancelled
            } else {
                RollbackTrigger::VerificationFailed {
                    check_index: idx,
                    command: check.command.clone(),
                    status,
                }
            };
            return Ok(session.rollback(trigger));
        }
    }

    session.commit()
}

#[cfg(feature = "desktop-host")]
fn preflight_confinement<'a>(
    roots: &'a [PathBuf],
    req: &SpeculativeEditRequest,
    cancel: &CancellationToken,
) -> BistreResult<&'a Path> {
    let primary = roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    if cancel.is_cancelled() {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    for op in &req.operations {
        let (root, rel) = resolve_confined_path(roots, op.path())?;
        let _canon = verify_no_reparse_ancestors(&root, &rel)?;
    }
    for check in &req.verify {
        if shell_command_targets_secret_path(&check.command) {
            return Err(err_tier("tier3_shell_blocked"));
        }
    }
    Ok(primary)
}

#[cfg(feature = "desktop-host")]
fn resolve_confined_path(roots: &[PathBuf], raw: &str) -> BistreResult<(PathBuf, String)> {
    let (root, rel) = crate::agent_context::resolve_workspace_path(roots, raw)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    let clean = normalize_rel(rel);
    if clean.is_empty() {
        return Err(err_invalid("speculative_empty_path"));
    }
    if is_forbidden_secret_path(&clean) {
        return Err(err_tier("tier3_secret_path_blocked"));
    }
    Ok((root.to_path_buf(), clean))
}

#[cfg(feature = "desktop-host")]
fn apply_operations(
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    operations: &[SpeculativeFileOp],
    cancel: &CancellationToken,
    session: &mut SpeculativeEditSession,
) -> Option<RollbackTrigger> {
    for (idx, op) in operations.iter().enumerate() {
        if cancel.is_cancelled() {
            return Some(RollbackTrigger::Cancelled);
        }
        if let Err(err) = apply_one_operation(roots, ids, op, session) {
            let detail = err
                .detail_code
                .unwrap_or_else(|| err.key.as_key().to_owned());
            return Some(RollbackTrigger::MidBatchApplyError {
                operation_index: idx,
                file_path: op.path().to_owned(),
                detail,
            });
        }
    }
    None
}

#[cfg(feature = "desktop-host")]
fn apply_one_operation(
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    op: &SpeculativeFileOp,
    session: &mut SpeculativeEditSession,
) -> BistreResult<()> {
    let raw = op.path();
    let (root, rel) = resolve_confined_path(roots, raw)?;
    let dir = crate::fs_tools::open_root(&root)?;
    let existing = match read_workspace_file_confined(&root, &rel, MAX_READ_FILE_BYTES, "missing") {
        Ok(bytes) => Some(bytes),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => None,
        Err(err) => return Err(err),
    };
    let snap_key = snapshot_key(roots, &root, &rel);
    if !session.pre_images.contains_key(&snap_key)
        && let Some(ref pre_bytes) = existing
    {
        if matches!(op, SpeculativeFileOp::Write { .. })
            && !session.read_ledger.has_read(ids.0, &snap_key)
        {
            return Err(crate::tool_spill::err_stale_read("read_before_overwrite"));
        }
        session
            .read_ledger
            .check_fresh(ids.0, &snap_key, &bytes_blake3(pre_bytes))?;
    }
    let (target_bytes, diff) = compute_target_bytes(op, existing.as_deref())?;
    if target_bytes.is_some() {
        verify_workspace_target_writable(&root, &rel)?;
    }

    let (pre_state, pre_blob) = match &existing {
        Some(bytes) => (
            PreEditFileState::Existing {
                blake3: bytes_blake3(bytes),
                byte_len: bytes.len(),
            },
            bytes.clone(),
        ),
        None => (PreEditFileState::Absent, Vec::new()),
    };
    let after_digest = target_bytes
        .as_deref()
        .map_or_else(|| SPECULATIVE_ABSENT_DIGEST.to_owned(), bytes_blake3);

    // Checkpoint-before-disk ordering: persist pre-image snapshot before mutating disk.
    let cp = session.storage.save_workspace_checkpoint(
        ids.0.to_owned(),
        ids.1.map(str::to_owned),
        ids.2.map(str::to_owned),
        rel.clone(),
        pre_state.digest().to_owned(),
        after_digest.clone(),
        pre_blob,
    )?;

    session
        .pre_images
        .entry(snap_key.clone())
        .or_insert_with(|| PreImageEntry {
            root: root.clone(),
            rel: rel.clone(),
            bytes: existing,
        });
    session.machine.record_snapshot(CapturedSnapshot {
        file_path: snap_key.clone(),
        pre_state,
        after_blake3: after_digest.clone(),
        checkpoint_id: cp.id,
    })?;

    if let Some(bytes) = target_bytes {
        crate::fs_tools::create_parent(&dir, &rel)?;
        atomic_write_in_workspace(&root, &dir, &rel, &bytes)?;
        session.final_digests.insert(snap_key, Some(after_digest));
    } else {
        unlink_confined_file(&root, Path::new(&rel))
            .map_err(|_| err_internal("speculative_delete_failed"))?;
        session.final_digests.insert(snap_key, None);
    }
    if let Some(d) = diff.filter(|s| !s.trim().is_empty()) {
        session.diffs.push(format!("--- {rel}\n{d}"));
    }
    Ok(())
}

#[cfg(feature = "desktop-host")]
fn compute_target_bytes(
    op: &SpeculativeFileOp,
    existing: Option<&[u8]>,
) -> BistreResult<(Option<Vec<u8>>, Option<String>)> {
    match op {
        SpeculativeFileOp::Edit {
            target,
            replacement,
            replace_all,
            ..
        } => {
            let pre_bytes = existing.ok_or_else(|| err_not_found("edit_not_found"))?;
            let before = std::str::from_utf8(pre_bytes).map_err(|_| err_invalid("invalid_utf8"))?;
            let after = apply_replacement_with_mode(before, target, replacement, *replace_all)?;
            let diff = compute_unified_diff(before, &after);
            Ok((Some(after.into_bytes()), Some(diff)))
        }
        SpeculativeFileOp::Write { content, .. } => {
            if content.len() > MAX_WRITE_BYTES {
                return Err(err_invalid("write_too_large"));
            }
            let diff = match existing.map(std::str::from_utf8) {
                Some(Ok(before)) => Some(compute_unified_diff(before, content)),
                None => Some(compute_unified_diff("", content)),
                Some(Err(_)) => None,
            };
            Ok((Some(content.as_bytes().to_vec()), diff))
        }
        SpeculativeFileOp::Delete { .. } => {
            let pre_bytes = existing.ok_or_else(|| err_not_found("delete_not_found"))?;
            let diff = match std::str::from_utf8(pre_bytes) {
                Ok(before) => Some(compute_unified_diff(before, "")),
                Err(_) => None,
            };
            Ok((None, diff))
        }
    }
}

#[cfg(feature = "desktop-host")]
fn snapshot_key(roots: &[PathBuf], root: &Path, rel: &str) -> String {
    if roots.len() <= 1 || roots.first().is_some_and(|p| p == root) {
        rel.to_owned()
    } else {
        let name = root
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("workspace");
        format!("{name}/{rel}")
    }
}

#[cfg(feature = "desktop-host")]
async fn run_verification_check(
    workspace_root: &Path,
    check: &VerificationCommand,
    cancel: &CancellationToken,
) -> VerificationCheckResult {
    let started = Instant::now();
    let timeout = Duration::from_secs(check.effective_timeout_secs());
    let (cmd, shell_kind) =
        crate::agent::shell_exec::build_shell_or_direct_command(&check.command, workspace_root);
    let exec_res =
        crate::process_util::run_bounded_cancellable_progress(cmd, timeout, None, Some(cancel))
            .await;
    let duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);

    let (status, raw_output) = match exec_res {
        Ok(output) => {
            let code = output.status.code();
            let status = classify_verification_outcome(code, false, false, None);
            let combined = combine_verification_output(&output, shell_kind);
            (status, combined)
        }
        Err(err) => {
            let detail = err.detail_code.as_deref().unwrap_or(err.key.as_key());
            let timed_out = detail == "process_timeout";
            let cancelled = detail == "cancelled";
            let spawn_err = (!timed_out && !cancelled).then_some(detail);
            let status = classify_verification_outcome(None, timed_out, cancelled, spawn_err);
            (status, format!("[verification error: {detail}]"))
        }
    };
    let (bounded_output, truncated) =
        bound_verification_output(&raw_output, MAX_VERIFICATION_OUTPUT_BYTES);
    VerificationCheckResult {
        label: check.display_label().to_owned(),
        command: check.command.clone(),
        status,
        duration_ms,
        bounded_output,
        truncated,
    }
}

#[cfg(feature = "desktop-host")]
fn combine_verification_output(
    output: &std::process::Output,
    shell_kind: Option<crate::process_util::ShellKind>,
) -> String {
    let raw_stdout = String::from_utf8_lossy(&output.stdout);
    let clean_stdout = crate::shell_progress::sanitize_terminal_output(&raw_stdout);
    let raw_stderr = String::from_utf8_lossy(&output.stderr);
    let decoded_stderr = if shell_kind.is_some_and(crate::process_util::ShellKind::is_powershell) {
        crate::process_util::decode_clixml(&raw_stderr)
    } else {
        raw_stderr.into_owned()
    };
    let clean_stderr = crate::shell_progress::sanitize_terminal_output(&decoded_stderr);
    let mut combined = String::new();
    if !clean_stdout.is_empty() {
        combined.push_str(&clean_stdout);
    }
    if !clean_stderr.is_empty() {
        if !combined.is_empty() {
            combined.push('\n');
        }
        combined.push_str("[stderr]\n");
        combined.push_str(&clean_stderr);
    }
    combined
}

#[cfg(feature = "desktop-host")]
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

#[cfg(feature = "desktop-host")]
fn build_commit_output(
    outcome: &SpeculativeEditOutcome,
    diffs: &[String],
    started: Instant,
) -> ToolExecutionOutput {
    let summary = format_speculative_summary(outcome);
    let mut sections = vec![
        "status: committed".to_owned(),
        format!("files: {}", outcome.committed_files.join(", ")),
        format!("checkpoints: {}", outcome.checkpoint_ids.join(", ")),
    ];
    append_framed_checks(&mut sections, &outcome.verification_results);
    let mut out = ToolExecutionOutput::simple(
        "speculative_edit",
        ToolRiskTier::Tier2ExternalSideEffect,
        true,
        summary,
        sections.join("\n"),
    )
    .with_duration(started);
    out.trust_policy = OutputTrustPolicy::AlreadyFramed;
    out.checkpoint_id = outcome.checkpoint_ids.first().cloned();
    if !diffs.is_empty() {
        out.diff_text = Some(diffs.join("\n"));
    }
    out
}

#[cfg(feature = "desktop-host")]
fn build_rollback_output(
    outcome: &SpeculativeEditOutcome,
    started: Instant,
) -> ToolExecutionOutput {
    let summary = format_speculative_summary(outcome);
    let mut sections = vec![format!("status: {summary}")];
    if let Some(ref rb) = outcome.rollback {
        sections.push(format_rollback_confirmation(rb));
    }
    append_framed_checks(&mut sections, &outcome.verification_results);
    let mut out = ToolExecutionOutput::simple(
        "speculative_edit",
        ToolRiskTier::Tier2ExternalSideEffect,
        false,
        summary,
        sections.join("\n"),
    )
    .with_duration(started);
    out.trust_policy = OutputTrustPolicy::AlreadyFramed;
    out
}

#[cfg(feature = "desktop-host")]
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

#[cfg(test)]
#[path = "speculative_edit_tests.rs"]
mod tests;
