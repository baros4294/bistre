//! Checkpoint-verified speculative edits: pre-edit BLAKE3 snapshots, confined multi-file apply,
//! explicit verification command execution, and automatic rollback with checkpoint pruning.

#[cfg(feature = "desktop-host")]
mod session;
#[cfg(feature = "desktop-host")]
mod staging;
#[cfg(feature = "desktop-host")]
mod verify;

use std::path::PathBuf;
use std::sync::Arc;
#[cfg(feature = "desktop-host")]
use std::time::Instant;

use bistre_protocol::BistreResult;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{
    SpeculativeEditOutcome, SpeculativeEditRequest, ToolRiskTier, VerificationCheckResult,
    format_rollback_confirmation, format_speculative_summary, validate_speculative_request,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

#[cfg(feature = "desktop-host")]
use self::session::SpeculativeEditSession;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::err_invalid;
#[cfg(feature = "desktop-host")]
use crate::tools::OutputTrustPolicy;
use crate::tools::secret_paths::{is_forbidden_secret_path, shell_command_targets_secret_path};
#[cfg(feature = "desktop-host")]
use crate::tools::untrusted::wrap_untrusted;
use crate::tools::{ReadLedger, ToolExecutionOutput};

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
    let primary = staging::preflight_confinement(roots, &req, cancel)?;

    let mut session = SpeculativeEditSession::begin(
        Arc::clone(storage),
        Arc::clone(read_ledger),
        ids.0.to_owned(),
        started,
    )?;

    if let Some(trigger) =
        staging::apply_operations(roots, ids, &req.operations, cancel, &mut session)
    {
        return Ok(session.rollback(trigger));
    }

    if let Some(trigger) =
        verify::run_verification_suite(primary, &req.verify, cancel, &mut session).await?
    {
        return Ok(session.rollback(trigger));
    }

    session.commit()
}

#[cfg(feature = "desktop-host")]
pub(super) fn build_commit_output(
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
pub(super) fn build_rollback_output(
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
mod tests;
