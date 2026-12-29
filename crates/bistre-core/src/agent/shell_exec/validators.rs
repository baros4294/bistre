//! Pure direct-argv validators for search tools (`rg`, `fd`) and language runners (`dart`,
//! `flutter`, `go`, `npm`/`pnpm`/`yarn`, `pytest`, version-only tools).

use super::{has_blocked_flag, has_word, is_unsafe_path_token};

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

pub(super) fn validate_rg_args(argv: &[&str]) -> Option<String> {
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

pub(super) fn validate_fd_args(argv: &[&str]) -> Option<String> {
    const FD_BLOCKED: &str = "--exec --exec-batch --list-details --follow --base-directory \
        --search-path --ignore-file --hidden --no-ignore --no-ignore-dot --no-ignore-vcs \
        --no-ignore-parent --no-ignore-global --unrestricted";
    (!has_blocked_flag(argv, FD_BLOCKED, "xXlLHIu.", None)).then(|| "fd".to_owned())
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

pub(super) fn validate_dart_flutter_args(exe: &str, argv: &[&str]) -> Option<String> {
    let sub = DartFlutterSubcommand::parse(argv)?;
    if has_blocked_flag(argv, "--directory --working-directory", "Cd", None) {
        return None;
    }
    Some(sub.scope_key(exe))
}

pub(super) fn validate_version_only_tool(exe: &str, argv: &[&str]) -> Option<String> {
    match argv {
        ["--version" | "-V"] => Some(format!("{exe} --version")),
        _ => None,
    }
}

pub(super) fn validate_go_args(argv: &[&str]) -> Option<String> {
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

pub(super) fn validate_js_pkg_manager_args(exe: &str, argv: &[&str]) -> Option<String> {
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

pub(super) fn validate_pytest_args(argv: &[&str]) -> Option<String> {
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
