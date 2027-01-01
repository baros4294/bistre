//! Live tool-approval state shared by every run and the
//! workspace-hook gate around tool calls.

#[cfg(feature = "desktop-host")]
#[path = "agent_approvals_hooks.rs"]
mod hooks_gate;

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex};

use bistre_protocol::{
    EngineEvent, ToolApprovalDecision, ToolApprovalResponse, ToolRiskTier, lock_or_recover,
};
use serde_json::Value;
use tokio::sync::oneshot;

use crate::providers::AtomicStopSignal;

#[cfg(feature = "desktop-host")]
pub(crate) use self::hooks_gate::{
    has_any_workspace_hooks, pre_tool_hook_verdict, resolve_hook_roots_for_call,
    run_post_tool_hooks,
};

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
    /// Keyed by `thread_id -> tool -> GrantKind` so lookups borrow `&str` with zero cloning.
    grants: HashMap<String, HashMap<String, HashSet<GrantKind>>>,
    grant_count: usize,
    /// Keyed by `run_id -> tool -> args_digest` so lookups borrow `&str` with zero cloning.
    denials: HashMap<String, HashMap<String, HashSet<blake3::Hash>>>,
    denial_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum GrantKind {
    ExactCall(blake3::Hash),
    Scoped(String),
    AnyArguments,
}

fn has_obfuscated_path_traversal(path: &str) -> bool {
    if path.contains('\\') {
        return true;
    }
    path.as_bytes().windows(3).any(|w| {
        matches!(
            w,
            [b'%', hi, lo]
                if matches!(
                    (hi.to_ascii_lowercase(), lo.to_ascii_lowercase()),
                    (b'2', b'e' | b'f') | (b'5', b'c')
                )
        )
    })
}

/// Extracts a safe thread-grant scope for `web_fetch` (normalized origin + first path segment)
/// or allowlisted direct-argv `shell` invocations verified outside the workspace (`3D-P0-2`).
fn grant_scope(
    tool: &str,
    args: &Value,
    #[cfg(feature = "desktop-host")] workspace_root: Option<&Path>,
    #[cfg(not(feature = "desktop-host"))] _workspace_root: Option<&Path>,
) -> Option<String> {
    match tool {
        "web_fetch" => {
            let raw = args.get("url").and_then(Value::as_str)?;
            let Ok(parsed) = bistre_protocol::url_parse::Url::parse(raw.trim()) else {
                return None;
            };
            if has_obfuscated_path_traversal(parsed.path()) {
                return None;
            }
            let host = parsed.host_str()?.to_ascii_lowercase();
            let port = parsed.port_or_known_default()?;
            let first_seg = parsed
                .path_segments()
                .and_then(|mut s| s.next())
                .unwrap_or("");
            Some(format!("{}://{host}:{port}/{first_seg}", parsed.scheme()))
        }
        #[cfg(feature = "desktop-host")]
        "shell" => {
            let cmd = args.get("command").and_then(Value::as_str)?;
            crate::agent::shell_exec::resolve_direct_shell_invocation(cmd, workspace_root)
                .map(|inv| inv.scope_key)
        }
        _ => None,
    }
}

impl ApprovalMemory {
    fn is_full(&self) -> bool {
        self.grant_count + self.denial_count >= MAX_APPROVAL_MEMORY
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
        let inserted = self
            .grants
            .entry(thread_id.to_owned())
            .or_default()
            .entry(tool.to_owned())
            .or_default()
            .insert(kind);
        if inserted {
            self.grant_count += 1;
        }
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
        let Some(kinds) = self.grants.get(thread_id).and_then(|tools| tools.get(tool)) else {
            return false;
        };
        if kinds.contains(&GrantKind::AnyArguments)
            || kinds.contains(&GrantKind::ExactCall(crate::approval::args_digest(args)))
        {
            return true;
        }
        grant_scope(tool, args, workspace_root)
            .is_some_and(|scope| kinds.contains(&GrantKind::Scoped(scope)))
    }

    /// Remembers a denial of this exact call for the rest of `run_id`.
    pub(crate) fn deny(&mut self, run_id: &str, tool: &str, args: &Value) {
        if self.is_full() {
            return;
        }
        let digest = crate::approval::args_digest(args);
        let inserted = self
            .denials
            .entry(run_id.to_owned())
            .or_default()
            .entry(tool.to_owned())
            .or_default()
            .insert(digest);
        if inserted {
            self.denial_count += 1;
        }
    }

    /// Whether this exact call was already denied in `run_id`.
    pub(crate) fn was_denied(&self, run_id: &str, tool: &str, args: &Value) -> bool {
        self.denials
            .get(run_id)
            .and_then(|tools| tools.get(tool))
            .is_some_and(|digests| digests.contains(&crate::approval::args_digest(args)))
    }

    /// Forgets the denials of a finished run.
    pub(crate) fn end_run(&mut self, run_id: &str) {
        if let Some(tools) = self.denials.remove(run_id) {
            let removed: usize = tools.values().map(HashSet::len).sum();
            self.denial_count = self.denial_count.saturating_sub(removed);
        }
    }

    /// Forgets every grant of a deleted chat.
    pub(crate) fn forget_thread(&mut self, thread_id: &str) {
        if let Some(tools) = self.grants.remove(thread_id) {
            let removed: usize = tools.values().map(HashSet::len).sum();
            self.grant_count = self.grant_count.saturating_sub(removed);
        }
    }

    /// Clears every remembered chat grant across all threads (on trust/policy/workspace change).
    pub(crate) fn clear_all_grants(&mut self) {
        self.grants.clear();
        self.grant_count = 0;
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
#[path = "agent_approvals_tests.rs"]
mod tests;
