//! Checkpoint-verified speculative edits: pre-edit BLAKE3 snapshots, confined multi-file apply,
//! explicit verification command execution, and automatic rollback with checkpoint pruning.

#[cfg(feature = "desktop-host")]
mod apply;
#[cfg(feature = "desktop-host")]
mod rollback;
#[cfg(feature = "desktop-host")]
mod session;
#[cfg(feature = "desktop-host")]
mod verify;

#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
#[cfg(feature = "desktop-host")]
use std::time::Instant;

use bistre_protocol::BistreResult;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{SpeculativeEditRequest, validate_speculative_request};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::err_invalid;
#[cfg(feature = "desktop-host")]
use crate::tool_spill::{err_not_found, err_tier};
use crate::tools::secret_paths::{is_forbidden_secret_path, shell_command_targets_secret_path};
#[cfg(feature = "desktop-host")]
use crate::tools::secret_paths::{normalize_rel, verify_no_reparse_ancestors};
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
enum StageOutcome {
    ReadyToVerify {
        primary: PathBuf,
        session: session::SpeculativeEditSession,
    },
    RolledBack(ToolExecutionOutput),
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

    let verify_checks = req.verify.clone();
    let staged = stage_and_apply_blocking(
        Arc::clone(storage),
        Arc::clone(read_ledger),
        roots.to_vec(),
        (
            ids.0.to_owned(),
            ids.1.map(str::to_owned),
            ids.2.map(str::to_owned),
        ),
        req,
        cancel.clone(),
        started,
    )
    .await?;

    let (primary, mut session) = match staged {
        StageOutcome::RolledBack(out) => return Ok(out),
        StageOutcome::ReadyToVerify { primary, session } => (primary, session),
    };

    let verify_outcome =
        verify::run_verification_checks(&primary, &verify_checks, cancel, &mut session).await;
    match verify_outcome {
        Ok(Some(trigger)) => {
            crate::off_worker::blocking(move || Ok(session.rollback(trigger))).await
        }
        Ok(None) => crate::off_worker::blocking(move || session.commit()).await,
        Err(err) => {
            if let Err(drop_err) = crate::off_worker::blocking(move || {
                drop(session);
                Ok(())
            })
            .await
            {
                crate::events::warn_err(
                    &drop_err,
                    "speculative_edit drop-guard offload join failed",
                );
            }
            Err(err)
        }
    }
}

#[cfg(feature = "desktop-host")]
async fn stage_and_apply_blocking(
    storage: Arc<StorageHandle>,
    read_ledger: Arc<ReadLedger>,
    roots: Vec<PathBuf>,
    ids: (String, Option<String>, Option<String>),
    req: SpeculativeEditRequest,
    cancel: CancellationToken,
    started: Instant,
) -> BistreResult<StageOutcome> {
    crate::off_worker::blocking(move || {
        let (primary, resolved_paths) = preflight_confinement(&roots, &req, &cancel)?;
        let primary = primary.to_path_buf();
        let mut session =
            session::SpeculativeEditSession::begin(storage, read_ledger, ids.0.clone(), started)?;
        let id_refs = (ids.0.as_str(), ids.1.as_deref(), ids.2.as_deref());
        if let Some(trigger) = apply::apply_operations(
            &roots,
            id_refs,
            &req.operations,
            &resolved_paths,
            &cancel,
            &mut session,
        ) {
            return Ok(StageOutcome::RolledBack(session.rollback(trigger)));
        }
        Ok(StageOutcome::ReadyToVerify { primary, session })
    })
    .await
}

#[cfg(feature = "desktop-host")]
fn preflight_confinement<'a>(
    roots: &'a [PathBuf],
    req: &SpeculativeEditRequest,
    cancel: &CancellationToken,
) -> BistreResult<(&'a Path, Vec<(PathBuf, String)>)> {
    let primary = roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    if cancel.is_cancelled() {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    let mut resolved = Vec::with_capacity(req.operations.len());
    for op in &req.operations {
        let (root, rel) = resolve_confined_path(roots, op.path())?;
        let _canon = verify_no_reparse_ancestors(&root, &rel)?;
        resolved.push((root, rel));
    }
    for check in &req.verify {
        if shell_command_targets_secret_path(&check.command) {
            return Err(err_tier("tier3_shell_blocked"));
        }
    }
    Ok((primary, resolved))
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
pub(super) fn snapshot_key(roots: &[PathBuf], root: &Path, rel: &str) -> String {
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

#[cfg(test)]
mod tests;
