//! Checkpoint-verified speculative edits: pre-edit BLAKE3 snapshots, confined multi-file apply,
//! explicit verification command execution, and automatic rollback with checkpoint pruning.

mod apply;
mod rollback;
mod session;
mod verify;

use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};
use std::time::Instant;

use bistre_protocol::{BistreResult, SpeculativeEditRequest, validate_speculative_request};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::WireFunctionDef;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::{err_invalid, err_not_found, err_tier};
use crate::tools::secret_paths::{
    is_forbidden_secret_path, normalize_rel_display, optional_str_field,
    shell_command_targets_secret_path, verify_no_reparse_ancestors,
};
use crate::tools::{ReadLedger, ToolExecutionOutput};

static SPECULATIVE_EDIT_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::dispatch::parse_tool_def(
        "speculative_edit",
        "Apply multi-file edits with pre-edit checkpoints, run explicit verify commands, and auto-rollback on failure.",
        r#"{"type":"object","properties":{"operations":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["edit","write","delete"]},"path":{"type":"string"},"target":{"type":"string"},"replacement":{"type":"string"},"replace_all":{"type":"boolean"},"content":{"type":"string"}},"required":["op","path"]}},"verify":{"type":"array","items":{"type":"object","properties":{"command":{"type":"string"},"label":{"type":"string"},"timeout_secs":{"type":"integer"}},"required":["command"]}}},"required":["operations","verify"]}"#,
    )
});

/// Canonical tool definition for the `speculative_edit` built-in tool.
pub(crate) fn speculative_edit_schema() -> WireFunctionDef {
    SPECULATIVE_EDIT_SCHEMA.clone()
}

fn optional_array_field<'a>(
    obj: &'a serde_json::Map<String, Value>,
    key: &str,
) -> Result<&'a [Value], ()> {
    match obj.get(key) {
        None => Ok(&[]),
        Some(Value::Array(arr)) => Ok(arr.as_slice()),
        Some(_) => Err(()),
    }
}

/// Returns `true` when any operation path or verification command targets a forbidden secret or
/// traversal path, or when the arguments fail typed deserialization (fail closed with `Tier3Blocked`).
#[must_use]
pub(crate) fn has_forbidden_speculative_args(args: &Value) -> bool {
    let Some(obj) = args.as_object() else {
        return true;
    };
    let Ok(ops) = optional_array_field(obj, "operations") else {
        return true;
    };
    for item in ops {
        let Some(entry) = item.as_object() else {
            return true;
        };
        match optional_str_field(entry, "path") {
            Ok(Some(path)) if is_forbidden_secret_path(path) => return true,
            Ok(_) => {}
            Err(()) => return true,
        }
    }
    let Ok(checks) = optional_array_field(obj, "verify") else {
        return true;
    };
    for item in checks {
        let Some(entry) = item.as_object() else {
            return true;
        };
        match optional_str_field(entry, "command") {
            Ok(Some(cmd)) if shell_command_targets_secret_path(cmd) => return true,
            Ok(_) => {}
            Err(()) => return true,
        }
    }
    false
}

/// Executes a checkpoint-verified speculative edit batch:
/// 1. Validates request, workspace confinement, and verification command safety.
/// 2. Snapshots each file into `workspace_checkpoints` before mutating disk.
/// 3. Runs each explicit verification command against the speculative workspace.
/// 4. Commits on pass, or automatically rolls back disk + prunes speculative checkpoints on error,
///    verification failure, or cancellation.
enum StageOutcome {
    ReadyToVerify {
        primary: PathBuf,
        session: session::SpeculativeEditSession,
    },
    RolledBack(ToolExecutionOutput),
}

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

fn resolve_confined_path(roots: &[PathBuf], raw: &str) -> BistreResult<(PathBuf, String)> {
    let (root, rel) = crate::agent_context::resolve_workspace_path(roots, raw)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    let clean = normalize_rel_display(rel);
    if clean.is_empty() {
        return Err(err_invalid("speculative_empty_path"));
    }
    if is_forbidden_secret_path(&clean) {
        return Err(err_tier("tier3_secret_path_blocked"));
    }
    Ok((root.to_path_buf(), clean))
}

#[cfg(test)]
mod tests;
