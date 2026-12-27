//! Workspace-hook gate around tool calls with off-worker storage and filesystem probes.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::{BistreResult, DiagnosticKey, EngineEvent};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use crate::events::emit;
use crate::hooks::HookEventKind;
use crate::providers::AtomicStopSignal;

/// Returns `true` when any configured workspace root has a `.bistre/hooks.json` file.
/// Offloads filesystem metadata probes off Tokio async workers and fails closed (`true`)
/// if the blocking task fails.
pub(crate) async fn has_any_workspace_hooks(roots: &[PathBuf]) -> bool {
    if roots.is_empty() {
        return false;
    }
    let owned_roots = roots.to_vec();
    match crate::off_worker::blocking(move || {
        Ok(owned_roots
            .iter()
            .any(|ws| std::fs::symlink_metadata(ws.join(".bistre").join("hooks.json")).is_ok()))
    })
    .await
    {
        Ok(found) => found,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "workspace hooks presence probe failed; failing closed"
            );
            true
        }
    }
}

/// Returns the ordered distinct workspace roots whose hooks apply to `(tool_name, args)`:
/// primary workspace root first, then the resolved target secondary root if distinct.
pub(crate) fn resolve_hook_roots_for_call(
    roots: &[PathBuf],
    tool_name: &str,
    args: &Value,
) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    if let Some(primary) = roots.first() {
        out.push(primary.clone());
    }
    if roots.len() <= 1 {
        return out;
    }
    let path_keys: &[&str] = match tool_name {
        "read" | "edit" | "write" | "fs_write" | "fs_multi_edit" | "fs_list" | "fs_delete" => {
            &["path"]
        }
        "grep" => &["subpath"],
        "fs_move" => &["from", "to"],
        _ => &[],
    };
    for key in path_keys {
        if let Some(raw) = args.get(*key).and_then(Value::as_str)
            && let Some((resolved_root, _)) =
                crate::agent_context::resolve_workspace_path(roots, raw)
            && !out.iter().any(|existing| existing == resolved_root)
        {
            out.push(resolved_root.to_path_buf());
        }
    }
    if tool_name == "speculative_edit"
        && let Some(ops) = args.get("operations").and_then(Value::as_array)
    {
        for raw in ops
            .iter()
            .filter_map(|op| op.get("path").and_then(Value::as_str))
        {
            if let Some((resolved_root, _)) =
                crate::agent_context::resolve_workspace_path(roots, raw)
                && !out.iter().any(|existing| existing == resolved_root)
            {
                out.push(resolved_root.to_path_buf());
            }
        }
    }
    out
}

/// The approved hooks digest for `ws`, or `None` when nothing is approved.
/// Offloads the SQLite `kv_meta` lookup off Tokio async worker threads.
async fn approved_hooks_digest(
    storage: &Arc<StorageHandle>,
    ws: &Path,
) -> BistreResult<Option<String>> {
    let key = crate::hooks::hooks_approval_key(ws);
    crate::off_worker::off_worker(storage, move |s| s.get_kv_meta(&key)).await
}

fn emit_hooks_approval_required(events_tx: &broadcast::Sender<EngineEvent>) {
    emit(
        events_tx,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::HooksApprovalRequired,
            detail_code: None,
        },
    );
}

/// Runs the pre-tool hooks for `tool` and returns why the call must not run, if it must not.
pub(crate) async fn pre_tool_hook_verdict(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<EngineEvent>,
    ws: &Path,
    tool: &str,
) -> Option<String> {
    let approved = match approved_hooks_digest(storage, ws).await {
        Ok(d) => d,
        Err(err) => {
            return Some(format!(
                "Workspace hooks could not be checked ({}); the call was not run.",
                err.key.as_key()
            ));
        }
    };
    match crate::hooks::run_lifecycle_hooks(
        ws,
        HookEventKind::PreToolUse,
        Some(tool),
        approved.as_deref(),
    )
    .await
    {
        Ok(crate::hooks::HookRun::None) => None,
        Ok(crate::hooks::HookRun::NotApproved) => {
            emit_hooks_approval_required(events_tx);
            Some(
                "Workspace hooks in .bistre/hooks.json are not approved yet, so this call was not run."
                    .to_owned(),
            )
        }
        Ok(crate::hooks::HookRun::Ran(results)) => results.iter().find(|r| !r.ok).map(|r| {
            let detail: String = r.output.chars().take(500).collect();
            format!(
                "Pre-tool hook `{}` failed (exit {}), so the call was not run.\n{detail}",
                r.command, r.exit_code
            )
        }),
        Err(err) => Some(format!(
            "Pre-tool hook could not run ({}), so the call was not run.",
            err.detail_code.as_deref().unwrap_or(err.key.as_key())
        )),
    }
}

/// Runs the approved post-tool hooks; failures are logged, never silently dropped.
pub(crate) async fn run_post_tool_hooks(
    storage: &Arc<StorageHandle>,
    ws: &Path,
    tool: &str,
    cancel_flag: &AtomicStopSignal,
) {
    let approved = match approved_hooks_digest(storage, ws).await {
        Ok(d) => d,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "post-tool hooks skipped: approval unreadable"
            );
            return;
        }
    };
    let outcome = tokio::select! {
        biased;
        () = crate::providers::until_cancelled(cancel_flag) => return,
        r = crate::hooks::run_lifecycle_hooks(ws, HookEventKind::PostToolUse, Some(tool), approved.as_deref()) => r,
    };
    match outcome {
        Ok(crate::hooks::HookRun::Ran(results)) => {
            for r in results.iter().filter(|r| !r.ok) {
                tracing::warn!(exit = r.exit_code, command = %r.command, "post-tool hook failed");
            }
        }
        Ok(crate::hooks::HookRun::None | crate::hooks::HookRun::NotApproved) => {}
        Err(err) => tracing::warn!(
            key = err.key.as_key(),
            detail = err.detail_code.as_deref().unwrap_or_default(),
            "post-tool hook could not run"
        ),
    }
}
