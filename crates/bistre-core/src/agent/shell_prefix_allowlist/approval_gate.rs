//! Approval-gate resolution, speculative-verify interpreter gating, steering-feedback
//! formatting, and pending-approval wire registration.

use std::path::Path;
use std::sync::Arc;

#[cfg(feature = "desktop-host")]
use bistre_protocol::ThinDeserialize;
use bistre_storage::StorageHandle;

#[cfg(feature = "desktop-host")]
use super::is_shell_prefix_allowlisted;

pub(crate) struct ShellApprovalContext {
    pub(crate) auto_approve: bool,
    pub(crate) eligible_allowlist_prefix: Option<String>,
}

#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, ThinDeserialize)]
struct SpeculativeVerifyCheck {
    command: String,
}

#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, ThinDeserialize)]
struct SpeculativeVerifyArgs {
    verify: Vec<SpeculativeVerifyCheck>,
}

#[cfg(feature = "desktop-host")]
pub(super) fn speculative_verify_needs_interpreter(
    raw_args_json: &str,
    primary_ws: Option<&Path>,
) -> bool {
    let Ok(parsed) = serde_json::from_str::<SpeculativeVerifyArgs>(raw_args_json) else {
        return true;
    };
    if parsed.verify.is_empty() {
        return true;
    }
    parsed.verify.iter().any(|check| {
        let cmd = check.command.trim();
        cmd.is_empty()
            || crate::agent::shell_exec::resolve_direct_shell_invocation(cmd, primary_ws).is_none()
    })
}

/// Resolves direct-argv shell approval context (auto-approval decision and whether
/// "Always allow <prefix>" may be offered) for a single tool call.
#[cfg(feature = "desktop-host")]
#[expect(
    clippy::too_many_arguments,
    reason = "Internal approval-gate helper forwarding already-validated execute_tool_batch inputs."
)]
#[must_use]
pub(crate) fn resolve_shell_approval_context(
    storage: &StorageHandle,
    tool_name: &str,
    risk: bistre_protocol::ToolRiskTier,
    raw_args_json: &str,
    primary_ws: Option<&Path>,
    trust_preset: bistre_protocol::TrustPreset,
    explicit_perm: Option<crate::ToolPermission>,
    always_asks: bool,
    chat_granted: bool,
) -> ShellApprovalContext {
    let direct_shell = if tool_name == "shell"
        && let Ok(args) = crate::agent::shell_launch::ShellToolArgs::parse_json(raw_args_json)
    {
        crate::agent::shell_exec::resolve_direct_shell_invocation(&args.command, primary_ws)
    } else {
        None
    };
    let shell_needs_interpreter = match tool_name {
        "shell" => direct_shell.is_none(),
        "speculative_edit" => speculative_verify_needs_interpreter(raw_args_json, primary_ws),
        _ => false,
    };
    let allowlisted_prefix = direct_shell
        .as_ref()
        .zip(primary_ws)
        .filter(|(inv, ws)| is_shell_prefix_allowlisted(storage, ws, &inv.scope_key))
        .map(|(inv, _)| inv.scope_key.as_str());
    let auto_approve = crate::agent::shell_exec::should_auto_approve_tool(
        tool_name,
        risk,
        trust_preset,
        explicit_perm,
        always_asks,
        chat_granted,
        shell_needs_interpreter,
        allowlisted_prefix,
    );
    let eligible_allowlist_prefix = direct_shell
        .as_ref()
        .filter(|_| {
            primary_ws.is_some()
                && trust_preset != bistre_protocol::TrustPreset::Strict
                && explicit_perm != Some(crate::ToolPermission::Off)
        })
        .map(|inv| inv.scope_key.clone());
    ShellApprovalContext {
        auto_approve,
        eligible_allowlist_prefix,
    }
}

#[cfg(not(feature = "desktop-host"))]
#[expect(
    clippy::too_many_arguments,
    reason = "Internal approval-gate helper forwarding already-validated execute_tool_batch inputs."
)]
#[must_use]
pub(crate) fn resolve_shell_approval_context(
    _storage: &StorageHandle,
    tool_name: &str,
    risk: bistre_protocol::ToolRiskTier,
    _raw_args_json: &str,
    _primary_ws: Option<&Path>,
    trust_preset: bistre_protocol::TrustPreset,
    explicit_perm: Option<crate::ToolPermission>,
    always_asks: bool,
    chat_granted: bool,
) -> ShellApprovalContext {
    let auto_approve = crate::agent::shell_launch::should_auto_approve_tool(
        tool_name,
        risk,
        trust_preset,
        explicit_perm,
        always_asks,
        chat_granted,
        tool_name == "shell",
        None,
    );
    ShellApprovalContext {
        auto_approve,
        eligible_allowlist_prefix: None,
    }
}

/// Async authorization-path wrapper that offloads blocking SQLite (`kv_meta`) and
/// `fs::canonicalize` / executable resolution onto Tokio's blocking pool via `task_spawn`.
#[expect(
    clippy::too_many_arguments,
    reason = "Internal approval-gate helper forwarding already-validated execute_tool_batch inputs."
)]
pub(crate) async fn resolve_shell_approval_context_off_worker(
    storage: &Arc<StorageHandle>,
    tool_name: &str,
    risk: bistre_protocol::ToolRiskTier,
    raw_args_json: &str,
    primary_ws: Option<&Path>,
    trust_preset: bistre_protocol::TrustPreset,
    explicit_perm: Option<crate::ToolPermission>,
    always_asks: bool,
    chat_granted: bool,
) -> ShellApprovalContext {
    #[cfg(feature = "desktop-host")]
    if matches!(tool_name, "shell" | "speculative_edit") {
        let storage = Arc::clone(storage);
        let tool = tool_name.to_owned();
        let args = raw_args_json.to_owned();
        let ws = primary_ws.map(Path::to_path_buf);
        return match crate::task_spawn::spawn_blocking_erased(move || {
            resolve_shell_approval_context(
                &storage,
                &tool,
                risk,
                &args,
                ws.as_deref(),
                trust_preset,
                explicit_perm,
                always_asks,
                chat_granted,
            )
        })
        .await
        {
            Ok(ctx) => ctx,
            Err(err) => {
                tracing::warn!(
                    %err,
                    "resolve_shell_approval_context blocking task failed; failing closed"
                );
                ShellApprovalContext {
                    auto_approve: false,
                    eligible_allowlist_prefix: None,
                }
            }
        };
    }
    resolve_shell_approval_context(
        storage,
        tool_name,
        risk,
        raw_args_json,
        primary_ws,
        trust_preset,
        explicit_perm,
        always_asks,
        chat_granted,
    )
}

fn bounded_feedback(feedback: Option<&str>) -> Option<String> {
    feedback
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|fb| fb.chars().take(2000).collect())
}

/// Formats a tool rejection message, appending trimmed/bounded user steering feedback when allowed.
#[must_use]
pub(crate) fn format_rejection_with_feedback(
    base: &str,
    feedback: Option<&str>,
    allow_feedback: bool,
) -> String {
    if allow_feedback && let Some(fb) = bounded_feedback(feedback) {
        return format!("{base} User feedback: {fb}");
    }
    base.to_owned()
}

/// Appends a clearly delimited, bounded user steering note to an approved tool result.
#[must_use]
pub(crate) fn append_approval_feedback(output: String, feedback: Option<&str>) -> String {
    match bounded_feedback(feedback) {
        Some(fb) if output.is_empty() => format!("[User steering note]\n{fb}"),
        Some(fb) => format!("{output}\n\n[User steering note]\n{fb}"),
        None => output,
    }
}

/// Registers a pending interactive tool approval request and returns `(key, rx, event)` so both
/// parent `tool_batch` and subagent `tool_exec` share the exact same approval wire registration.
pub(crate) fn register_pending_approval(
    pending: &crate::agent_approvals::PendingApprovalMap,
    ids: (&str, &str, &str),
    call: (&str, &str, bistre_protocol::ToolRiskTier, Option<String>),
) -> (
    crate::agent_approvals::ApprovalKey,
    tokio::sync::oneshot::Receiver<bistre_protocol::ToolApprovalResponse>,
    bistre_protocol::EngineEvent,
) {
    let ((tid, rid, cid), (tool_name, raw_args, risk_tier, allowlist_prefix)) = (ids, call);
    let key = crate::agent_approvals::ApprovalKey {
        thread_id: tid.to_owned(),
        run_id: rid.to_owned(),
        call_id: cid.to_owned(),
    };
    let (tx, rx) = tokio::sync::oneshot::channel();
    let request = bistre_protocol::EngineEvent::ToolApprovalRequested {
        thread_id: tid.to_owned(),
        run_id: rid.to_owned(),
        call_id: cid.to_owned(),
        tool_name: tool_name.to_owned(),
        arguments_json: raw_args.to_owned(),
        risk_tier,
        allowlist_prefix,
    };
    bistre_protocol::lock_or_recover(pending, "pending_approvals").insert(
        key.clone(),
        crate::agent_approvals::PendingApproval {
            reply: tx,
            request: request.clone(),
        },
    );
    (key, rx, request)
}
