//! Host `PATH` executable resolution outside untrusted workspaces, direct-argv launcher, and
//! Tier-3 shell-interpreter approval policy (`3D-P0-2`/`D1-02`, `D1-05`).

#[cfg(feature = "desktop-host")]
use std::num::NonZeroU64;
#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;

#[cfg(feature = "desktop-host")]
use tokio::process::Command;

#[cfg(feature = "desktop-host")]
use crate::agent::shell_exec::{
    DirectShellInvocation, is_script_shim_path, parse_direct_invocation_syntax,
    validate_bare_exe_name,
};
use crate::agent_tools::ToolPermission;
#[cfg(feature = "desktop-host")]
use crate::platform::path_policy::canonicalize_or_normalize as normalize_dir;
#[cfg(feature = "desktop-host")]
use crate::process_util::{
    ShellKind, is_windows_app_exec_alias, no_window_command, preferred_shell, shell_command,
};
use crate::tool_spill::err_not_found;

#[cfg(feature = "desktop-host")]
fn path_is_inside_any(candidate: &Path, excluded_norm: &[PathBuf], windows: bool) -> bool {
    let norm = normalize_dir(candidate);
    excluded_norm.iter().any(|root| {
        if windows {
            let cand_l = norm.to_string_lossy().to_ascii_lowercase();
            let root_l = root.to_string_lossy().to_ascii_lowercase();
            cand_l == root_l
                || cand_l
                    .strip_prefix(&root_l)
                    .is_some_and(|rest| rest.starts_with('\\') || rest.starts_with('/'))
        } else {
            norm == *root || norm.starts_with(root)
        }
    })
}

#[cfg(all(feature = "desktop-host", unix))]
fn is_unix_executable(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    meta.permissions().mode() & 0o111 != 0
}

#[cfg(all(feature = "desktop-host", not(unix)))]
const fn is_unix_executable(_meta: &std::fs::Metadata) -> bool {
    true
}

#[cfg(feature = "desktop-host")]
fn is_runnable_regular_file(path: &Path, windows: bool) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (windows || is_unix_executable(&meta))
}

/// Resolves a bare executable name across `path_dirs` while strictly excluding `excluded_roots`
/// (workspace root + CWD), relative `PATH` entries, and Windows script shims (`.cmd`, `.bat`,
/// `.ps1`, etc.) (`3D-P0-2`).
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn resolve_exe_in_path_dirs(
    exe_raw: &str,
    path_dirs: &[PathBuf],
    pathext: &[String],
    excluded_roots: &[PathBuf],
    windows: bool,
) -> Option<PathBuf> {
    if !validate_bare_exe_name(exe_raw) {
        return None;
    }
    let excluded_norm: Vec<PathBuf> = excluded_roots.iter().map(|p| normalize_dir(p)).collect();
    for dir in path_dirs {
        if !dir.is_absolute() || path_is_inside_any(dir, &excluded_norm, windows) {
            continue;
        }
        let mut candidates = vec![dir.join(exe_raw)];
        if windows {
            let lower_raw = exe_raw.to_ascii_lowercase();
            let has_pathext_suffix = Path::new(exe_raw)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("exe"))
                || pathext
                    .iter()
                    .any(|ext| lower_raw.ends_with(&ext.trim().to_ascii_lowercase()));
            if !has_pathext_suffix {
                for ext in pathext {
                    let clean_ext = ext.trim();
                    if clean_ext.starts_with('.') {
                        candidates.push(dir.join(format!("{exe_raw}{clean_ext}")));
                    }
                }
            }
        }
        for cand in candidates {
            if !is_runnable_regular_file(&cand, windows) {
                continue;
            }
            if is_script_shim_path(&cand)
                || path_is_inside_any(&cand, &excluded_norm, windows)
                || (windows && is_windows_app_exec_alias(&cand))
            {
                return None;
            }
            return Some(cand);
        }
    }
    None
}

/// Resolves `exe_raw` from the process `PATH`, excluding `workspace_root` and current working
/// directory (`3D-P0-2`).
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn resolve_exe_outside_workspace(
    exe_raw: &str,
    workspace_root: Option<&Path>,
) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    let path_dirs: Vec<PathBuf> = std::env::split_paths(&path_var).collect();
    let pathext: Vec<String> = if cfg!(windows) {
        std::env::var("PATHEXT")
            .unwrap_or_else(|_| ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC".to_owned())
            .split(';')
            .map(str::to_owned)
            .collect()
    } else {
        Vec::new()
    };
    let mut excluded = Vec::new();
    if let Some(ws) = workspace_root {
        excluded.push(ws.to_path_buf());
    }
    if let Ok(cwd) = std::env::current_dir() {
        excluded.push(cwd);
    }
    resolve_exe_in_path_dirs(exe_raw, &path_dirs, &pathext, &excluded, cfg!(windows))
}

/// Resolves a direct-argv invocation verified safe against `workspace_root` and host `PATH`.
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn resolve_direct_shell_invocation(
    raw_cmd: &str,
    workspace_root: Option<&Path>,
) -> Option<DirectShellInvocation> {
    let parsed = parse_direct_invocation_syntax(raw_cmd, cfg!(windows))?;
    let resolved_exe = resolve_exe_outside_workspace(&parsed.exe_raw, workspace_root)?;
    Some(DirectShellInvocation {
        resolved_exe,
        scope_key: parsed.scope_key,
        argv: parsed.argv,
    })
}

/// Returns `true` when executing `raw_cmd` requires a shell interpreter (`sh -c`/`cmd /C`/PowerShell)
/// rather than a verified direct-argv native binary (`D1-05`).
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn requires_shell_interpreter(raw_cmd: &str, workspace_root: Option<&Path>) -> bool {
    resolve_direct_shell_invocation(raw_cmd, workspace_root).is_none()
}

/// Unified hardened command builder for workspace `shell` calls (`3D-P0-2`):
/// executes allowlisted commands directly via `no_window_command(resolved_exe).args(&argv)`
/// without invoking `sh -c` or `cmd /C`; falls back to `shell_command` only for Tier-2/3 scripts.
/// Returns `(Command, Option<ShellKind>)` where `None` indicates direct binary execution.
#[cfg(feature = "desktop-host")]
#[must_use]
pub fn build_shell_or_direct_command(
    raw_cmd: &str,
    workspace_root: &Path,
) -> (Command, Option<ShellKind>) {
    if let Some(direct) = resolve_direct_shell_invocation(raw_cmd, Some(workspace_root)) {
        let mut cmd = no_window_command(&direct.resolved_exe);
        cmd.args(&direct.argv)
            .current_dir(workspace_root)
            .env("PYTHONUNBUFFERED", "1");
        return (cmd, None);
    }
    let shell = preferred_shell();
    (shell_command(shell, raw_cmd, workspace_root), Some(shell))
}

/// Evaluates whether a tool call may execute without interactive user approval (`D1-05`).
///
/// Invariants:
/// - `computer_use` NEVER auto-approves.
/// - `TrustPreset::Strict` NEVER allows `chat_granted` or `ToolPermission::Allow` to bypass approval.
/// - `shell` commands requiring a shell interpreter (`sh -c`/`cmd /C`/PowerShell) require explicit
///   user approval even when `shell` permission is `Allow`, except under `UnchainedSandbox`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit orthogonal policy inputs keep approval evaluation pure and testable."
)]
#[must_use]
pub(crate) fn should_auto_approve_tool(
    tool_name: &str,
    risk: bistre_protocol::ToolRiskTier,
    trust_preset: bistre_protocol::TrustPreset,
    explicit_perm: Option<ToolPermission>,
    always_asks_tool: bool,
    chat_granted: bool,
    shell_needs_interpreter: bool,
    allowlisted_prefix: Option<&str>,
) -> bool {
    use bistre_protocol::{ToolRiskTier, TrustPreset};

    if tool_name == "computer_use" {
        return false;
    }
    if matches!(tool_name, "ask_user" | "exit_plan_mode") {
        return true;
    }
    let strict = trust_preset == TrustPreset::Strict;
    let prefix_allowlisted = allowlisted_prefix.is_some_and(|p| !p.trim().is_empty());
    let effective_prefix_allow =
        prefix_allowlisted && tool_name == "shell" && !shell_needs_interpreter && !strict;
    let effective_grant = (chat_granted || effective_prefix_allow) && !strict;
    match explicit_perm {
        Some(ToolPermission::Allow) if shell_needs_interpreter => {
            trust_preset == TrustPreset::UnchainedSandbox
        }
        Some(ToolPermission::Allow) if always_asks_tool => {
            effective_grant || trust_preset == TrustPreset::UnchainedSandbox
        }
        Some(ToolPermission::Allow) => !strict,
        Some(ToolPermission::Ask) => effective_grant,
        Some(ToolPermission::Off) => false,
        None => {
            effective_grant
                || (risk == ToolRiskTier::Tier0ReadOnly && !strict)
                || (matches!(
                    risk,
                    ToolRiskTier::Tier1ReversibleEdit | ToolRiskTier::Tier2ExternalSideEffect
                ) && trust_preset == TrustPreset::UnchainedSandbox)
        }
    }
}

/// Normalized launch mode parsed once at the shell boundary.
#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShellLaunchMode {
    /// Launches immediately in background mode with pre-supervisor persistence.
    ImmediateBackground { is_daemon: bool },
    /// Waits synchronously up to `wait_ms` before requesting supervisor promotion.
    SyncThenPromote { wait_ms: NonZeroU64 },
}

#[cfg(feature = "desktop-host")]
impl ShellLaunchMode {
    /// Normalizes raw shell tool flags into a valid launch mode.
    #[must_use]
    pub fn from_flags(
        background: Option<bool>,
        is_daemon: Option<bool>,
        wait_ms: Option<u64>,
    ) -> Self {
        let is_daemon = is_daemon.unwrap_or(false);
        if background.unwrap_or(false) || is_daemon {
            return Self::ImmediateBackground { is_daemon };
        }
        let raw_wait = wait_ms.unwrap_or(crate::bg_tasks::DEFAULT_SHELL_WAIT_MS);
        match NonZeroU64::new(raw_wait) {
            Some(wait_ms) => Self::SyncThenPromote { wait_ms },
            None => Self::ImmediateBackground { is_daemon: false },
        }
    }

    /// Returns `true` when the launched command is a long-lived daemon with no completion wakeup.
    #[must_use]
    pub const fn is_daemon(self) -> bool {
        match self {
            Self::ImmediateBackground { is_daemon } => is_daemon,
            Self::SyncThenPromote { .. } => false,
        }
    }

    /// Returns `true` when the command starts immediately in background mode.
    #[must_use]
    pub const fn is_immediate_background(self) -> bool {
        matches!(self, Self::ImmediateBackground { .. })
    }
}

/// Strongly typed arguments for the `shell` tool, parsed once at the boundary.
#[derive(Debug, Clone, serde::Deserialize)]
pub(crate) struct ShellToolArgs {
    pub(crate) command: String,
    #[serde(default)]
    pub(crate) timeout_secs: Option<u64>,
    #[cfg(feature = "desktop-host")]
    #[serde(default)]
    pub(crate) background: Option<bool>,
    #[cfg(feature = "desktop-host")]
    #[serde(default)]
    pub(crate) is_daemon: Option<bool>,
    #[cfg(feature = "desktop-host")]
    #[serde(default)]
    pub(crate) wait_ms: Option<u64>,
    #[cfg(feature = "desktop-host")]
    #[serde(default)]
    pub(crate) label: Option<String>,
}

impl ShellToolArgs {
    /// Parses `raw_json` into typed shell tool arguments, failing closed on malformed input.
    pub(crate) fn parse_json(raw_json: &str) -> bistre_protocol::BistreResult<Self> {
        serde_json::from_str(raw_json).map_err(|_| {
            bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::InvalidInput)
        })
    }

    /// Resolves the managed background-capable launch mode, or `None` for legacy timeout-only runs.
    #[cfg(feature = "desktop-host")]
    #[must_use]
    pub(crate) fn launch_mode(&self) -> Option<ShellLaunchMode> {
        let managed = self.background.unwrap_or(false)
            || self.is_daemon.unwrap_or(false)
            || self.wait_ms.is_some()
            || self.timeout_secs.is_none();
        managed.then(|| ShellLaunchMode::from_flags(self.background, self.is_daemon, self.wait_ms))
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context for Android Termux shell execution."
)]
pub(super) async fn dispatch_android_shell(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    services: &crate::engine_runs::StreamServices,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    thread_id: &str,
    run_id: &str,
    args: &ShellToolArgs,
    verified: bistre_protocol::VerifiedCapability<'_>,
) -> bistre_protocol::BistreResult<crate::ToolExecutionOutput> {
    let termux_enabled =
        crate::off_worker::off_worker(storage, |s| Ok(s.load_settings()?.termux_bridge_enabled))
            .await?;
    if !termux_enabled {
        return Err(crate::tool_spill::err_tier("termux_bridge_disabled"));
    }
    let ws = verified
        .claims()
        .workspace_roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    let timeout_secs = args.timeout_secs.unwrap_or(60);
    services
        .host_actions
        .execute_termux_shell(
            events_tx,
            helper.cancel_flag,
            thread_id,
            run_id,
            &args.command,
            Some(ws),
            timeout_secs,
        )
        .await
}

#[cfg(feature = "desktop-host")]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context for shell dispatch with progress and backgrounding."
)]
pub(super) async fn dispatch_shell_tool(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    services: &crate::engine_runs::StreamServices,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    thread_id: &str,
    run_id: &str,
    call: &crate::replay_policy::StoredToolCall,
    risk: bistre_protocol::ToolRiskTier,
    verified: bistre_protocol::VerifiedCapability<'_>,
) -> bistre_protocol::BistreResult<crate::ToolExecutionOutput> {
    let shell_args = ShellToolArgs::parse_json(&call.arguments_json)?;
    if !cfg!(target_os = "android")
        && let Some(mode) = shell_args.launch_mode()
    {
        let ws = verified
            .claims()
            .workspace_roots
            .first()
            .ok_or_else(|| err_not_found("no_workspace"))?;
        return services
            .bg_tasks
            .run_or_background_shell(
                ws,
                thread_id,
                run_id,
                &shell_args.command,
                shell_args.label.as_deref(),
                mode,
                helper.cancel_flag,
            )
            .await;
    }
    if cfg!(target_os = "android") {
        return dispatch_android_shell(
            storage,
            services,
            helper,
            events_tx,
            thread_id,
            run_id,
            &shell_args,
            verified,
        )
        .await;
    }
    let ws = verified
        .claims()
        .workspace_roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    let timeout_secs = shell_args.timeout_secs.unwrap_or(60);
    let (tx, rx) = tokio::sync::mpsc::channel(crate::shell_progress::SHELL_PROGRESS_QUEUE);
    let target = crate::shell_progress::ShellProgressTarget {
        events_tx,
        thread_id,
        run_id,
        call_id: &call.call_id,
        arguments_json: &call.arguments_json,
        summary: crate::tool_batch::format_tool_summary(&call.name, &shell_args.command),
        risk,
    };
    let (cancel, _cancel_guard) =
        crate::mcp::mcp_cancel::CancellationToken::from_cancel_flag(helper.cancel_flag);
    let (out, ()) = tokio::join!(
        crate::shell_progress::tool_shell_with_progress_and_env(
            ws,
            &shell_args.command,
            timeout_secs,
            Some(tx),
            &[],
            Some(&cancel),
        ),
        crate::shell_progress::forward_shell_progress(rx, target),
    );
    out
}

#[cfg(not(feature = "desktop-host"))]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context matching desktop dispatch_shell_tool signature."
)]
pub(super) async fn dispatch_shell_tool(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    services: &crate::engine_runs::StreamServices,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    thread_id: &str,
    run_id: &str,
    call: &crate::replay_policy::StoredToolCall,
    _risk: bistre_protocol::ToolRiskTier,
    verified: bistre_protocol::VerifiedCapability<'_>,
) -> bistre_protocol::BistreResult<crate::ToolExecutionOutput> {
    if cfg!(target_os = "android") {
        let shell_args = ShellToolArgs::parse_json(&call.arguments_json)?;
        return dispatch_android_shell(
            storage,
            services,
            helper,
            events_tx,
            thread_id,
            run_id,
            &shell_args,
            verified,
        )
        .await;
    }
    Err(crate::tool_spill::err_invalid("desktop_host_required"))
}
