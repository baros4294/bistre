//! Live tool-approval state shared by every run and the
//! workspace-hook gate around tool calls.

use crate::providers::AtomicStopSignal;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use bistre_protocol::{
    BistreResult, DiagnosticKey, EngineEvent, ToolApprovalDecision, ToolApprovalResponse,
    ToolRiskTier, lock_or_recover,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::{broadcast, oneshot};

use crate::events::emit;
use crate::hooks::HookEventKind;

/// Pending live tool-approval waiters. Keyed by thread, run, and call id: the same provider
/// call id appears in many runs (an empty id becomes `call_0` everywhere).
pub(crate) type PendingApprovalMap = Arc<Mutex<HashMap<ApprovalKey, PendingApproval>>>;

/// One paused tool call: where the decision goes, and the `ToolApprovalRequested` event that
/// asked for it, so an app that missed the event (lagged events, a reopened window) can show
/// it again.
#[derive(Debug)]
pub(crate) struct PendingApproval {
    pub(crate) reply: oneshot::Sender<ToolApprovalResponse>,
    pub(crate) request: EngineEvent,
}

/// Returns `true` when `key` affects trust preset, tool permissions, workspace roots, or MCP
/// configuration so cached permits and chat grants must be invalidated.
pub(crate) fn is_policy_meta_key(key: &str) -> bool {
    matches!(
        key,
        "agent.workspace_root"
            | "agent.workspace_folders"
            | "agent.web_search"
            | "agent.tool_permissions"
            | "agent.shell_prefix_allowlist"
            | "agent.mcp_servers"
            | "settings.ui_prefs"
    ) || key.starts_with("assistant.tools:")
}

/// Invalidates both active permits and remembered chat grants when policy or workspace roots
/// change.
pub(crate) fn invalidate_all_approvals(
    broker: &crate::approval::ToolApprovalBroker,
    approvals: &ThreadAutoApprovals,
) {
    broker.invalidate();
    lock_or_recover(approvals, "approval_memory").clear_all_grants();
}

/// Invalidates permits and chat grants when `key` mutates workspace or tool policy.
pub(crate) fn invalidate_approvals(
    broker: &crate::approval::ToolApprovalBroker,
    approvals: &ThreadAutoApprovals,
    key: &str,
) {
    if is_policy_meta_key(key) {
        invalidate_all_approvals(broker, approvals);
    }
}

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

/// The approval requests still waiting for the user, oldest run first.
pub(crate) fn pending_approval_requests(pending: &PendingApprovalMap) -> Vec<EngineEvent> {
    let map = lock_or_recover(pending, "pending_approvals");
    let mut waiting: Vec<(&ApprovalKey, &EngineEvent)> =
        map.iter().map(|(key, p)| (key, &p.request)).collect();
    bistre_protocol::sort_by_thin(&mut waiting, &mut |a, b| {
        (&a.0.run_id, &a.0.call_id).cmp(&(&b.0.run_id, &b.0.call_id))
    });
    waiting.into_iter().map(|(_, ev)| ev.clone()).collect()
}
/// Chat grants and per-run denials remembered across tool calls.
pub(crate) type ThreadAutoApprovals = Arc<Mutex<ApprovalMemory>>;

/// Most chat grants plus run denials remembered at once; beyond this, calls simply ask again.
pub(crate) const MAX_APPROVAL_MEMORY: usize = 1024;

/// What "Approve for this chat" and "Deny" leave behind.
///
/// A chat grant covers the exact call (tool + canonical arguments) for the whole chat; only a
/// Tier-0 read tool is granted for any arguments. A denial covers the exact call for the rest
/// of its run, so the model cannot ask the same thing again and again.
#[derive(Debug, Default)]
pub(crate) struct ApprovalMemory {
    grants: HashSet<ChatGrant>,
    denials: HashSet<RunDenial>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum GrantKind {
    ExactCall(String),
    Scoped(String),
    AnyArguments,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct ChatGrant {
    thread_id: String,
    tool: String,
    kind: GrantKind,
}

/// Extracts a safe thread-grant scope for `web_fetch` (normalized origin + first path segment)
/// or allowlisted direct-argv `shell` invocations verified outside the workspace (`3D-P0-2`).
fn grant_scope(tool: &str, args: &Value, workspace_root: Option<&Path>) -> Option<String> {
    match tool {
        "web_fetch" => {
            let raw = args.get("url").and_then(Value::as_str)?;
            let Ok(parsed) = crate::url_parse::Url::parse(raw.trim()) else {
                return None;
            };
            let host = parsed.host_str()?.to_ascii_lowercase();
            let port = parsed.port_or_known_default()?;
            let first_seg = parsed
                .path_segments()
                .and_then(|mut s| s.next())
                .unwrap_or("");
            Some(format!("{}://{host}:{port}/{first_seg}", parsed.scheme()))
        }
        "shell" => {
            let cmd = args.get("command").and_then(Value::as_str)?;
            crate::agent::shell_exec::resolve_direct_shell_invocation(cmd, workspace_root)
                .map(|inv| inv.scope_key)
        }
        _ => None,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct RunDenial(String, String, String);

impl RunDenial {
    fn new(run_id: &str, tool: &str, args: &Value) -> Self {
        Self(
            run_id.to_owned(),
            tool.to_owned(),
            crate::approval::args_digest(args),
        )
    }
}

impl ApprovalMemory {
    fn is_full(&self) -> bool {
        self.grants.len() + self.denials.len() >= MAX_APPROVAL_MEMORY
    }

    /// Remembers "Approve for this chat". Returns `false` when memory is full (the call is
    /// still approved once; the next identical call asks again).
    pub(crate) fn grant(
        &mut self,
        thread_id: &str,
        tool: &str,
        args: &Value,
        risk: ToolRiskTier,
        workspace_root: Option<&Path>,
    ) -> bool {
        if self.is_full() {
            return false;
        }
        let kind = if let Some(scope) = grant_scope(tool, args, workspace_root) {
            GrantKind::Scoped(scope)
        } else if risk == ToolRiskTier::Tier0ReadOnly {
            GrantKind::AnyArguments
        } else {
            GrantKind::ExactCall(crate::approval::args_digest(args))
        };
        self.grants.insert(ChatGrant {
            thread_id: thread_id.to_owned(),
            tool: tool.to_owned(),
            kind,
        });
        true
    }

    /// Whether a chat grant covers this exact or scoped call.
    pub(crate) fn is_granted(
        &self,
        thread_id: &str,
        tool: &str,
        args: &Value,
        workspace_root: Option<&Path>,
    ) -> bool {
        let has = |kind| {
            self.grants.contains(&ChatGrant {
                thread_id: thread_id.to_owned(),
                tool: tool.to_owned(),
                kind,
            })
        };
        grant_scope(tool, args, workspace_root).is_some_and(|s| has(GrantKind::Scoped(s)))
            || has(GrantKind::AnyArguments)
            || has(GrantKind::ExactCall(crate::approval::args_digest(args)))
    }

    /// Remembers a denial of this exact call for the rest of `run_id`.
    pub(crate) fn deny(&mut self, run_id: &str, tool: &str, args: &Value) {
        if !self.is_full() {
            self.denials.insert(RunDenial::new(run_id, tool, args));
        }
    }

    /// Whether this exact call was already denied in `run_id`.
    pub(crate) fn was_denied(&self, run_id: &str, tool: &str, args: &Value) -> bool {
        self.denials.contains(&RunDenial::new(run_id, tool, args))
    }

    /// Forgets the denials of a finished run.
    pub(crate) fn end_run(&mut self, run_id: &str) {
        self.denials.retain(|d| d.0 != run_id);
    }

    /// Forgets every grant of a deleted chat.
    pub(crate) fn forget_thread(&mut self, thread_id: &str) {
        self.grants.retain(|g| g.thread_id != thread_id);
    }

    /// Clears every remembered chat grant across all threads (on trust/policy/workspace change).
    pub(crate) fn clear_all_grants(&mut self) {
        self.grants.clear();
    }
}

/// Waits for the user's decision with no time limit and without polling: the
/// run's `wake` is notified on cancel, so only cancel or a dropped responder ends the wait.
/// A dropped responder means nobody can answer: deny. Returns `(decision, cancelled)`.
pub(crate) async fn wait_for_decision(
    mut rx: oneshot::Receiver<ToolApprovalResponse>,
    cancel_flag: &AtomicStopSignal,
    wake: &tokio::sync::Notify,
) -> (ToolApprovalResponse, bool) {
    loop {
        if cancel_flag.is_stopped() {
            return (ToolApprovalResponse::from(ToolApprovalDecision::Deny), true);
        }
        tokio::select! {
            biased;
            res = &mut rx => {
                return match res {
                    Ok(d) => (d, false),
                    Err(_) => (ToolApprovalResponse::from(ToolApprovalDecision::Deny), false),
                };
            }
            // "Retry now" also wakes the run; the loop re-checks the cancel flag.
            () = wake.notified() => {}
        }
    }
}

/// The approved hooks digest for `ws`, or `None` when nothing is approved.
fn approved_hooks_digest(storage: &StorageHandle, ws: &Path) -> BistreResult<Option<String>> {
    storage.get_kv_meta(&crate::hooks::hooks_approval_key(ws))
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
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    ws: &Path,
    tool: &str,
) -> Option<String> {
    let approved = match approved_hooks_digest(storage, ws) {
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
    storage: &StorageHandle,
    ws: &Path,
    tool: &str,
    cancel_flag: &AtomicStopSignal,
) {
    let approved = match approved_hooks_digest(storage, ws) {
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

/// Identifies one paused tool call.
#[expect(
    clippy::struct_field_names,
    reason = "Explicit thread/run/call identifiers prevent parameter-order mixups."
)]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct ApprovalKey {
    pub thread_id: String,
    pub run_id: String,
    pub call_id: String,
}

/// Delivers a user approval response to a paused tool call waiter. Returns `true` if a waiter existed.
pub(crate) fn deliver_tool_approval(
    pending: &PendingApprovalMap,
    key: &ApprovalKey,
    response: ToolApprovalResponse,
) -> bool {
    lock_or_recover(pending, "pending_approvals")
        .remove(key)
        .is_some_and(|p| p.reply.send(response).is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn grant_scope_blocks_interpreters_metachars_and_mutating_subcommands() {
        for (cmd, expected) in [
            ("cargo test -p bistre-core", "cargo test"),
            ("git status", "git status"),
            ("git branch -a", "git branch"),
            ("git tag -l v1.0.0", "git tag"),
        ] {
            assert_eq!(
                grant_scope("shell", &json!({"command": cmd}), None),
                Some(expected.to_owned())
            );
        }
        for cmd in [
            "python -c 'print(1)'",
            "powershell -c whoami",
            "git push origin main",
            "cargo publish",
            "cargo test && rm -rf /",
            "cargo --version",
            "./git status",
            "git diff --output=/tmp/pwn",
            "cargo test --config net.offline=true",
            "git branch -D test-branch",
            "git branch -d test-branch",
            "git branch -f main HEAD",
            "git branch -m main other",
            "git branch new-branch",
            "git branch --delete test-branch",
            "git branch --set-upstream-to=origin/main",
            "git tag -d v0.0.1-test",
            "git tag -f v0.0.1-test",
            "git tag -a v0.0.2",
            "git tag new-tag",
        ] {
            assert_eq!(grant_scope("shell", &json!({"command": cmd}), None), None);
        }
    }

    #[test]
    fn grant_scope_web_fetch_pins_origin_and_first_path_segment() {
        assert_eq!(
            grant_scope(
                "web_fetch",
                &json!({"url": "https://docs.rs/tokio/latest/tokio/"}),
                None
            ),
            Some("https://docs.rs:443/tokio".to_owned())
        );
        assert_ne!(
            grant_scope("web_fetch", &json!({"url": "http://example.com/a"}), None),
            grant_scope("web_fetch", &json!({"url": "https://example.com/a"}), None)
        );
        assert_ne!(
            grant_scope(
                "web_fetch",
                &json!({"url": "https://example.com/a/1"}),
                None
            ),
            grant_scope(
                "web_fetch",
                &json!({"url": "https://example.com/b/1"}),
                None
            )
        );
    }

    #[test]
    fn approval_memory_end_run_and_forget_thread_isolate_targets() {
        let mut memory = ApprovalMemory::default();
        let args = json!({"command": "git status"});

        memory.deny("run-1", "shell", &args);
        memory.deny("run-2", "shell", &args);
        memory.end_run("run-1");
        assert!(!memory.was_denied("run-1", "shell", &args));
        assert!(memory.was_denied("run-2", "shell", &args));

        assert!(memory.grant(
            "thread-1",
            "shell",
            &args,
            ToolRiskTier::Tier0ReadOnly,
            None
        ));
        assert!(memory.grant(
            "thread-2",
            "shell",
            &args,
            ToolRiskTier::Tier0ReadOnly,
            None
        ));
        memory.forget_thread("thread-1");
        assert!(!memory.is_granted("thread-1", "shell", &args, None));
        assert!(memory.is_granted("thread-2", "shell", &args, None));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn has_any_workspace_hooks_offloads_probe_off_async_worker()
    -> Result<(), Box<dyn std::error::Error>> {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        let dir = tempfile::tempdir()?;
        let roots = vec![dir.path().to_path_buf()];

        let done = Arc::new(AtomicBool::new(false));
        let ticks = Arc::new(AtomicUsize::new(0));
        let done_c = Arc::clone(&done);
        let ticks_c = Arc::clone(&ticks);
        let ticker = tokio::spawn(async move {
            while !done_c.load(Ordering::Relaxed) {
                tokio::task::yield_now().await;
                ticks_c.fetch_add(1, Ordering::Relaxed);
            }
        });

        let before = has_any_workspace_hooks(&roots).await;
        std::fs::create_dir_all(dir.path().join(".bistre"))?;
        bistre_protocol::atomic_write_bytes(&dir.path().join(".bistre").join("hooks.json"), b"[]")?;
        let after = has_any_workspace_hooks(&roots).await;

        done.store(true, Ordering::Relaxed);
        ticker.await?;

        assert!(!before);
        assert!(after);
        assert!(ticks.load(Ordering::Relaxed) >= 1);
        Ok(())
    }
}
