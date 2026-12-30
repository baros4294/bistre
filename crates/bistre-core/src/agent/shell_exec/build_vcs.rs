//! Pure direct-argv validators for VCS (`git`), build runners (`make`, `just`, `gradle`),
//! and toolchains (`cargo`, `dotnet`, `rustup`).

use super::{has_blocked_flag, has_word};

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

pub(super) fn validate_build_runner_args(exe: &str, argv: &[&str]) -> Option<String> {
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
        settings run-settings test-adapter-path diag results-directory configfile source packages \
        binarylogger fileloggerparameters distributedlogger distributedfilelogger \
        consoleloggerparameters preprocess restoreproperty getproperty environment collect \
        additional-deps depsfile runtimeconfig";
    const BLOCKED_SHORT: &str = "p t l fl flp o bl d s r rp pp clp dfl e a";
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
                || (lower.starts_with('-') && n.contains(['p', 't', 'o', 'e', 'a']))
        } else {
            false
        }
    })
}

pub(super) fn validate_other_scoped_tool(exe: &str, argv: &[&str]) -> Option<String> {
    const GIT_SUBS: &str = "status diff log show rev-parse ls-files grep blame describe shortlog";
    const GIT: &str = "--config --config-env --git-dir --work-tree --exec-path \
        --upload-pack --receive-pack --output --ext-diff --textconv --paginate --pager \
        --open-files-in-pager --no-index";
    const CARGO: &str = "--config --config-env --target-dir --manifest-path --out-dir \
        --artifact-dir --lockfile-path --target --open";
    let sub = argv.first().copied().filter(|s| !s.starts_with('-'))?;
    let sub2 = argv.get(1).copied().unwrap_or("");
    let blocked = match exe {
        "git" if matches!(sub, "branch" | "tag") => {
            !validate_git_readonly_list_args(sub == "tag", argv.get(1..).unwrap_or(&[]))
        }
        "git" => !has_word(GIT_SUBS, sub) || has_blocked_flag(argv, GIT, "cCoO", Some(&["--text"])),
        "cargo" => {
            !has_word("test check clippy build doc fmt tree metadata nextest", sub)
                || has_blocked_flag(argv, CARGO, "ZC", None)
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
