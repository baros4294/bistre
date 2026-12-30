//! Native host safety guards for `bistre-tool`:
//! - `no-working-set-purge`: bans working-set purge APIs and foreground low-memory
//!   warnings across production Rust crates and Windows/Linux native runners.
//! - `host-channel-method-parity`: verifies every Dart `MethodChannel` invocation in
//!   `apps/bistre_app/lib/platform/` is handled by the expected native host(s).

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::Finding;
use crate::host_guards_dart::parse_dart_platform_invocations;
use crate::host_guards_native::{
    parse_android_handled_methods, parse_const_string_decls, parse_linux_handled_methods,
    parse_windows_handled_methods, tokenize_code,
};
use crate::io_util::{path_is_dir, read_string_opt};

const BANNED_WORKING_SET_SYMBOLS: &[&str] = &[
    "SetProcessWorkingSetSize",
    "SetProcessWorkingSetSizeEx",
    "EmptyWorkingSet",
    "fl_engine_notify_low_memory_warning",
];

const AUDITED_WORKING_SET_TRIM_FILE: &str = "apps/bistre_app/windows/runner/host_dispatch.cpp";

pub(crate) const CH_DESKTOP_HOST: &str = "bistre/desktop_host";
pub(crate) const CH_POWER_GUARD: &str = "dev.bistre.app/power_guard";
const CH_VAULT_KEY: &str = "dev.bistre.app/vault_key";
const CH_TERMUX: &str = "dev.bistre.app/termux";
pub(crate) const CH_PHONE_USE: &str = "bistre/phone_use";

pub(crate) const MONITORED_CHANNELS: &[&str] = &[
    CH_DESKTOP_HOST,
    CH_POWER_GUARD,
    CH_VAULT_KEY,
    CH_TERMUX,
    CH_PHONE_USE,
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum HostPlatform {
    Windows,
    Linux,
    Android,
}

impl HostPlatform {
    const fn label(self) -> &'static str {
        match self {
            Self::Windows => "Windows runner (apps/bistre_app/windows/runner/)",
            Self::Linux => "Linux runner (apps/bistre_app/linux/runner/)",
            Self::Android => "Android host (apps/bistre_app/android/app/src/main/kotlin/)",
        }
    }
}

const ALL_HOSTS: &[HostPlatform] = &[
    HostPlatform::Windows,
    HostPlatform::Linux,
    HostPlatform::Android,
];
const DESKTOP_HOSTS: &[HostPlatform] = &[HostPlatform::Windows, HostPlatform::Linux];
const WIN_ANDROID_HOSTS: &[HostPlatform] = &[HostPlatform::Windows, HostPlatform::Android];
const LINUX_ANDROID_HOSTS: &[HostPlatform] = &[HostPlatform::Linux, HostPlatform::Android];
const WINDOWS_ONLY: &[HostPlatform] = &[HostPlatform::Windows];
const LINUX_ONLY: &[HostPlatform] = &[HostPlatform::Linux];
const ANDROID_ONLY: &[HostPlatform] = &[HostPlatform::Android];

/// Minimal audited allowlist for genuinely OS-specific `bistre/desktop_host` methods.
/// Any `bistre/desktop_host` method not listed here must be handled on Windows, Linux, and Android.
const DESKTOP_HOST_PLATFORM_ALLOWLIST: &[(&str, &[HostPlatform])] = &[
    ("computerUse", WINDOWS_ONLY),
    ("getTotalMemoryBytes", WINDOWS_ONLY),
    ("isSystemQuiet", WINDOWS_ONLY),
    ("openFolder", WINDOWS_ONLY),
    ("setAutoStart", WINDOWS_ONLY),
    ("setTrayEnabled", WINDOWS_ONLY),
    ("setTrayLabels", WINDOWS_ONLY),
    ("quitWindow", LINUX_ONLY),
    ("setWindowUrgent", LINUX_ONLY),
    ("commitSavedFile", ANDROID_ONLY),
    ("consumePendingSharedText", ANDROID_ONLY),
    ("dictateVoiceOnce", ANDROID_ONLY),
    ("discardSavedFile", ANDROID_ONLY),
    ("installUpdate", ANDROID_ONLY),
    ("playWavBytes", ANDROID_ONLY),
    ("startMicCapture", ANDROID_ONLY),
    ("stopMicCapture", ANDROID_ONLY),
    ("stopVoiceDictation", ANDROID_ONLY),
    ("waitForDeferredMaintenance", ANDROID_ONLY),
    ("waitForFirstFrameDisplayed", ANDROID_ONLY),
    ("getWindowBounds", DESKTOP_HOSTS),
    ("isWindowFocused", DESKTOP_HOSTS),
    ("setWindowBounds", DESKTOP_HOSTS),
    ("setWindowTheme", DESKTOP_HOSTS),
    ("setWindowTitle", DESKTOP_HOSTS),
    ("clipboardAttachments", WIN_ANDROID_HOSTS),
    ("openFile", WIN_ANDROID_HOSTS),
    ("openWebLink", WIN_ANDROID_HOSTS),
    ("showNotification", WIN_ANDROID_HOSTS),
    ("speakTextAloud", WIN_ANDROID_HOSTS),
    ("consumePendingHandoffs", LINUX_ANDROID_HOSTS),
];

fn is_prod_rust_crate_file(rel: &str) -> bool {
    rel.starts_with("crates/")
        && rel.contains("/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs")
}

fn is_desktop_runner_file(rel: &str) -> bool {
    let in_runner = rel.starts_with("apps/bistre_app/windows/runner/")
        || rel.starts_with("apps/bistre_app/linux/runner/");
    if !in_runner {
        return false;
    }
    let stem = Path::new(rel)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    !stem.ends_with("_test")
}

fn contains_ident(haystack: &str, ident: &str) -> bool {
    let bytes = haystack.as_bytes();
    let needle = ident.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return false;
    }
    let mut start = 0;
    while let Some(pos) = haystack.get(start..).and_then(|s| s.find(ident)) {
        let abs = start + pos;
        let before_ok = abs == 0
            || bytes
                .get(abs - 1)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        let after_idx = abs + needle.len();
        let after_ok = after_idx >= bytes.len()
            || bytes
                .get(after_idx)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        if before_ok && after_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

/// Scans production Rust crates and Windows/Linux native runners for forbidden working-set
/// purge APIs and foreground low-memory warning calls (`no-working-set-purge`).
pub fn scan_working_set_purge(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let prod_rust = is_prod_rust_crate_file(rel);
    let desktop_runner = is_desktop_runner_file(rel);
    if !prod_rust && !desktop_runner {
        return;
    }
    let body = if prod_rust {
        crate::checks::strip_inline_cfg_test(text)
    } else {
        text
    };
    for (idx, line) in body.lines().enumerate() {
        let code = line.split("//").next().unwrap_or("");
        let trimmed = code.trim_start();
        if trimmed.is_empty() || trimmed.starts_with("/*") || trimmed.starts_with('*') {
            continue;
        }
        for symbol in BANNED_WORKING_SET_SYMBOLS {
            if *symbol == "SetProcessWorkingSetSize" && rel == AUDITED_WORKING_SET_TRIM_FILE {
                continue;
            }
            if contains_ident(code, symbol) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "no-working-set-purge",
                    format!(
                        "Forbidden working-set purge or foreground low-memory warning `{symbol}` in production source."
                    ),
                    "Use allocator-only compaction (`_heapmin`/`HeapCompact` on Windows, `malloc_trim(0)` on Linux) instead of purging process working sets or broadcasting foreground low-memory warnings.",
                ));
            }
        }
    }
}

fn collect_files_by_ext(root: &Path, dir: &Path, exts: &[&str], out: &mut Vec<String>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().is_ok_and(|t| t.is_dir()) {
            collect_files_by_ext(root, &path, exts, out);
            continue;
        }
        let ext_ok = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| exts.iter().any(|want| e.eq_ignore_ascii_case(want)));
        if !ext_ok {
            continue;
        }
        let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("");
        if stem.ends_with("_test") {
            continue;
        }
        if let Ok(rel) = path.strip_prefix(root) {
            out.push(crate::normalize_posix_rel(&rel.to_string_lossy()));
        }
    }
}

fn expected_hosts(channel: &str, method: &str) -> &'static [HostPlatform] {
    if channel != CH_DESKTOP_HOST {
        return ANDROID_ONLY;
    }
    for &(allowed_method, hosts) in DESKTOP_HOST_PLATFORM_ALLOWLIST {
        if allowed_method == method {
            return hosts;
        }
    }
    ALL_HOSTS
}

fn collect_native_handlers(repo_root: &Path) -> BTreeMap<(HostPlatform, String), BTreeSet<String>> {
    let mut handled: BTreeMap<(HostPlatform, String), BTreeSet<String>> = BTreeMap::new();

    let win_dir = repo_root.join("apps/bistre_app/windows/runner");
    if path_is_dir(&win_dir) {
        let mut files = Vec::new();
        collect_files_by_ext(repo_root, &win_dir, &["cpp", "cc", "h", "hpp"], &mut files);
        let entry = handled
            .entry((HostPlatform::Windows, CH_DESKTOP_HOST.to_owned()))
            .or_default();
        for rel in files {
            if let Some(src) = read_string_opt(&repo_root.join(&rel)) {
                parse_windows_handled_methods(&src, entry);
            }
        }
    }

    let linux_dir = repo_root.join("apps/bistre_app/linux/runner");
    if path_is_dir(&linux_dir) {
        let mut files = Vec::new();
        collect_files_by_ext(repo_root, &linux_dir, &["cc", "cpp", "c", "h"], &mut files);
        let entry = handled
            .entry((HostPlatform::Linux, CH_DESKTOP_HOST.to_owned()))
            .or_default();
        for rel in files {
            if let Some(src) = read_string_opt(&repo_root.join(&rel)) {
                parse_linux_handled_methods(&src, entry);
            }
        }
    }

    let android_dir = repo_root.join("apps/bistre_app/android/app/src/main/kotlin");
    if path_is_dir(&android_dir) {
        let mut kt_files = Vec::new();
        collect_files_by_ext(repo_root, &android_dir, &["kt"], &mut kt_files);
        kt_files.sort();
        let kt_sources: Vec<(String, String)> = kt_files
            .into_iter()
            .filter_map(|rel| read_string_opt(&repo_root.join(&rel)).map(|src| (rel, src)))
            .collect();
        let mut android_map = BTreeMap::new();
        parse_android_handled_methods(&kt_sources, MONITORED_CHANNELS, &mut android_map);
        for (ch, methods) in android_map {
            handled.insert((HostPlatform::Android, ch), methods);
        }
    }

    handled
}

/// Verifies every `MethodChannel` method invoked in `apps/bistre_app/lib/platform/` is
/// implemented by the expected native host handler(s) (`host-channel-method-parity`).
pub fn check_host_channel_method_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    let dart_dir = repo_root.join("apps/bistre_app/lib/platform");
    if !path_is_dir(&dart_dir) {
        return;
    }

    let mut dart_files = Vec::new();
    collect_files_by_ext(repo_root, &dart_dir, &["dart"], &mut dart_files);
    dart_files.sort();

    let mut dart_sources = Vec::new();
    let mut dart_consts = BTreeMap::new();
    for rel in &dart_files {
        if let Some(src) = read_string_opt(&repo_root.join(rel)) {
            let toks = tokenize_code(&src, true);
            parse_const_string_decls(&toks, &mut dart_consts);
            dart_sources.push((rel.clone(), src));
        }
    }

    let mut invocations = Vec::new();
    for (rel, src) in &dart_sources {
        parse_dart_platform_invocations(rel, src, &dart_consts, &mut invocations);
    }

    let handled = collect_native_handlers(repo_root);
    let mut reported: BTreeSet<(String, String, HostPlatform)> = BTreeSet::new();
    for inv in invocations {
        for &host in expected_hosts(&inv.channel, &inv.method) {
            let is_handled = handled
                .get(&(host, inv.channel.clone()))
                .is_some_and(|set| set.contains(&inv.method));
            if !is_handled && reported.insert((inv.channel.clone(), inv.method.clone(), host)) {
                findings.push(Finding::error(
                    &inv.file,
                    inv.line,
                    "host-channel-method-parity",
                    format!(
                        "MethodChannel `{}` method `{}` invoked in Dart is not handled by {}.",
                        inv.channel,
                        inv.method,
                        host.label()
                    ),
                    "Implement the method in the missing native host handler or, if genuinely OS-specific, add an audited entry to `DESKTOP_HOST_PLATFORM_ALLOWLIST` in `tools/bistre-tool/src/host_guards.rs`.",
                ));
            }
        }
    }
}
