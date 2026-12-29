//! CWD-safe shell chat-grant scoping, direct-argv binary launcher, and Tier-3 shell-interpreter
//! gating (`3D-P0-2`/`D1-02`, `D1-05`).

mod build_and_vcs;
mod validators;

use std::path::{Path, PathBuf};

#[cfg(feature = "desktop-host")]
pub use crate::agent::shell_launch::build_shell_or_direct_command;
pub use crate::agent::shell_launch::{
    requires_shell_interpreter, resolve_direct_shell_invocation, resolve_exe_in_path_dirs,
    resolve_exe_outside_workspace,
};
pub use crate::agent_tools::ToolPermission;
use crate::tools::secret_paths::{is_forbidden_secret_path, token_path_candidates};

/// Evaluates whether a tool call may execute without interactive user approval (`D1-05`).
#[expect(
    clippy::too_many_arguments,
    reason = "Public re-export preserving the explicit orthogonal policy input signature."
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
    crate::agent::shell_launch::should_auto_approve_tool(
        tool_name,
        risk,
        trust_preset,
        explicit_perm,
        always_asks_tool,
        chat_granted,
        shell_needs_interpreter,
        allowlisted_prefix,
    )
}

const SCRIPT_SHIM_EXTENSIONS: &[&str] = &[
    "bat", "cmd", "ps1", "psm1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "com", "hta", "msc",
];

const SCOPED_TOOL_EXES: &[&str] = &[
    "cargo", "rustc", "rustup", "flutter", "dart", "git", "just", "npm", "pnpm", "yarn", "pytest",
    "go", "dotnet", "gradle", "gradlew", "make", "cmake", "rg", "fd",
];

/// Parsed, allowlisted direct-argv invocation (syntax-validated before binary resolution).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedDirectCommand {
    pub exe_raw: String,
    pub exe_stem: String,
    pub scope_key: String,
    pub argv: Vec<String>,
}

/// Fully resolved direct-argv invocation whose executable lies outside CWD and the workspace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirectShellInvocation {
    pub resolved_exe: PathBuf,
    pub scope_key: String,
    pub argv: Vec<String>,
}

/// Validates that `exe_raw` is a bare executable token with no directory separators, drive
/// specifiers, leading dot, or traversal (`3D-P0-2`). Internal dots (`git.exe`, `cargo.exe`,
/// `python3.12`, `gcc-13.2`) are permitted.
#[must_use]
pub fn validate_bare_exe_name(exe_raw: &str) -> bool {
    !exe_raw.is_empty()
        && !exe_raw.starts_with('.')
        && !exe_raw.ends_with('.')
        && !exe_raw.contains("..")
        && !exe_raw.contains(['/', '\\', ':', '\0'])
        && !exe_raw.chars().any(|c| c.is_control() || c.is_whitespace())
        && !is_script_shim_path(Path::new(exe_raw))
}

/// Returns `true` when `path` ends with a Windows script/shim extension that executes through a
/// script host or `cmd.exe` (`3D-P0-2`).
#[must_use]
pub fn is_script_shim_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| {
            SCRIPT_SHIM_EXTENSIONS
                .iter()
                .any(|blocked| blocked.eq_ignore_ascii_case(ext))
        })
}

/// Returns `true` when `raw_cmd` contains shell metacharacters forbidden in scoped grants.
/// Backslashes (`\`) are allowed in Windows `argv` because approved direct binaries run without a
/// shell interpreter (`3D-P0-2`).
#[must_use]
pub fn has_disallowed_shell_chars(raw_cmd: &str, windows: bool) -> bool {
    raw_cmd.contains([
        '^', '(', ')', '{', '}', '*', '?', '[', ']', '~', '#', '!', ';', '|', '&', '$', '`', '<',
        '>', '\r', '\n', '\0', '%', '\'', '"',
    ]) || (!windows && raw_cmd.contains('\\'))
}

fn normalize_exe_stem(exe_raw: &str) -> String {
    let lower = exe_raw.to_ascii_lowercase();
    lower.strip_suffix(".exe").unwrap_or(&lower).to_owned()
}

pub(super) fn has_word(list: &str, word: &str) -> bool {
    list.split_ascii_whitespace().any(|w| w == word)
}

pub(super) fn has_blocked_flag(
    argv: &[&str],
    long_flags: &str,
    short_flags: &str,
    abbrev_allowed: Option<&[&str]>,
) -> bool {
    argv.iter().any(|a| {
        let name = a.split('=').next().unwrap_or(a);
        has_word(long_flags, name)
            || abbrev_allowed.is_some_and(|allowed| {
                name.starts_with("--")
                    && name.len() > 2
                    && !allowed.contains(&name)
                    && long_flags
                        .split_ascii_whitespace()
                        .any(|b| b.starts_with(name))
            })
            || a.strip_prefix('-')
                .filter(|r| !r.is_empty() && !r.starts_with('-'))
                .is_some_and(|r| r.chars().any(|c| short_flags.contains(c)))
    })
}

fn is_safe_colon_segment(seg: &str) -> bool {
    !seg.is_empty() && !seg.contains([':', '/', '\\', '.']) && !is_forbidden_secret_path(seg)
}

fn is_unsafe_path_prefix(path: &str) -> bool {
    path.is_empty() || path.starts_with('~') || is_forbidden_secret_path(path)
}

pub(super) fn is_unsafe_path_token(exe: &str, raw: &str) -> bool {
    let cand = raw.trim();
    if cand.is_empty() {
        return false;
    }
    if cand.starts_with(['~', '@']) {
        return true;
    }
    match exe {
        "go" if cand == "..." => return false,
        "go" if cand.ends_with("/...") => {
            return is_unsafe_path_prefix(cand.strip_suffix("/...").unwrap_or(""));
        }
        "cargo" if cand.contains("::") => return !cand.split("::").all(is_safe_colon_segment),
        "pytest" if cand.contains("::") => {
            let (path, tail) = cand.split_once("::").unwrap_or(("", ""));
            return is_unsafe_path_prefix(path) || !tail.split("::").all(is_safe_colon_segment);
        }
        "gradle" | "gradlew" => {
            if let Some(rest) = cand.strip_prefix(':') {
                return !rest.split(':').all(is_safe_colon_segment);
            }
        }
        _ => {}
    }
    is_forbidden_secret_path(cand)
}

fn has_unsafe_arg(exe: &str, argv: &[&str]) -> bool {
    argv.iter().filter(|a| **a != "--").any(|arg| {
        if let Some((_, val)) = arg.strip_prefix('-').and_then(|r| r.split_once('=')) {
            return is_unsafe_path_token(exe, val);
        }
        token_path_candidates(arg).any(|cand| is_unsafe_path_token(exe, cand))
    })
}

fn validate_safe_subcommand_and_flags(exe: &str, argv: &[&str]) -> Option<String> {
    if argv.is_empty() || has_unsafe_arg(exe, argv) {
        return None;
    }
    match exe {
        "rg" => validators::validate_rg_args(argv),
        "fd" => validators::validate_fd_args(argv),
        "cmake" | "rustc" => validators::validate_version_only_tool(exe, argv),
        "flutter" | "dart" => validators::validate_dart_flutter_args(exe, argv),
        "go" => validators::validate_go_args(argv),
        "npm" | "pnpm" | "yarn" => validators::validate_js_pkg_manager_args(exe, argv),
        "pytest" => validators::validate_pytest_args(argv),
        "make" | "just" | "gradle" | "gradlew" => {
            build_and_vcs::validate_build_runner_args(exe, argv)
        }
        _ => build_and_vcs::validate_other_scoped_tool(exe, argv),
    }
}

/// Validates command syntax and safe-flag rules for direct-argv execution (`3D-P0-2`).
#[must_use]
pub fn parse_direct_invocation_syntax(raw_cmd: &str, windows: bool) -> Option<ParsedDirectCommand> {
    let trimmed = raw_cmd.trim();
    if trimmed.is_empty() || has_disallowed_shell_chars(trimmed, windows) {
        return None;
    }
    let tokens: Vec<&str> = trimmed.split_whitespace().collect();
    let exe_raw = *tokens.first()?;
    let exe_stem = normalize_exe_stem(exe_raw);
    if !validate_bare_exe_name(exe_raw) || !SCOPED_TOOL_EXES.contains(&exe_stem.as_str()) {
        return None;
    }
    let argv_slice = tokens.get(1..)?;
    let scope_key = validate_safe_subcommand_and_flags(&exe_stem, argv_slice)?;
    Some(ParsedDirectCommand {
        exe_raw: exe_raw.to_owned(),
        exe_stem,
        scope_key,
        argv: argv_slice.iter().map(|s| (*s).to_owned()).collect(),
    })
}

#[cfg(test)]
mod tests;
