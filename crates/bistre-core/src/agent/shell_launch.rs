//! Host `PATH` executable resolution outside untrusted workspaces, direct-argv launcher, and
//! Tier-3 shell-interpreter approval policy (`3D-P0-2`/`D1-02`, `D1-05`, `A-027`, `A-055`).

use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
use tokio::process::Command;

use crate::agent::shell_exec::{
    DirectShellInvocation, ToolPermission, is_script_shim_path, parse_direct_invocation_syntax,
    validate_bare_exe_name,
};
use crate::process_util::{
    ShellKind, is_windows_app_exec_alias, no_window_command, preferred_shell, shell_command,
};

fn normalize_dir(path: &Path) -> PathBuf {
    match std::fs::canonicalize(path) {
        Ok(c) => normalize_windows_verbatim(c),
        Err(_) => normalize_windows_verbatim(path.to_path_buf()),
    }
}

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

#[cfg(unix)]
fn is_unix_executable(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    meta.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
const fn is_unix_executable(_meta: &std::fs::Metadata) -> bool {
    true
}

fn is_runnable_regular_file(path: &Path, windows: bool) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (windows || is_unix_executable(&meta))
}

/// Resolves a bare executable name across `path_dirs` while strictly excluding `excluded_roots`
/// (workspace root + CWD), relative `PATH` entries, and Windows script shims (`.cmd`, `.bat`,
/// `.ps1`, etc.) (`3D-P0-2`).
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
        if windows {
            let lower_raw = exe_raw.to_ascii_lowercase();
            let has_pathext_suffix = Path::new(exe_raw)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("exe"))
                || pathext
                    .iter()
                    .any(|ext| lower_raw.ends_with(&ext.trim().to_ascii_lowercase()));
            let mut candidates = vec![dir.join(exe_raw)];
            if !has_pathext_suffix {
                for ext in pathext {
                    let clean_ext = ext.trim();
                    if clean_ext.starts_with('.') {
                        candidates.push(dir.join(format!("{exe_raw}{clean_ext}")));
                    }
                }
            }
            for cand in candidates {
                if !is_runnable_regular_file(&cand, true) {
                    continue;
                }
                if is_script_shim_path(&cand)
                    || path_is_inside_any(&cand, &excluded_norm, true)
                    || is_windows_app_exec_alias(&cand)
                {
                    return None;
                }
                return Some(cand);
            }
        } else {
            let cand = dir.join(exe_raw);
            if !is_runnable_regular_file(&cand, false) {
                continue;
            }
            if is_script_shim_path(&cand) || path_is_inside_any(&cand, &excluded_norm, false) {
                return None;
            }
            return Some(cand);
        }
    }
    None
}

/// Resolves `exe_raw` from the process `PATH`, excluding `workspace_root` and current working
/// directory (`3D-P0-2`, `A-027`).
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
#[must_use]
pub fn requires_shell_interpreter(raw_cmd: &str, workspace_root: Option<&Path>) -> bool {
    resolve_direct_shell_invocation(raw_cmd, workspace_root).is_none()
}

/// Unified hardened command builder for workspace `shell` calls (`A-027`, `3D-P0-2`):
/// executes allowlisted commands directly via `no_window_command(resolved_exe).args(&argv)`
/// without invoking `sh -c` or `cmd /C`; falls back to `shell_command` only for Tier-2/3 scripts.
/// Returns `(Command, Option<ShellKind>)` where `None` indicates direct binary execution.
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

/// Evaluates whether a tool call may execute without interactive user approval (`A-055`, `D1-05`).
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
pub fn should_auto_approve_tool(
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
    if tool_name == "ask_user" {
        return true;
    }
    let strict = trust_preset == TrustPreset::Strict;
    let prefix_allowlisted = allowlisted_prefix.is_some_and(|p| !p.trim().is_empty());
    let effective_prefix_allow =
        prefix_allowlisted && tool_name == "shell" && !shell_needs_interpreter && !strict;
    let effective_grant = (chat_granted || effective_prefix_allow) && !strict;
    match explicit_perm {
        Some(ToolPermission::Allow) if always_asks_tool => {
            effective_grant || trust_preset == TrustPreset::UnchainedSandbox
        }
        Some(ToolPermission::Allow) if shell_needs_interpreter => {
            trust_preset == TrustPreset::UnchainedSandbox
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
