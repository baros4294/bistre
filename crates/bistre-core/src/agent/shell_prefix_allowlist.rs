//! Local workspace-scoped shell command-prefix allowlist persisted in SQLite `kv_meta`.

#[cfg(feature = "desktop-host")]
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

#[cfg(feature = "desktop-host")]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;

#[cfg(feature = "desktop-host")]
pub(crate) const SHELL_PREFIX_ALLOWLIST_META_KEY: &str = "agent.shell_prefix_allowlist";

#[cfg(feature = "desktop-host")]
const MAX_ALLOWLIST_WORKSPACES: usize = 64;
#[cfg(feature = "desktop-host")]
const MAX_PREFIXES_PER_WORKSPACE: usize = 128;
#[cfg(feature = "desktop-host")]
const MAX_PREFIX_CHARS: usize = 128;

#[cfg(feature = "desktop-host")]
fn canonical_display(path: &Path) -> String {
    crate::platform::path_policy::canonicalize_or_normalize(path)
        .to_string_lossy()
        .into_owned()
}

#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn normalize_workspace_key(path: &Path) -> String {
    let raw = canonical_display(path);
    let trimmed = raw.trim_end_matches(['/', '\\']);
    let base = if trimmed.is_empty() { &raw } else { trimmed };
    if cfg!(windows) {
        base.to_ascii_lowercase()
    } else {
        base.to_owned()
    }
}

#[cfg(feature = "desktop-host")]
fn sanitize_prefix(raw: &str) -> Option<String> {
    let t = raw.trim();
    (!t.is_empty() && t.len() <= MAX_PREFIX_CHARS && !t.chars().any(char::is_control))
        .then(|| t.to_owned())
}

/// Loads the workspace-scoped shell prefix allowlist from `kv_meta` (fail-closed on corrupt JSON).
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn load_shell_prefix_allowlist(
    storage: &StorageHandle,
) -> BTreeMap<String, Vec<String>> {
    let raw = match storage.get_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY) {
        Ok(Some(v)) if !v.trim().is_empty() => v,
        Ok(_) => return BTreeMap::new(),
        Err(err) => {
            tracing::warn!(%err, "failed to read shell prefix allowlist; failing closed");
            return BTreeMap::new();
        }
    };
    let Ok(parsed) = serde_json::from_str::<BTreeMap<String, Vec<String>>>(&raw) else {
        tracing::warn!("malformed shell prefix allowlist json; failing closed");
        return BTreeMap::new();
    };
    let mut out = BTreeMap::new();
    for (ws, prefixes) in parsed.into_iter().take(MAX_ALLOWLIST_WORKSPACES) {
        let ws_clean = ws.trim();
        if ws_clean.is_empty() {
            continue;
        }
        let mut clean: Vec<String> = prefixes
            .into_iter()
            .filter_map(|p| sanitize_prefix(&p))
            .take(MAX_PREFIXES_PER_WORKSPACE)
            .collect();
        clean.sort();
        clean.dedup();
        if !clean.is_empty() {
            out.insert(ws_clean.to_owned(), clean);
        }
    }
    out
}

/// Returns `true` when `scope_key` is saved in the local allowlist for `workspace_root`.
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn is_shell_prefix_allowlisted(
    storage: &StorageHandle,
    workspace_root: &Path,
    scope_key: &str,
) -> bool {
    let Some(target_prefix) = sanitize_prefix(scope_key) else {
        return false;
    };
    let target_ws = normalize_workspace_key(workspace_root);
    load_shell_prefix_allowlist(storage)
        .iter()
        .any(|(stored_ws, prefixes)| {
            normalize_workspace_key(Path::new(stored_ws)) == target_ws
                && prefixes.iter().any(|p| p == &target_prefix)
        })
}

/// Persists `scope_key` under `workspace_root` in `kv_meta["agent.shell_prefix_allowlist"]`.
#[cfg(feature = "desktop-host")]
pub(crate) fn save_shell_prefix_allowlist_entry(
    storage: &StorageHandle,
    workspace_root: &Path,
    scope_key: &str,
) -> BistreResult<bool> {
    let Some(clean_prefix) = sanitize_prefix(scope_key) else {
        return Ok(false);
    };
    let target_ws = normalize_workspace_key(workspace_root);
    let mut map = load_shell_prefix_allowlist(storage);
    let ws_key = match map
        .keys()
        .find(|k| normalize_workspace_key(Path::new(k)) == target_ws)
        .cloned()
    {
        Some(k) => k,
        None if map.len() >= MAX_ALLOWLIST_WORKSPACES => return Ok(false),
        None => canonical_display(workspace_root),
    };
    let entry = map.entry(ws_key).or_default();
    if entry.iter().any(|p| p == &clean_prefix) {
        return Ok(true);
    }
    if entry.len() >= MAX_PREFIXES_PER_WORKSPACE {
        return Ok(false);
    }
    entry.push(clean_prefix);
    entry.sort();
    entry.dedup();
    let encoded = serde_json::to_string(&map).map_err(|err| {
        BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("allowlist_encode: {err}"),
        )
    })?;
    storage.set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), encoded)?;
    Ok(true)
}

pub(crate) struct ShellApprovalContext {
    pub(crate) auto_approve: bool,
    pub(crate) eligible_allowlist_prefix: Option<String>,
}

#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, bistre_protocol::MapDeserialize)]
struct SpeculativeVerifyCheck {
    command: String,
}

#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, bistre_protocol::MapDeserialize)]
struct SpeculativeVerifyArgs {
    verify: Vec<SpeculativeVerifyCheck>,
}

#[cfg(feature = "desktop-host")]
fn speculative_verify_needs_interpreter(raw_args_json: &str, primary_ws: Option<&Path>) -> bool {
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

/// Persists a saved shell prefix allowlist entry off the Tokio worker via `task_spawn`.
pub(crate) async fn save_shell_prefix_allowlist_off_worker(
    #[cfg(feature = "desktop-host")] storage: &Arc<StorageHandle>,
    #[cfg(not(feature = "desktop-host"))] _storage: &Arc<StorageHandle>,
    #[cfg(feature = "desktop-host")] primary_ws: Option<&Path>,
    #[cfg(not(feature = "desktop-host"))] _primary_ws: Option<&Path>,
    #[cfg(feature = "desktop-host")] eligible_allowlist_prefix: Option<&str>,
    #[cfg(not(feature = "desktop-host"))] _eligible_allowlist_prefix: Option<&str>,
) {
    #[cfg(feature = "desktop-host")]
    if let (Some(ws), Some(prefix)) = (primary_ws, eligible_allowlist_prefix) {
        let storage = Arc::clone(storage);
        let ws = ws.to_path_buf();
        let prefix = prefix.to_owned();
        match crate::task_spawn::spawn_blocking_erased(move || {
            save_shell_prefix_allowlist_entry(&storage, &ws, &prefix)
        })
        .await
        {
            Ok(Ok(_)) => {}
            Ok(Err(err)) => tracing::warn!(%err, "save_shell_prefix_allowlist failed"),
            Err(err) => tracing::warn!(%err, "save_shell_prefix_allowlist blocking task failed"),
        }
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

#[cfg(all(test, feature = "desktop-host"))]
mod tests {
    use super::*;
    use crate::ToolPermission;
    use crate::agent::shell_launch::should_auto_approve_tool;
    use bistre_protocol::{ToolRiskTier, TrustPreset};

    #[test]
    fn allowlist_persists_per_workspace_and_fails_closed_on_corrupt_json() -> BistreResult<()> {
        let io = |e: std::io::Error| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string())
        };
        let dir = tempfile::tempdir().map_err(io)?;
        let storage = StorageHandle::open(dir.path().join("db.sqlite"))?;
        let (ws_a, ws_b) = (dir.path().join("ws_a"), dir.path().join("ws_b"));
        std::fs::create_dir_all(&ws_a).map_err(io)?;
        std::fs::create_dir_all(&ws_b).map_err(io)?;
        assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
        assert!(save_shell_prefix_allowlist_entry(
            &storage,
            &ws_a,
            "cargo test"
        )?);
        assert!(is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
        assert!(!is_shell_prefix_allowlisted(&storage, &ws_b, "cargo test"));
        assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo build"));
        storage.set_kv_meta(
            SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(),
            "{bad".to_owned(),
        )?;
        assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
        let t2 = ToolRiskTier::Tier2ExternalSideEffect;
        let p = Some("cargo test");
        assert!(should_auto_approve_tool(
            "shell",
            t2,
            TrustPreset::GuidedCraft,
            None,
            false,
            false,
            false,
            p
        ));
        assert!(!should_auto_approve_tool(
            "shell",
            t2,
            TrustPreset::Strict,
            Some(ToolPermission::Allow),
            false,
            true,
            false,
            p
        ));
        assert!(!should_auto_approve_tool(
            "shell",
            t2,
            TrustPreset::GuidedCraft,
            Some(ToolPermission::Off),
            false,
            false,
            false,
            p
        ));
        assert!(!should_auto_approve_tool(
            "shell",
            t2,
            TrustPreset::GuidedCraft,
            Some(ToolPermission::Allow),
            false,
            false,
            true,
            p
        ));
        assert!(!should_auto_approve_tool(
            "computer_use",
            t2,
            TrustPreset::UnchainedSandbox,
            Some(ToolPermission::Allow),
            false,
            true,
            false,
            p
        ));
        Ok(())
    }

    #[test]
    fn async_allowlist_resolve_and_record_run_off_tokio_worker() -> BistreResult<()> {
        use crate::off_worker::test_util::assert_runs_on_blocking_pool;
        let io = |e: std::io::Error| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string())
        };
        let dir = tempfile::tempdir().map_err(io)?;
        let storage = StorageHandle::open(dir.path().join("off_worker.sqlite"))?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws).map_err(io)?;
        let args_json = r#"{"command":"cargo test"}"#;
        assert_runs_on_blocking_pool(|| {
            save_shell_prefix_allowlist_off_worker(&storage, Some(&ws), Some("cargo test"))
        })
        .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))?;
        assert!(is_shell_prefix_allowlisted(&storage, &ws, "cargo test"));

        let ctx = assert_runs_on_blocking_pool(|| {
            resolve_shell_approval_context_off_worker(
                &storage,
                "shell",
                ToolRiskTier::Tier2ExternalSideEffect,
                args_json,
                Some(&ws),
                TrustPreset::GuidedCraft,
                None,
                false,
                false,
            )
        })
        .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))?;
        assert!(ctx.auto_approve);
        assert_eq!(ctx.eligible_allowlist_prefix.as_deref(), Some("cargo test"));
        Ok(())
    }

    #[test]
    fn shell_and_speculative_verify_typed_args_fail_closed_on_malformed_inputs() -> BistreResult<()>
    {
        use crate::agent::shell_launch::ShellToolArgs;
        let io = |e: std::io::Error| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string())
        };
        let dir = tempfile::tempdir().map_err(io)?;
        let storage = StorageHandle::open(dir.path().join("malformed_args.sqlite"))?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws).map_err(io)?;

        for bad in [
            "{}",
            r#"{"command":null}"#,
            r#"{"command":123}"#,
            r#"{"command":"echo hi","timeout_secs":"60"}"#,
            r#"{"command":"echo hi","background":"yes"}"#,
            r#"{"command":"echo hi","is_daemon":1}"#,
            r#"{"command":"echo hi","wait_ms":-1}"#,
            r#"{"command":"echo hi","label":42}"#,
        ] {
            assert!(
                ShellToolArgs::parse_json(bad).is_err(),
                "expected InvalidInput for malformed shell args: {bad}"
            );
            let ctx = resolve_shell_approval_context(
                &storage,
                "shell",
                ToolRiskTier::Tier2ExternalSideEffect,
                bad,
                Some(&ws),
                TrustPreset::GuidedCraft,
                Some(ToolPermission::Allow),
                false,
                false,
            );
            assert!(!ctx.auto_approve);
            assert!(ctx.eligible_allowlist_prefix.is_none());
        }

        for bad_verify in [
            "{}",
            r#"{"verify":[]}"#,
            r#"{"verify":[{}]}"#,
            r#"{"verify":[{"command":123}]}"#,
            r#"{"verify":[{"command":"   "}]}"#,
        ] {
            assert!(
                speculative_verify_needs_interpreter(bad_verify, Some(&ws)),
                "expected speculative_verify_needs_interpreter fail-closed for: {bad_verify}"
            );
        }
        Ok(())
    }
}

#[cfg(all(test, feature = "desktop-host"))]
#[path = "../tests/proptests/shell_prefix_allowlist_proptest.rs"]
mod proptests;
