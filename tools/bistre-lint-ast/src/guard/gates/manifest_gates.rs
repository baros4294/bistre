//! Workspace manifest hygiene, Ink Primitives budget, Cargo.lock dependency ratchets,
//! desktop renderer defaults, vault/env security invariants, and platform handoffs.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, path_is_dir, read_string_opt};
use crate::guard::gates::cargo_lint_gates::check_workspace_cargo_lints;
use crate::guard::policy_lock::{MAX_CARGO_LOCK_PACKAGES, MAX_DUPLICATE_CARGO_CRATES};

const CANONICAL_INK_PRIMITIVES: &[&str] = &[
    "BistreScaffold",
    "FolioSurface",
    "InkText",
    "EngravedButton",
    "WaxSealBadge",
    "QuillInput",
    "FolioDivider",
    "InkChip",
    "FolioOverlay",
    "EngravedIcon",
];

const FORBIDDEN_FLUTTER_DEPS: &[&str] = &[
    "material_ui",
    "cupertino_ui",
    "flutter_localizations",
    "google_fonts",
    "provider",
    "riverpod",
    "flutter_riverpod",
    "bloc",
    "flutter_bloc",
    "get",
    "mobx",
    "http",
    "dio",
    "sqflite",
    "sqlite3",
    "drift",
];

lazy_re!(RE_LINTS_WORKSPACE, r"\[lints\]\s*\n\s*workspace\s*=\s*true");
lazy_re!(
    RE_PUBLIC_WIDGET,
    r"(?m)^class\s+([A-Z][A-Za-z0-9_]*)\s+extends\s+(?:StatelessWidget|StatefulWidget)\b"
);
lazy_re!(RE_CARGO_LOCK_PKG_HDR, r"(?m)^\[\[package\]\]");
lazy_re!(
    RE_CARGO_LOCK_PKG,
    r#"(?m)^\[\[package\]\]\r?\nname = "([^"]+)"\r?\nversion = "([^"]+)""#
);
lazy_re!(
    RE_ANDROID_TTS,
    r#"(?s)<queries\b[^>]*>.*?<action\s+android:name="android\.intent\.action\.TTS_SERVICE"\s*/>.*?</queries>"#
);

pub(crate) fn check_workspace_manifest_hygiene(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_crate_lints_and_primitives(repo_root, findings);
    check_flutter_pubspec_and_android(repo_root, findings);
    check_cargo_lock_ratchets(repo_root, findings);
}

pub(crate) fn check_renderer_security_and_handoffs(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    check_renderer_and_vault_invariants(repo_root, findings);
    check_platform_manifest_handoffs(repo_root, files, findings);
}

fn check_crate_lints_and_primitives(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_workspace_cargo_lints(repo_root, findings);
    if let Ok(entries) = fs::read_dir(repo_root.join("crates")) {
        for entry in entries.flatten() {
            if !entry.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            let rel = format!("crates/{}/Cargo.toml", entry.file_name().to_string_lossy());
            if let Some(text) = read_string_opt(&repo_root.join(&rel))
                && !RE_LINTS_WORKSPACE
                    .as_ref()
                    .is_some_and(|re| re.is_match(&text))
            {
                findings.push(Finding::error(
                    &rel,
                    1,
                    "rust-lints",
                    format!("{rel} must inherit `[lints] workspace = true`."),
                    "Add `[lints]\\nworkspace = true` to the crate's Cargo.toml.",
                ));
            }
        }
    }
    let prim_rel = "apps/bistre_app/lib/design/primitives/ink_primitives.dart";
    if let Some(text) = read_string_opt(&repo_root.join(prim_rel)) {
        let found: BTreeSet<String> = RE_PUBLIC_WIDGET.as_ref().map_or_else(BTreeSet::new, |re| {
            re.captures_iter(&text)
                .filter_map(|c| c.get(1).map(|m| m.as_str().to_owned()))
                .collect()
        });
        let expected: BTreeSet<String> = CANONICAL_INK_PRIMITIVES
            .iter()
            .map(|s| (*s).to_owned())
            .collect();
        if found != expected {
            findings.push(Finding::error(
                prim_rel,
                1,
                "ui-budget",
                format!("ink_primitives.dart public widgets {found:?} diverge from the 10 Ink Primitives budget (docs/DESIGN.md / ADR-0011)."),
                "Keep ink_primitives.dart strictly at the 10 canonical Ink Primitives.",
            ));
        }
    } else {
        findings.push(Finding::error(
            prim_rel,
            1,
            "ui-budget",
            format!("Missing {prim_rel}"),
            "Restore apps/bistre_app/lib/design/primitives/ink_primitives.dart.",
        ));
    }
}

fn check_flutter_pubspec_and_android(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(pubspec) = read_string_opt(&repo_root.join("apps/bistre_app/pubspec.yaml")) {
        if !pubspec.contains("uses-material-design: false") {
            findings.push(Finding::error(
                "apps/bistre_app/pubspec.yaml",
                1,
                "flutter-hygiene",
                "apps/bistre_app/pubspec.yaml must declare `uses-material-design: false`.",
                "Keep `uses-material-design: false` in pubspec.yaml.",
            ));
        }
        for dep in FORBIDDEN_FLUTTER_DEPS {
            let pat = format!("{dep}:");
            if pubspec.lines().any(|l| {
                (l.starts_with(' ') || l.starts_with('\t')) && l.trim_start().starts_with(&pat)
            }) {
                findings.push(Finding::error(
                    "apps/bistre_app/pubspec.yaml",
                    1,
                    "flutter-hygiene",
                    format!(
                        "apps/bistre_app/pubspec.yaml contains forbidden dependency \"{dep}\"."
                    ),
                    "Remove forbidden Flutter UI/network/storage dependencies from pubspec.yaml.",
                ));
            }
        }
    }
    let android_manifest = "apps/bistre_app/android/app/src/main/AndroidManifest.xml";
    if let Some(text) = read_string_opt(&repo_root.join(android_manifest)) {
        if !text.contains("android:allowBackup=\"false\"") {
            findings.push(Finding::error(
                android_manifest,
                1,
                "android-hygiene",
                "main AndroidManifest.xml must set android:allowBackup=\"false\".",
                "Set android:allowBackup=\"false\" in AndroidManifest.xml.",
            ));
        }
        if !text.contains("android:enableOnBackInvokedCallback=\"true\"") {
            findings.push(Finding::error(
                android_manifest,
                1,
                "android-hygiene",
                "main AndroidManifest.xml must set android:enableOnBackInvokedCallback=\"true\".",
                "Set android:enableOnBackInvokedCallback=\"true\" in AndroidManifest.xml.",
            ));
        }
    }
    for flavor in ["play", "fdroid"] {
        let dir = format!("apps/bistre_app/android/app/src/{flavor}");
        if path_is_dir(&repo_root.join(&dir)) {
            findings.push(Finding::error(
                &dir,
                1,
                "android-hygiene",
                format!("Removed store flavor directory android/app/src/{flavor} must not exist."),
                "Remove legacy store flavor directories.",
            ));
        }
    }
}

fn check_cargo_lock_ratchets(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(lock) = read_string_opt(&repo_root.join("Cargo.lock")) else {
        return;
    };
    let pkg_count = RE_CARGO_LOCK_PKG_HDR
        .as_ref()
        .map_or(0, |re| re.find_iter(&lock).count());
    if pkg_count > MAX_CARGO_LOCK_PACKAGES {
        findings.push(Finding::error(
            "Cargo.lock",
            1,
            "deps-budget",
            format!("Cargo.lock lists {pkg_count} packages (> {MAX_CARGO_LOCK_PACKAGES} budget)."),
            "Trim unnecessary transitive dependencies before raising the package budget.",
        ));
    }
    if let Some(re) = RE_CARGO_LOCK_PKG.as_ref() {
        let mut versions: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
        for caps in re.captures_iter(&lock) {
            if let (Some(name), Some(ver)) = (caps.get(1), caps.get(2)) {
                versions
                    .entry(name.as_str())
                    .or_default()
                    .insert(ver.as_str());
            }
        }
        let dups = versions.values().filter(|s| s.len() > 1).count();
        if dups > MAX_DUPLICATE_CARGO_CRATES {
            findings.push(Finding::error(
                "Cargo.lock",
                1,
                "deps",
                format!("Cargo.lock has {dups} duplicate crate names (cap: {MAX_DUPLICATE_CARGO_CRATES})."),
                "Unify duplicate Cargo crate versions.",
            ));
        }
    }
}

fn check_renderer_and_vault_invariants(repo_root: &Path, findings: &mut Vec<Finding>) {
    let win_main = "apps/bistre_app/windows/runner/main.cpp";
    if let Some(text) = read_string_opt(&repo_root.join(win_main))
        && (!text.contains("ImpellerSwitch::Enabled") || !text.contains("BISTRE_IMPELLER"))
    {
        findings.push(Finding::error(win_main, 1, "renderer", format!("{win_main} must default to ImpellerSwitch::Enabled with BISTRE_IMPELLER=off fallback."), "Keep Impeller enabled by default with BISTRE_IMPELLER=off opt-out."));
    }
    let linux_main = "apps/bistre_app/linux/runner/my_application.cc";
    if let Some(text) = read_string_opt(&repo_root.join(linux_main))
        && (!text.contains("fl_dart_project_set_enable_impeller(project, !impeller_off)")
            || !text.contains("BISTRE_IMPELLER"))
    {
        findings.push(Finding::error(
            linux_main,
            1,
            "renderer",
            format!("{linux_main} must default to Impeller with BISTRE_IMPELLER=off fallback."),
            "Keep Impeller enabled by default with BISTRE_IMPELLER=off opt-out.",
        ));
    }
    let proc_util = "crates/bistre-core/src/platform/process_util.rs";
    if let Some(text) = read_string_opt(&repo_root.join(proc_util))
        && !text.contains("\"BISTRE_VAULT_PASSPHRASE\"")
    {
        findings.push(Finding::error(
            proc_util,
            1,
            "security",
            "SCRUBBED_ENV_VARS must include BISTRE_VAULT_PASSPHRASE.",
            "Keep BISTRE_VAULT_PASSPHRASE in SCRUBBED_ENV_VARS.",
        ));
    }
    let storage_files = "crates/bistre-core/src/platform/storage_files.rs";
    if let Some(text) = read_string_opt(&repo_root.join(storage_files))
        && !text.contains("bistre_vault")
    {
        findings.push(Finding::error(
            storage_files,
            1,
            "security",
            "is_protected_file must protect `bistre_vault*` files.",
            "Ensure is_protected_file blocks access to bistre_vault* files.",
        ));
    }
}

fn check_platform_manifest_handoffs(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let manifest_rel = "apps/bistre_app/android/app/src/main/AndroidManifest.xml";
    if files.iter().any(|f| f == manifest_rel)
        && let Some(text) = read_string_opt(&repo_root.join(manifest_rel))
        && !RE_ANDROID_TTS.as_ref().is_some_and(|re| re.is_match(&text))
    {
        findings.push(Finding::error(manifest_rel, 1, "manifest-handoff", "must declare `<action android:name=\"android.intent.action.TTS_SERVICE\" />` inside `<queries>`.", "Keep the TTS_SERVICE `<queries>` declaration in AndroidManifest.xml."));
    }
    let iss_rel = "packaging/windows/bistre.iss";
    if files.iter().any(|f| f == iss_rel)
        && let Some(text) = read_string_opt(&repo_root.join(iss_rel))
        && (!text.contains("/PURGEDATA")
            || !text.contains("CurUninstallStepChanged")
            || !text.contains("DelTree"))
    {
        findings.push(Finding::error(
            iss_rel,
            1,
            "manifest-handoff",
            "must expose the `/PURGEDATA` user-data purge prompt in `CurUninstallStepChanged`.",
            "Preserve `/PURGEDATA` uninstall cleanup in bistre.iss.",
        ));
    }
}
