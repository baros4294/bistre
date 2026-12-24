//! CWD-safe shell chat-grant scoping, direct-argv binary launcher, and Tier-3 shell-interpreter
//! gating (`3D-P0-2`/`D1-02`, `D1-05`).

use std::path::{Path, PathBuf};

pub use crate::agent::shell_launch::{
    build_shell_or_direct_command, requires_shell_interpreter, resolve_direct_shell_invocation,
    resolve_exe_in_path_dirs, resolve_exe_outside_workspace, should_auto_approve_tool,
};
pub use crate::agent_tools::ToolPermission;
use crate::tools::secret_paths::{is_forbidden_secret_path, token_path_candidates};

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

fn has_word(list: &str, word: &str) -> bool {
    list.split_ascii_whitespace().any(|w| w == word)
}

fn has_short_flag(arg: &str, blocked_shorts: &[char]) -> bool {
    arg.strip_prefix('-')
        .filter(|rest| !rest.is_empty() && !rest.starts_with('-'))
        .is_some_and(|rest| rest.chars().any(|ch| blocked_shorts.contains(&ch)))
}

fn has_blocked_flag(
    argv: &[&str],
    long_flags: &str,
    short_flags: &[char],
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
            || has_short_flag(a, short_flags)
    })
}

fn is_safe_colon_segment(seg: &str) -> bool {
    !seg.is_empty() && !seg.contains([':', '/', '\\', '.']) && !is_forbidden_secret_path(seg)
}

fn is_unsafe_path_prefix(path: &str) -> bool {
    path.is_empty() || path.starts_with('~') || is_forbidden_secret_path(path)
}

fn is_unsafe_path_token(exe: &str, raw: &str) -> bool {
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
    const RG: &str = "--pre --pre-glob --preprocessor --follow --search-zip";
    const FD: &str = "--exec --exec-batch --follow --base-directory --search-path";
    if argv.is_empty() || has_unsafe_arg(exe, argv) {
        return None;
    }
    match exe {
        "rg" => (!has_blocked_flag(argv, RG, &['L', 'z'], None)).then(|| "rg".to_owned()),
        "fd" => (!has_blocked_flag(argv, FD, &['x', 'X', 'L'], None)).then(|| "fd".to_owned()),
        "git" => validate_git_args(argv),
        "go" => validate_go_args(argv),
        "make" | "just" | "cmake" => validate_build_runner_args(exe, argv),
        _ => validate_other_scoped_tool(exe, argv),
    }
}

fn validate_git_readonly_long(
    arg: &str,
    iter: &mut std::iter::Peekable<std::slice::Iter<'_, &str>>,
    bools: &str,
    eq_opts: &str,
    has_list: &mut bool,
) -> bool {
    const FILTERS: &str = "--merged --no-merged --contains --no-contains --points-at";
    let (name, val) = arg
        .split_once('=')
        .map_or((arg, None), |(n, v)| (n, Some(v)));
    if has_word(bools, name) {
        *has_list |= name == "--list";
        return val.is_none();
    }
    if has_word(eq_opts, name) {
        return val.is_none_or(|v| !v.is_empty());
    }
    if has_word(FILTERS, name) {
        if val.is_none() && iter.peek().is_some_and(|n| !n.starts_with('-')) {
            iter.next();
        }
        return val.is_none_or(|v| !v.is_empty());
    }
    name == "--sort"
        && val.map_or_else(
            || iter.next().is_some_and(|n| !n.is_empty() && *n != "--"),
            |v| !v.is_empty(),
        )
}

fn validate_git_readonly_short(arg: &str, is_tag: bool, has_list: &mut bool) -> bool {
    let mut chars = arg.strip_prefix('-').unwrap_or("").chars();
    let Some(first) = chars.next() else {
        return false;
    };
    for ch in std::iter::once(first).chain(&mut chars) {
        match (is_tag, ch) {
            (_, 'l') => *has_list = true,
            (true, 'n') => return chars.all(|c| c.is_ascii_digit()),
            (false, 'a' | 'r' | 'v') => {}
            _ => return false,
        }
    }
    true
}

fn validate_git_readonly_list_args(sub: &str, args: &[&str]) -> bool {
    let is_tag = sub == "tag";
    let (bools, eq_opts) = if is_tag {
        ("--list --no-color --no-column", "--color --column")
    } else {
        (
            "--all --remotes --verbose --show-current --list --no-color --no-abbrev",
            "--color --abbrev",
        )
    };
    let (mut has_list, mut saw_pos, mut after_dd) = (false, false, false);
    let mut iter = args.iter().peekable();
    while let Some(&arg) = iter.next() {
        if after_dd || !arg.starts_with('-') {
            saw_pos = true;
        } else if arg == "--" {
            after_dd = true;
        } else if arg.starts_with("--") {
            if !validate_git_readonly_long(arg, &mut iter, bools, eq_opts, &mut has_list) {
                return false;
            }
        } else if !validate_git_readonly_short(arg, is_tag, &mut has_list) {
            return false;
        }
    }
    !saw_pos || has_list
}

fn validate_git_args(argv: &[&str]) -> Option<String> {
    const SAFE_SUBS: &str = "status diff log show rev-parse ls-files grep blame describe shortlog";
    const BLOCKED: &str = "--config --config-env --git-dir --work-tree --exec-path \
        --upload-pack --receive-pack --output --ext-diff --textconv --paginate --pager \
        --open-files-in-pager --no-index";
    let sub = *argv.first()?;
    let ok = match sub {
        "branch" | "tag" => validate_git_readonly_list_args(sub, argv.get(1..).unwrap_or(&[])),
        _ => {
            has_word(SAFE_SUBS, sub)
                && !has_blocked_flag(argv, BLOCKED, &['c', 'C', 'o', 'O'], Some(&["--text"]))
        }
    };
    ok.then(|| format!("git {sub}"))
}

fn validate_go_args(argv: &[&str]) -> Option<String> {
    let sub = *argv.first()?;
    let (bools, vals) = match sub {
        "test" => (
            "v json short race cover n x work failfast a trimpath benchmem fullpath",
            "count run skip timeout tags p parallel cpu bench benchtime covermode list",
        ),
        "vet" | "build" => ("v n x work race a trimpath json", "tags p"),
        "list" => (
            "json m u versions deps e compiled test export find n x v work a",
            "f tags p",
        ),
        "doc" => ("all c cmd short src u", ""),
        "version" => ("m v", ""),
        "fmt" => ("n x", ""),
        _ => return None,
    };
    let mut iter = argv.get(1..)?.iter();
    while let Some(arg) = iter.next() {
        if let Some(flag) = arg.strip_prefix("--").or_else(|| arg.strip_prefix('-')) {
            let mut kv = flag.splitn(2, '=');
            let (name, val) = (kv.next().unwrap_or(""), kv.next());
            let ok = if has_word(bools, name) {
                matches!(val, None | Some("true" | "false"))
            } else if has_word(vals, name) {
                val.is_some_and(|v| !v.is_empty())
                    || (val.is_none() && iter.next().is_some_and(|v| !v.starts_with('-')))
            } else {
                let v = val.or_else(|| iter.next().copied());
                name == "mod"
                    && !matches!(sub, "doc" | "version")
                    && matches!(v, Some("readonly" | "vendor"))
            };
            if !ok {
                return None;
            }
        }
    }
    Some(format!("go {sub}"))
}

fn validate_build_runner_args(exe: &str, argv: &[&str]) -> Option<String> {
    let (long, short): (&str, &[char]) = match exe {
        "make" => (
            "--makefile --file --eval --include-dir --directory --environment-overrides \
             --old-file --assume-old --what-if --new-file --assume-new",
            &['f', 'e', 'E', 'C', 'I', 'o', 'W'],
        ),
        "just" => (
            "--justfile --working-directory --directory --shell --shell-arg --shell-command \
             --command --set --dotenv-path --dotenv-filename --dotenv-load --global-justfile \
             --search-directory --evaluate --chooser --tempdir",
            &['f', 'd', 'c', 'e', 'g', 's'],
        ),
        "cmake" => (
            "--toolchain --build --install --open --preset --install-prefix --trace-redirect \
             --profiling-output --profiling-format --graphviz --fresh --file",
            &['P', 'S', 'B', 'C', 'D', 'U', 'G', 'T', 'A', 'E'],
        ),
        _ => return None,
    };
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let bad =
        argv.iter().any(|a| a.contains('=')) || has_blocked_flag(argv, long, short, Some(&[]));
    (!bad).then(|| format!("{exe} {sub}"))
}

fn has_dangerous_dotnet_arg(argv: &[&str]) -> bool {
    const BLOCKED_LONG: &str = "property target logger filelogger dl output artifacts-path \
        settings test-adapter-path diag results-directory configfile source packages \
        binarylogger fileloggerparameters distributedlogger distributedfilelogger \
        consoleloggerparameters preprocess restoreproperty getproperty";
    const BLOCKED_SHORT: &str = "p t l fl flp o bl d s r rp pp clp dfl";
    let is_long = |s: &str| {
        has_word(BLOCKED_LONG, s)
            || ["fileloggerparameters", "filelogger", "flp", "fl"]
                .iter()
                .find_map(|p| s.strip_prefix(p))
                .is_some_and(|r| !r.is_empty() && r.bytes().all(|b| b.is_ascii_digit()))
    };
    argv.iter().any(|arg| {
        let lower = arg.to_ascii_lowercase();
        if let Some(r) = lower.strip_prefix("--") {
            is_long(r.split([':', '=']).next().unwrap_or(r))
        } else if let Some(r) = lower.strip_prefix('-').or_else(|| lower.strip_prefix('/')) {
            let n = r.split([':', '=']).next().unwrap_or(r);
            is_long(n)
                || has_word(BLOCKED_SHORT, n)
                || (lower.starts_with('-') && n.contains(['p', 't', 'o']))
        } else {
            false
        }
    })
}

fn validate_other_scoped_tool(exe: &str, argv: &[&str]) -> Option<String> {
    const CARGO: &str = "--config --config-env --target-dir --manifest-path --out-dir \
        --artifact-dir --lockfile-path --target";
    const PYTEST: &str =
        "--override-ini --confcutdir --rootdir --basetemp --junitxml --log-file --cache-clear";
    const NPM: &str = "--script-shell --scripts-prepend-node-path --userconfig \
        --globalconfig --registry --prefix --dir --cwd --cache";
    const GRADLE: &str = "--init-script --build-file --project-dir --gradle-user-home \
        --settings-file --include-build";
    const RUSTC: &str = "--out-dir --extern --emit --dep-info --sysroot \
        --remap-path-prefix --codegen --target --crate-name --crate-type";
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let blocked = match exe {
        "cargo" => {
            !has_word("test check clippy build doc fmt tree metadata nextest", sub)
                || has_blocked_flag(argv, CARGO, &['Z'], None)
        }
        "pytest" => has_blocked_flag(argv, PYTEST, &['o', 'c', 'p'], Some(&[])),
        "npm" | "pnpm" | "yarn" => {
            !has_word("test ls list outdated why info", sub)
                || has_blocked_flag(argv, NPM, &['C'], None)
        }
        "dotnet" => {
            !has_word("test build restore format list", sub) || has_dangerous_dotnet_arg(argv)
        }
        "gradle" | "gradlew" => {
            has_blocked_flag(argv, GRADLE, &['I', 'b', 'D', 'p', 'g', 'c'], None)
        }
        "rustc" => has_blocked_flag(argv, RUSTC, &['o', 'Z', 'C', 'L', 'l'], Some(&[])),
        "rustup" => {
            !(has_word("show which check", sub)
                || (has_word("toolchain target component", sub) && argv.get(1) == Some(&"list")))
        }
        "flutter" | "dart" => {
            let ok_sub = has_word("test analyze format doctor", sub)
                || (sub == "pub"
                    && argv
                        .get(1)
                        .is_some_and(|s| has_word("get deps outdated upgrade", s)));
            !ok_sub || has_blocked_flag(argv, "--directory --working-directory", &['C', 'd'], None)
        }
        _ => true,
    };
    (!blocked).then(|| format!("{exe} {sub}"))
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
