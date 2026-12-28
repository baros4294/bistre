//! CWD-safe shell chat-grant scoping, direct-argv binary launcher, and Tier-3 shell-interpreter
//! gating (`3D-P0-2`/`D1-02`, `D1-05`).

use std::path::{Path, PathBuf};

#[cfg(feature = "desktop-host")]
pub use crate::agent::shell_launch::build_shell_or_direct_command;
pub use crate::agent::shell_launch::{
    requires_shell_interpreter, resolve_direct_shell_invocation, resolve_exe_in_path_dirs,
    resolve_exe_outside_workspace,
};
pub use crate::agent_tools::ToolPermission;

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

fn has_blocked_flag(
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RgFlagKind {
    Bool,
    Count,
    Value,
    Color,
    Sort,
}

impl RgFlagKind {
    fn from_long(name: &str) -> Option<Self> {
        match name {
            "--ignore-case"
            | "--case-sensitive"
            | "--smart-case"
            | "--fixed-strings"
            | "--word-regexp"
            | "--line-regexp"
            | "--invert-match"
            | "--line-number"
            | "--no-line-number"
            | "--column"
            | "--no-column"
            | "--with-filename"
            | "--no-filename"
            | "--heading"
            | "--no-heading"
            | "--count"
            | "--count-matches"
            | "--files-with-matches"
            | "--files-without-match"
            | "--files"
            | "--only-matching"
            | "--quiet"
            | "--stats"
            | "--json"
            | "--vimgrep"
            | "--multiline"
            | "--multiline-dotall"
            | "--pcre2"
            | "--text"
            | "--binary"
            | "--no-messages"
            | "--trim"
            | "--passthru"
            | "--passthrough"
            | "--version"
            | "--help"
            | "--type-list" => Some(Self::Bool),
            "--context" | "--after-context" | "--before-context" | "--max-count"
            | "--max-depth" | "--max-columns" | "--threads" => Some(Self::Count),
            "--regexp" | "--type" | "--type-not" | "--glob" | "--iglob" => Some(Self::Value),
            "--color" => Some(Self::Color),
            "--sort" | "--sortr" => Some(Self::Sort),
            _ => None,
        }
    }

    fn from_short(ch: char) -> Option<Self> {
        match ch {
            'i' | 's' | 'S' | 'F' | 'w' | 'x' | 'v' | 'n' | 'N' | 'H' | 'I' | 'c' | 'l' | 'o'
            | 'q' | 'U' | 'P' | 'a' | 'V' | 'h' => Some(Self::Bool),
            'C' | 'A' | 'B' | 'm' | 'd' | 'M' | 'j' => Some(Self::Count),
            'e' | 't' | 'T' | 'g' => Some(Self::Value),
            _ => None,
        }
    }

    fn is_valid_value(self, val: &str) -> bool {
        match self {
            Self::Bool => false,
            Self::Count => {
                !val.is_empty()
                    && val.bytes().all(|b| b.is_ascii_digit())
                    && val.parse::<u32>().is_ok()
            }
            Self::Value => !val.is_empty() && !is_unsafe_path_token("rg", val),
            Self::Color => matches!(val, "never" | "auto" | "always" | "ansi"),
            Self::Sort => matches!(val, "none" | "path" | "modified" | "accessed" | "created"),
        }
    }
}

fn validate_rg_args(argv: &[&str]) -> Option<String> {
    let mut after_dd = false;
    let mut it = argv.iter().copied();
    while let Some(arg) = it.next() {
        if after_dd || !arg.starts_with('-') {
            continue;
        }
        if arg == "--" {
            after_dd = true;
            continue;
        }
        if arg.starts_with("--") {
            let (name, eq_val) = arg
                .split_once('=')
                .map_or((arg, None), |(n, v)| (n, Some(v)));
            let kind = RgFlagKind::from_long(name)?;
            if kind == RgFlagKind::Bool {
                if eq_val.is_some() {
                    return None;
                }
            } else {
                let val = match eq_val {
                    Some(v) => v,
                    None => it.next().filter(|v| !v.starts_with('-'))?,
                };
                if !kind.is_valid_value(val) {
                    return None;
                }
            }
            continue;
        }
        let short = arg.strip_prefix('-').filter(|r| !r.is_empty())?;
        for (idx, ch) in short.char_indices() {
            let kind = RgFlagKind::from_short(ch)?;
            if kind == RgFlagKind::Bool {
                continue;
            }
            let rest = short.get(idx + ch.len_utf8()..)?;
            let val = if rest.is_empty() {
                it.next().filter(|v| !v.starts_with('-'))?
            } else {
                rest
            };
            if !kind.is_valid_value(val) {
                return None;
            }
            break;
        }
    }
    Some("rg".to_owned())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DartFlutterSubcommand<'a> {
    TopLevel(&'a str),
    Pub(&'a str),
}

impl<'a> DartFlutterSubcommand<'a> {
    fn parse(argv: &[&'a str]) -> Option<Self> {
        match *argv.first()? {
            sub @ ("test" | "analyze" | "format" | "doctor") => Some(Self::TopLevel(sub)),
            "pub" => match *argv.get(1)? {
                sub2 @ ("get" | "deps" | "outdated") => Some(Self::Pub(sub2)),
                _ => None,
            },
            _ => None,
        }
    }

    fn scope_key(self, exe: &str) -> String {
        match self {
            Self::TopLevel(sub) => format!("{exe} {sub}"),
            Self::Pub(sub2) => format!("{exe} pub {sub2}"),
        }
    }
}

fn validate_dart_flutter_args(exe: &str, argv: &[&str]) -> Option<String> {
    let sub = DartFlutterSubcommand::parse(argv)?;
    if has_blocked_flag(argv, "--directory --working-directory", "Cd", None) {
        return None;
    }
    Some(sub.scope_key(exe))
}

fn validate_version_only_tool(exe: &str, argv: &[&str]) -> Option<String> {
    match argv {
        ["--version" | "-V"] => Some(format!("{exe} --version")),
        _ => None,
    }
}

fn validate_safe_subcommand_and_flags(exe: &str, argv: &[&str]) -> Option<String> {
    const FD: &str = "--exec --exec-batch --follow --base-directory --search-path \
        --hidden --no-ignore --no-ignore-dot --no-ignore-vcs --no-ignore-parent \
        --no-ignore-global --unrestricted";
    if argv.is_empty() || has_unsafe_arg(exe, argv) {
        return None;
    }
    match exe {
        "rg" => validate_rg_args(argv),
        "fd" => (!has_blocked_flag(argv, FD, "xXLHIu.", None)).then(|| "fd".to_owned()),
        "cmake" | "rustc" => validate_version_only_tool(exe, argv),
        "flutter" | "dart" => validate_dart_flutter_args(exe, argv),
        "go" => validate_go_args(argv),
        "npm" | "pnpm" | "yarn" => validate_js_pkg_manager_args(exe, argv),
        "pytest" => validate_pytest_args(argv),
        "make" | "just" | "gradle" | "gradlew" => validate_build_runner_args(exe, argv),
        _ => validate_other_scoped_tool(exe, argv),
    }
}

fn validate_git_readonly_long(
    arg: &str,
    iter: &mut std::iter::Peekable<std::slice::Iter<'_, &str>>,
    is_tag: bool,
    has_list: &mut bool,
) -> bool {
    const FILTERS: &str = "--merged --no-merged --contains --no-contains --points-at";
    const TAG_BOOLS: &str = "--list --no-color --no-column";
    const BR_BOOLS: &str = "--all --remotes --verbose --show-current --list --no-color --no-abbrev";
    let (bools, eq_opts) = if is_tag {
        (TAG_BOOLS, "--color --column")
    } else {
        (BR_BOOLS, "--color --abbrev")
    };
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

fn validate_git_readonly_list_args(is_tag: bool, args: &[&str]) -> bool {
    let (mut has_list, mut saw_pos, mut after_dd) = (false, false, false);
    let mut iter = args.iter().peekable();
    while let Some(&arg) = iter.next() {
        if after_dd || !arg.starts_with('-') {
            saw_pos = true;
        } else if arg == "--" {
            after_dd = true;
        } else if arg.starts_with("--") {
            if !validate_git_readonly_long(arg, &mut iter, is_tag, &mut has_list) {
                return false;
            }
        } else if !validate_git_readonly_short(arg, is_tag, &mut has_list) {
            return false;
        }
    }
    !saw_pos || has_list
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
    const MAKE_LONG: &str = "--silent --quiet --keep-going --dry-run --just-print --always-make \
        --ignore-errors --no-print-directory --print-directory --no-builtin-rules";
    const GRADLE_LONG: &str = "--info --debug --quiet --warn --stacktrace --full-stacktrace \
        --rerun-tasks --offline --no-daemon --continue --parallel --build-cache --dry-run";
    let (long, short) = match exe {
        "make" => (MAKE_LONG, "sknBirRw"),
        "just" => ("--dry-run --quiet --verbose", "nqv"),
        _ => (GRADLE_LONG, "idqwsSm"),
    };
    let (&target, rest) = argv
        .split_first()
        .filter(|(t, _)| !t.starts_with('-') && !t.contains('='))?;
    let is_num =
        |s: &str| s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<u32>().is_ok_and(|n| n > 0);
    let is_con = |v| matches!(v, "plain" | "auto" | "rich" | "verbose");
    let mut it = rest.iter().copied();
    while let Some(arg) = it.next() {
        let is_val = match (exe, arg) {
            ("make", "--jobs" | "-j") => it.next().is_some_and(is_num),
            ("make", a) => a
                .strip_prefix("--jobs=")
                .or_else(|| a.strip_prefix("-j"))
                .is_some_and(is_num),
            ("gradle" | "gradlew", "--console") => it.next().is_some_and(is_con),
            ("gradle" | "gradlew", a) => a.strip_prefix("--console=").is_some_and(is_con),
            _ => false,
        };
        let is_short = arg
            .strip_prefix('-')
            .is_some_and(|r| !r.is_empty() && r.chars().all(|c| short.contains(c)));
        if !has_word(long, arg) && !is_short && !is_val {
            return None;
        }
    }
    Some(format!("{exe} {target}"))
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

fn validate_js_pkg_manager_args(exe: &str, argv: &[&str]) -> Option<String> {
    const SUBS: &str = "test ls list outdated why info";
    const BOOL_LONG: &str = "--json --long --all --parseable --prod --production --dev \
        --development --silent --quiet --verbose --no-color --color --offline --recursive \
        --workspaces --if-present";
    const LOGLEVELS: &str = "silent error warn notice http info verbose silly";
    let (&sub, rest) = argv.split_first()?;
    if !has_word(SUBS, sub) {
        return None;
    }
    let is_digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let mut it = rest.iter().copied();
    while let Some(arg) = it.next() {
        if !arg.starts_with('-') {
            continue;
        }
        let is_val = match arg {
            "--depth" => it.next().is_some_and(is_digits),
            "--loglevel" => it.next().is_some_and(|v| has_word(LOGLEVELS, v)),
            a => {
                a.strip_prefix("--depth=").is_some_and(is_digits)
                    || a.strip_prefix("--loglevel=")
                        .is_some_and(|v| has_word(LOGLEVELS, v))
            }
        };
        let is_short = arg
            .strip_prefix('-')
            .is_some_and(|r| !r.is_empty() && r.chars().all(|c| "alpsqrDP".contains(c)));
        if !has_word(BOOL_LONG, arg) && !is_short && !is_val {
            return None;
        }
    }
    Some(format!("{exe} {sub}"))
}

fn validate_pytest_args(argv: &[&str]) -> Option<String> {
    const BOOL_LONG: &str = "--verbose --quiet --exitfirst --failed-first --last-failed \
        --new-first --no-header --no-summary --collect-only --co --full-trace --showlocals \
        --strict-markers --strict-config --disable-warnings";
    let is_pos_u32 =
        |s: &str| s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<u32>().is_ok_and(|n| n > 0);
    let is_digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let is_tb = |v| matches!(v, "auto" | "long" | "short" | "line" | "native" | "no");
    let is_cap = |v| matches!(v, "fd" | "sys" | "no" | "tee-sys");
    let is_color = |v| matches!(v, "yes" | "no" | "auto");
    let is_expr = |v: &str| !v.is_empty() && !v.starts_with('-');
    let mut target: Option<&str> = None;
    let mut it = argv.iter().copied();
    while let Some(arg) = it.next() {
        if !arg.starts_with('-') {
            if target.is_some() {
                return None;
            }
            target = Some(arg);
            continue;
        }
        let is_val = match arg {
            "-k" | "-m" => it.next().is_some_and(is_expr),
            "--maxfail" => it.next().is_some_and(is_pos_u32),
            "--durations" => it.next().is_some_and(is_digits),
            "--tb" => it.next().is_some_and(is_tb),
            "--capture" => it.next().is_some_and(is_cap),
            "--color" => it.next().is_some_and(is_color),
            a => {
                a.strip_prefix("--maxfail=").is_some_and(is_pos_u32)
                    || a.strip_prefix("--durations=").is_some_and(is_digits)
                    || a.strip_prefix("--tb=").is_some_and(is_tb)
                    || a.strip_prefix("--capture=").is_some_and(is_cap)
                    || a.strip_prefix("--color=").is_some_and(is_color)
                    || a.strip_prefix("-k")
                        .or_else(|| a.strip_prefix("-m"))
                        .is_some_and(|v| is_expr(v.strip_prefix('=').unwrap_or(v)))
            }
        };
        let is_short = arg
            .strip_prefix('-')
            .is_some_and(|r| !r.is_empty() && r.chars().all(|c| "vqxsl".contains(c)));
        if !has_word(BOOL_LONG, arg) && !is_short && !is_val {
            return None;
        }
    }
    Some(target.map_or_else(|| "pytest".to_owned(), |t| format!("pytest {t}")))
}

fn validate_other_scoped_tool(exe: &str, argv: &[&str]) -> Option<String> {
    const GIT_SUBS: &str = "status diff log show rev-parse ls-files grep blame describe shortlog";
    const GIT: &str = "--config --config-env --git-dir --work-tree --exec-path \
        --upload-pack --receive-pack --output --ext-diff --textconv --paginate --pager \
        --open-files-in-pager --no-index";
    const CARGO: &str = "--config --config-env --target-dir --manifest-path --out-dir \
        --artifact-dir --lockfile-path --target";
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let sub2 = argv.get(1).copied().unwrap_or("");
    let blocked = match exe {
        "git" if matches!(sub, "branch" | "tag") => {
            !validate_git_readonly_list_args(sub == "tag", argv.get(1..).unwrap_or(&[]))
        }
        "git" => !has_word(GIT_SUBS, sub) || has_blocked_flag(argv, GIT, "cCoO", Some(&["--text"])),
        "cargo" => {
            !has_word("test check clippy build doc fmt tree metadata nextest", sub)
                || has_blocked_flag(argv, CARGO, "Z", None)
        }
        "dotnet" => {
            !has_word("test build restore format list", sub) || has_dangerous_dotnet_arg(argv)
        }
        "rustup" => {
            !(has_word("show which check", sub)
                || (has_word("toolchain target component", sub) && sub2 == "list"))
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
