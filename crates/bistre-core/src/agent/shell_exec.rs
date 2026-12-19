//! CWD-safe shell chat-grant scoping, direct-argv binary launcher, and Tier-3 shell-interpreter
//! gating (`3D-P0-2`/`D1-02`, `D1-05`, `A-027`).

use std::path::{Path, PathBuf};

pub use crate::agent::shell_launch::{
    build_shell_or_direct_command, requires_shell_interpreter, resolve_direct_shell_invocation,
    resolve_exe_in_path_dirs, resolve_exe_outside_workspace, should_auto_approve_tool,
};
pub use crate::agent_tools::ToolPermission;

const SCRIPT_SHIM_EXTENSIONS: &[&str] = &[
    "bat", "cmd", "ps1", "psm1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "com", "hta", "msc",
];

const NEVER_GRANTED_EXES: &[&str] = &[
    "sh",
    "bash",
    "zsh",
    "dash",
    "fish",
    "cmd",
    "pwsh",
    "powershell",
    "python",
    "python3",
    "node",
    "deno",
    "bun",
    "perl",
    "ruby",
    "php",
    "lua",
    "awk",
    "sed",
    "find",
    "xargs",
    "env",
    "sudo",
    "su",
    "doas",
    "pkexec",
    "rm",
    "rmdir",
    "del",
    "chmod",
    "chown",
    "dd",
    "mkfs",
    "curl",
    "wget",
    "nc",
    "ncat",
    "ssh",
    "scp",
    "rsync",
    "tar",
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
    if exe_raw.is_empty()
        || exe_raw.starts_with('.')
        || exe_raw.ends_with('.')
        || exe_raw.contains("..")
        || exe_raw.contains(['/', '\\', ':', '\0'])
        || exe_raw.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return false;
    }
    !is_script_shim_path(Path::new(exe_raw))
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
    let common_bad = raw_cmd.contains([
        '^', '(', ')', '{', '}', '*', '?', '[', ']', '~', '#', '!', ';', '|', '&', '$', '`', '<',
        '>', '\r', '\n', '\0', '%', '\'', '"',
    ]);
    if common_bad {
        return true;
    }
    !windows && raw_cmd.contains('\\')
}

fn normalize_exe_stem(exe_raw: &str) -> String {
    let lower = exe_raw.to_ascii_lowercase();
    lower.strip_suffix(".exe").unwrap_or(&lower).to_owned()
}

fn has_flag_prefix(arg: &str, flags: &[&str]) -> bool {
    flags.iter().any(|flag| {
        arg == *flag
            || arg
                .strip_prefix(flag)
                .is_some_and(|rest| rest.starts_with('='))
    })
}

fn has_dangerous_git_arg(argv: &[&str]) -> bool {
    const BLOCKED_GIT_FLAGS: &[&str] = &[
        "-c",
        "--config",
        "--config-env",
        "-C",
        "--git-dir",
        "--work-tree",
        "--exec-path",
        "--upload-pack",
        "--receive-pack",
        "--output",
        "--ext-diff",
        "--textconv",
        "--paginate",
        "--pager",
        "-o",
    ];
    argv.iter().any(|arg| {
        has_flag_prefix(arg, BLOCKED_GIT_FLAGS)
            || (arg.starts_with("-c") && arg.len() > 2)
            || (arg.starts_with("-C") && arg.len() > 2)
    })
}

fn validate_safe_subcommand_and_flags(exe: &str, argv: &[&str]) -> Option<String> {
    if argv.is_empty() {
        return None;
    }
    match exe {
        "rg" => {
            let bad = argv
                .iter()
                .any(|a| has_flag_prefix(a, &["--pre", "--pre-glob", "--preprocessor"]));
            (!bad).then(|| "rg".to_owned())
        }
        "fd" => {
            let bad = argv
                .iter()
                .any(|a| has_flag_prefix(a, &["-x", "--exec", "-X", "--exec-batch"]));
            (!bad).then(|| "fd".to_owned())
        }
        "git" => validate_git_args(argv),
        "cargo" => validate_cargo_args(argv),
        "go" => validate_go_args(argv),
        "make" | "just" | "cmake" => validate_build_runner_args(exe, argv),
        "pytest" => validate_pytest_args(argv),
        _ => validate_other_scoped_tool(exe, argv),
    }
}

fn validate_git_args(argv: &[&str]) -> Option<String> {
    let sub = *argv.first()?;
    let safe_sub = matches!(
        sub,
        "status"
            | "diff"
            | "log"
            | "show"
            | "branch"
            | "rev-parse"
            | "ls-files"
            | "grep"
            | "blame"
            | "describe"
            | "shortlog"
            | "tag"
    );
    (safe_sub && !has_dangerous_git_arg(argv)).then(|| format!("git {sub}"))
}

fn validate_cargo_args(argv: &[&str]) -> Option<String> {
    let sub = *argv.first()?;
    let safe_sub = matches!(
        sub,
        "test" | "check" | "clippy" | "build" | "doc" | "fmt" | "tree" | "metadata" | "nextest"
    );
    let bad = argv.iter().any(|a| {
        has_flag_prefix(a, &["--config", "--config-env", "-Z"])
            || (a.starts_with("-Z") && a.len() > 2)
    });
    (safe_sub && !bad).then(|| format!("cargo {sub}"))
}

fn validate_go_args(argv: &[&str]) -> Option<String> {
    let sub = *argv.first()?;
    let safe_sub = matches!(
        sub,
        "test" | "vet" | "build" | "list" | "doc" | "version" | "fmt"
    );
    let bad = argv.iter().any(|a| {
        has_flag_prefix(
            a,
            &[
                "-exec",
                "--exec",
                "-toolexec",
                "--toolexec",
                "-overlay",
                "-modfile",
            ],
        )
    });
    (safe_sub && !bad).then(|| format!("go {sub}"))
}

fn validate_build_runner_args(exe: &str, argv: &[&str]) -> Option<String> {
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let bad = argv.iter().any(|a| {
        a.contains('=')
            || has_flag_prefix(
                a,
                &[
                    "-f",
                    "--file",
                    "--justfile",
                    "-e",
                    "--eval",
                    "--environment-overrides",
                    "-C",
                    "--directory",
                    "-P",
                ],
            )
    });
    (!bad).then(|| format!("{exe} {sub}"))
}

fn validate_pytest_args(argv: &[&str]) -> Option<String> {
    let bad = argv.iter().any(|a| {
        has_flag_prefix(
            a,
            &[
                "-o",
                "--override-ini",
                "-c",
                "-p",
                "--confcutdir",
                "--rootdir",
            ],
        )
    });
    let first = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    (!bad).then(|| format!("pytest {first}"))
}

fn validate_other_scoped_tool(exe: &str, argv: &[&str]) -> Option<String> {
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let blocked = match exe {
        "npm" | "pnpm" | "yarn" => {
            !matches!(sub, "test" | "ls" | "list" | "outdated" | "why" | "info")
                || argv.iter().any(|a| {
                    has_flag_prefix(
                        a,
                        &[
                            "--script-shell",
                            "--scripts-prepend-node-path",
                            "--userconfig",
                            "--globalconfig",
                            "--registry",
                        ],
                    )
                })
        }
        "dotnet" => argv
            .iter()
            .any(|a| a.starts_with("-p:") || a.starts_with("/p:") || a.starts_with("--property:")),
        "gradle" | "gradlew" => argv.iter().any(|a| {
            has_flag_prefix(a, &["-I", "--init-script", "-b", "--build-file", "-D"])
                || a.starts_with("-D")
        }),
        "rustc" | "rustup" => argv
            .iter()
            .any(|a| has_flag_prefix(a, &["-C", "-L", "--sysroot", "--remap-path-prefix"])),
        "flutter" | "dart" => !matches!(sub, "test" | "analyze" | "format" | "doctor" | "pub"),
        _ => true,
    };
    if blocked {
        None
    } else {
        Some(format!("{exe} {sub}"))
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
    if !validate_bare_exe_name(exe_raw) {
        return None;
    }
    let exe_stem = normalize_exe_stem(exe_raw);
    if NEVER_GRANTED_EXES.contains(&exe_stem.as_str())
        || exe_stem.starts_with("python")
        || !SCOPED_TOOL_EXES.contains(&exe_stem.as_str())
    {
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
