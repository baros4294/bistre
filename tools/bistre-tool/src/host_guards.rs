//! Native host safety guards for `bistre-tool`:
//! - `no-working-set-purge`: bans working-set purge APIs and foreground low-memory
//!   warnings across production Rust crates and Windows/Linux native runners.
//! - `host-channel-method-parity`: verifies every Dart `MethodChannel` invocation under
//!   `apps/bistre_app/lib/` is handled by the expected native host(s) and every native
//!   handler has a live Dart caller.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::Finding;
use crate::allowlist_checks::AllowlistHits;
use crate::host_guards_dart::parse_dart_platform_invocations;
use crate::host_guards_native::{
    parse_android_handled_methods, parse_const_string_decls, parse_linux_handled_methods,
    parse_windows_handled_methods, tokenize_code,
};
use crate::scan_util::{contains_ident, is_prod_rust_crate_file};
use crate::workspace::WorkspaceIndex;

const BANNED_WORKING_SET_SYMBOLS: &[&str] = &[
    "SetProcessWorkingSetSize",
    "SetProcessWorkingSetSizeEx",
    "EmptyWorkingSet",
    "fl_engine_notify_low_memory_warning",
];

pub(crate) const AUDITED_WORKING_SET_TRIM_FILE: &str =
    "apps/bistre_app/windows/runner/host_dispatch.cpp";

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
pub(crate) enum HostPlatform {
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

    const fn default_file(self) -> &'static str {
        match self {
            Self::Windows => "apps/bistre_app/windows/runner/host_dispatch.cpp",
            Self::Linux => "apps/bistre_app/linux/runner/my_application.cc",
            Self::Android => {
                "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostChannelRouter.kt"
            }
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
    ("presentWindow", LINUX_ONLY),
    ("quitWindow", LINUX_ONLY),
    ("setWindowUrgent", LINUX_ONLY),
    ("commitSavedFile", ANDROID_ONLY),
    ("consumePendingSharedText", ANDROID_ONLY),
    ("dictateVoiceOnce", ANDROID_ONLY),
    ("discardSavedFile", ANDROID_ONLY),
    ("getAppDataDir", ANDROID_ONLY),
    ("installUpdate", ANDROID_ONLY),
    ("playWavBytes", ANDROID_ONLY),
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
    ("startMicCapture", LINUX_ANDROID_HOSTS),
    ("stopMicCapture", LINUX_ANDROID_HOSTS),
];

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

/// Scans production Rust crates and Windows/Linux native runners for forbidden working-set
/// purge APIs and foreground low-memory warning calls (`no-working-set-purge`).
pub fn scan_working_set_purge(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let mut ignored = AllowlistHits::default();
    scan_working_set_purge_with_hits(rel, text, findings, &mut ignored);
}

pub(crate) fn scan_working_set_purge_with_hits(
    rel: &str,
    text: &str,
    findings: &mut Vec<Finding>,
    hits: &mut AllowlistHits,
) {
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
            if contains_ident(code, symbol) {
                if *symbol == "SetProcessWorkingSetSize" && rel == AUDITED_WORKING_SET_TRIM_FILE {
                    hits.record_working_set_trim(rel);
                    continue;
                }
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "no-working-set-purge",
                    format!(
                        "Working-set purge forbidden: `{symbol}` forces OS page eviction or foreground low-memory warnings."
                    ),
                    "Use allocator-only compaction (`_heapmin`/`HeapCompact` on Windows, `malloc_trim(0)` on Linux) instead of purging process working sets (see `docs/ARCHITECTURE.md`).",
                ));
            }
        }
    }
}

fn expected_hosts<'a>(
    channel: &str,
    method: &str,
    allowlist: &'a [(&str, &'a [HostPlatform])],
) -> &'a [HostPlatform] {
    if channel != CH_DESKTOP_HOST {
        return ANDROID_ONLY;
    }
    for &(allowed_method, hosts) in allowlist {
        if allowed_method == method {
            return hosts;
        }
    }
    ALL_HOSTS
}

fn collect_native_handlers_from_index(
    idx: &WorkspaceIndex,
) -> BTreeMap<(HostPlatform, String), BTreeSet<String>> {
    let mut handled: BTreeMap<(HostPlatform, String), BTreeSet<String>> = BTreeMap::new();
    let mut kt_sources = Vec::new();

    for (rel, src) in &idx.files {
        let stem = Path::new(rel)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if stem.ends_with("_test") {
            continue;
        }
        let ext = Path::new(rel)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("");
        if rel.starts_with("apps/bistre_app/windows/runner/")
            && matches!(ext, "cpp" | "cc" | "h" | "hpp")
        {
            let entry = handled
                .entry((HostPlatform::Windows, CH_DESKTOP_HOST.to_owned()))
                .or_default();
            parse_windows_handled_methods(src, entry);
        } else if rel.starts_with("apps/bistre_app/linux/runner/")
            && matches!(ext, "cc" | "cpp" | "c" | "h")
        {
            let entry = handled
                .entry((HostPlatform::Linux, CH_DESKTOP_HOST.to_owned()))
                .or_default();
            parse_linux_handled_methods(src, entry);
        } else if rel.starts_with("apps/bistre_app/android/app/src/main/kotlin/")
            && ext.eq_ignore_ascii_case("kt")
        {
            kt_sources.push((rel.clone(), src.clone()));
        }
    }

    if !kt_sources.is_empty() {
        let mut android_map = BTreeMap::new();
        parse_android_handled_methods(&kt_sources, MONITORED_CHANNELS, &mut android_map);
        for (ch, methods) in android_map {
            handled.insert((HostPlatform::Android, ch), methods);
        }
    }
    handled
}

/// Verifies every `MethodChannel` method invoked under `apps/bistre_app/lib/` is
/// implemented by the expected native host handler(s), every native host handler has
/// a live Dart caller, and `DESKTOP_HOST_PLATFORM_ALLOWLIST` has no unused entries
/// or overly narrow exclusions (`host-channel-method-parity`).
pub fn check_host_channel_method_parity(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let mut ignored = AllowlistHits::default();
    check_host_channel_method_parity_with_hits(idx, findings, &mut ignored);
}

pub(crate) fn check_host_channel_method_parity_with_hits(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
    hits: &mut AllowlistHits,
) {
    check_host_channel_method_parity_with_allowlist_and_hits(
        idx,
        DESKTOP_HOST_PLATFORM_ALLOWLIST,
        findings,
        hits,
    );
}

#[cfg(test)]
pub(crate) fn check_host_channel_method_parity_with_allowlist(
    idx: &WorkspaceIndex,
    allowlist: &[(&str, &[HostPlatform])],
    findings: &mut Vec<Finding>,
) {
    let mut ignored = AllowlistHits::default();
    check_host_channel_method_parity_with_allowlist_and_hits(
        idx,
        allowlist,
        findings,
        &mut ignored,
    );
}

fn check_host_channel_method_parity_with_allowlist_and_hits(
    idx: &WorkspaceIndex,
    allowlist: &[(&str, &[HostPlatform])],
    findings: &mut Vec<Finding>,
    hits: &mut AllowlistHits,
) {
    let mut dart_sources = Vec::new();
    let mut platform_consts = BTreeMap::new();
    for (rel, src) in &idx.files {
        if rel.starts_with("apps/bistre_app/lib/")
            && Path::new(rel)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
            && !rel.ends_with("_test.dart")
        {
            if rel.starts_with("apps/bistre_app/lib/platform/") {
                let toks = tokenize_code(src, true);
                parse_const_string_decls(&toks, &mut platform_consts);
            }
            dart_sources.push((rel.as_str(), src.as_str()));
        }
    }
    if dart_sources.is_empty() {
        return;
    }

    let mut invocations = Vec::new();
    for (rel, src) in &dart_sources {
        if rel.starts_with("apps/bistre_app/lib/platform/") {
            parse_dart_platform_invocations(rel, src, &platform_consts, &mut invocations, hits);
        } else if src.contains("MethodChannel")
            || src.contains("dev.bistre.app/")
            || src.contains("bistre/desktop_host")
            || src.contains("invokeHostChannel")
            || src.contains("invokeChannelBool")
            || src.contains("_invokePowerState")
            || src.contains("phoneUseChannel")
        {
            let mut merged_consts = platform_consts.clone();
            let toks = tokenize_code(src, true);
            parse_const_string_decls(&toks, &mut merged_consts);
            parse_dart_platform_invocations(rel, src, &merged_consts, &mut invocations, hits);
        }
    }

    let handled = collect_native_handlers_from_index(idx);
    let mut invoked_by_channel: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut reported: BTreeSet<(String, String, HostPlatform)> = BTreeSet::new();
    for inv in invocations {
        invoked_by_channel
            .entry(inv.channel.clone())
            .or_default()
            .insert(inv.method.clone());
        for &host in expected_hosts(&inv.channel, &inv.method, allowlist) {
            let is_handled = handled
                .get(&(host, inv.channel.clone()))
                .is_some_and(|set| set.contains(&inv.method));
            if !is_handled && reported.insert((inv.channel.clone(), inv.method.clone(), host)) {
                findings.push(Finding::error(
                    &inv.file,
                    inv.line,
                    "host-channel-method-parity",
                    format!(
                        "Missing native channel handler: MethodChannel `{}` method `{}` invoked in Dart is unhandled by {}.",
                        inv.channel,
                        inv.method,
                        host.label()
                    ),
                    "Implement the method in the missing native host handler or add an audited entry to `DESKTOP_HOST_PLATFORM_ALLOWLIST` in `tools/bistre-tool/src/host_guards.rs` (see `docs/ARCHITECTURE.md`).",
                ));
            }
        }
    }

    for ((host, channel), methods) in &handled {
        for method in methods {
            let has_caller = invoked_by_channel
                .get(channel)
                .is_some_and(|set| set.contains(method));
            if !has_caller {
                findings.push(Finding::error(
                    host.default_file(),
                    1,
                    "host-channel-method-parity",
                    format!(
                        "Dead native channel handler: MethodChannel `{channel}` method `{method}` handled by {} has no Dart caller under `apps/bistre_app/lib/`.",
                        host.label()
                    ),
                    "Remove the dead native handler or wire its Dart caller under `apps/bistre_app/lib/` (see `docs/ARCHITECTURE.md`).",
                ));
            }
        }
    }

    let invoked_desktop_methods = invoked_by_channel.get(CH_DESKTOP_HOST);
    for &(allowed_method, allowed_hosts) in allowlist {
        if !invoked_desktop_methods.is_some_and(|set| set.contains(allowed_method)) {
            findings.push(Finding::error(
                "tools/bistre-tool/src/host_guards.rs",
                1,
                "host-channel-method-parity",
                format!(
                    "Unused host channel allowlist entry: MethodChannel `{CH_DESKTOP_HOST}` method `{allowed_method}` in `DESKTOP_HOST_PLATFORM_ALLOWLIST` is not invoked under `apps/bistre_app/lib/`."
                ),
                "Remove the stale entry from `DESKTOP_HOST_PLATFORM_ALLOWLIST` in `tools/bistre-tool/src/host_guards.rs` (see `docs/ARCHITECTURE.md`).",
            ));
            continue;
        }
        for &host in ALL_HOSTS {
            if allowed_hosts.contains(&host) {
                continue;
            }
            let is_handled = handled
                .get(&(host, CH_DESKTOP_HOST.to_owned()))
                .is_some_and(|set| set.contains(allowed_method));
            if is_handled {
                findings.push(Finding::error(
                    "tools/bistre-tool/src/host_guards.rs",
                    1,
                    "host-channel-method-parity",
                    format!(
                        "Stale host channel allowlist exclusion: MethodChannel `{CH_DESKTOP_HOST}` method `{allowed_method}` is excluded from {} in `DESKTOP_HOST_PLATFORM_ALLOWLIST`, but is already implemented there.",
                        host.label()
                    ),
                    "Add the implemented host to `DESKTOP_HOST_PLATFORM_ALLOWLIST` (or remove the entry if all hosts implement it) in `tools/bistre-tool/src/host_guards.rs` (see `docs/ARCHITECTURE.md`).",
                ));
            }
        }
    }
}
