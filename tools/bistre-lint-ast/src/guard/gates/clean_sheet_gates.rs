//! Clean-sheet architectural boundary guards: deleted legacy symbol blocklist,
//! doc test/benchmark citation parity, and schema-driven settings UI boundary.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, read_string_opt};
use crate::guard::policy_lock::{PolicyLockData, REQUIRED_BANNED_LEGACY_SYMBOLS};

lazy_re!(RE_RUST_FN_DEF, r"\bfn\s+([A-Za-z_][A-Za-z0-9_]*)\s*[<(]");
lazy_re!(RE_DOC_BENCH_FN, r"`((?:bench|callgrind)_[a-z][a-z0-9_]*)`");
lazy_re!(
    RE_DOC_TESTS_SINGLE,
    r"`(?:[A-Za-z0-9_]+::)*tests::([a-z][a-z0-9_]*)`"
);
lazy_re!(
    RE_DOC_TESTS_GROUP,
    r"`(?:[A-Za-z0-9_]+::)*tests::\{([^}]+)\}`"
);
lazy_re!(
    RE_DOC_TESTMOD_SINGLE,
    r"`[a-z][a-z0-9_]*_tests::([a-z][a-z0-9_]*)`"
);
lazy_re!(
    RE_DOC_TESTMOD_GROUP,
    r"`[a-z][a-z0-9_]*_tests::\{([^}]+)\}`"
);
lazy_re!(
    RE_DOC_RS_FILE_FN,
    r"`[A-Za-z0-9_./\-]+\.rs::([a-z][a-z0-9_]*)`"
);
lazy_re!(
    RE_SETTINGS_VIEW_CLASS,
    r"\bclass\s+[A-Z][A-Za-z0-9_]*(?:SettingsView|SettingsPage|SettingsSheet)\b"
);

const BANNED_SYMBOL_SKIP_PATHS: &[&str] = &[
    ".guard/policy.lock.json",
    "CHANGELOG.md",
    "tools/bistre-lint-ast/src/guard/gates/clean_sheet_gates.rs",
    "tools/bistre-lint-ast/src/guard/policy_lock.rs",
    "tools/bistre-lint-ast/src/tests.rs",
];

const STAGE4_PARALLEL_PROTOCOL_EXEMPT: &str = "crates/bistre-protocol/src/compaction/mod.rs";

const LEGACY_SETTINGS_VIEW_ALLOWLIST: &[&str] = &[
    "apps/bistre_app/lib/features/settings/agent/agent_tools_settings_view.dart",
    "apps/bistre_app/lib/features/settings/agent/memory_skills_settings_view.dart",
    "apps/bistre_app/lib/features/settings/appearance/appearance_settings_view.dart",
    "apps/bistre_app/lib/features/settings/appearance/shortcuts_settings_view.dart",
    "apps/bistre_app/lib/features/settings/general/general_settings_view.dart",
    "apps/bistre_app/lib/features/settings/library/assistants_settings_view.dart",
    "apps/bistre_app/lib/features/settings/library/projects_settings_view.dart",
    "apps/bistre_app/lib/features/settings/providers/budget_safety_settings_view.dart",
    "apps/bistre_app/lib/features/settings/providers/default_models_settings_view.dart",
    "apps/bistre_app/lib/features/settings/providers/providers_settings_view.dart",
    "apps/bistre_app/lib/features/settings/shell/updates_storage_settings_view.dart",
];

const SCHEMA_SETTINGS_SHEET_PATH: &str =
    "apps/bistre_app/lib/features/settings/shell/schema_settings_sheet.dart";

/// Runs all clean-sheet guard checks: legacy symbol blocklist, doc test citation parity,
/// and schema-driven settings UI boundary.
pub(crate) fn check_clean_sheet_guards(
    repo_root: &Path,
    files: &[String],
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    check_banned_legacy_symbols(repo_root, files, lock, findings);
    check_doc_test_citations(repo_root, files, findings);
    check_settings_ui_boundary(repo_root, files, findings);
}

/// Bans reintroduction of deleted legacy symbols across tracked code, tests, and docs.
pub(crate) fn check_banned_legacy_symbols(
    repo_root: &Path,
    files: &[String],
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let mut symbols: BTreeSet<&str> = REQUIRED_BANNED_LEGACY_SYMBOLS.iter().copied().collect();
    if let Some(lock_data) = lock
        && let Some(ref banned) = lock_data.banned_legacy_symbols
    {
        for sym in banned {
            symbols.insert(sym.as_str());
        }
    }
    if symbols.is_empty() {
        return;
    }
    for rel in files {
        if !is_symbol_scan_target(rel) {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        scan_banned_symbols_in_text(rel, &text, &symbols, findings);
    }
}

fn is_symbol_scan_target(rel: &str) -> bool {
    if BANNED_SYMBOL_SKIP_PATHS.contains(&rel) {
        return false;
    }
    has_ext_ci(rel, "rs")
        || has_ext_ci(rel, "dart")
        || has_ext_ci(rel, "md")
        || has_ext_ci(rel, "toml")
        || has_ext_ci(rel, "yml")
        || has_ext_ci(rel, "yaml")
        || has_ext_ci(rel, "py")
        || has_ext_ci(rel, "sh")
}

fn scan_banned_symbols_in_text(
    rel: &str,
    text: &str,
    symbols: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    for (idx, line) in text.split('\n').enumerate() {
        for &sym in symbols {
            if sym == "CompactionFrontier" && rel == STAGE4_PARALLEL_PROTOCOL_EXEMPT {
                continue;
            }
            if contains_whole_ident(line, sym) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "banned-legacy-symbol",
                    format!("reintroduces deleted legacy symbol `{sym}`."),
                    "Remove the deleted legacy symbol and use the clean-sheet replacement.",
                ));
            }
        }
    }
}

fn contains_whole_ident(line: &str, needle: &str) -> bool {
    let bytes = line.as_bytes();
    let mut start = 0;
    while let Some(pos) = line.get(start..).and_then(|s| s.find(needle)) {
        let abs = start + pos;
        let end = abs + needle.len();
        let left_ok = abs
            .checked_sub(1)
            .and_then(|i| bytes.get(i))
            .is_none_or(|&b| !is_ident_byte(b));
        let right_ok = bytes.get(end).is_none_or(|&b| !is_ident_byte(b));
        if left_ok && right_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

const fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

/// Verifies every Rust test or benchmark function cited in `docs/` exists under `crates/`.
pub(crate) fn check_doc_test_citations(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let defined_fns = collect_rust_fn_names(repo_root, files);
    for rel in files {
        if !rel.starts_with("docs/") || !has_ext_ci(rel, "md") {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        if rel.starts_with("docs/adr/") && is_superseded_adr(&text) {
            continue;
        }
        scan_doc_citations_in_text(rel, &text, &defined_fns, findings);
    }
}

fn collect_rust_fn_names(repo_root: &Path, files: &[String]) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    let Some(re) = RE_RUST_FN_DEF.as_ref() else {
        return names;
    };
    for rel in files {
        if !rel.starts_with("crates/") || !has_ext_ci(rel, "rs") {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        for caps in re.captures_iter(&text) {
            if let Some(m) = caps.get(1) {
                names.insert(m.as_str().to_owned());
            }
        }
    }
    names
}

fn scan_doc_citations_in_text(
    rel: &str,
    text: &str,
    defined_fns: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut in_fence = false;
    for (idx, line) in text.split('\n').enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        let mut cited = Vec::new();
        for re in [
            RE_DOC_BENCH_FN.as_ref(),
            RE_DOC_TESTS_SINGLE.as_ref(),
            RE_DOC_TESTMOD_SINGLE.as_ref(),
            RE_DOC_RS_FILE_FN.as_ref(),
        ]
        .into_iter()
        .flatten()
        {
            for caps in re.captures_iter(line) {
                if let Some(m) = caps.get(1) {
                    cited.push(m.as_str().to_owned());
                }
            }
        }
        for re in [RE_DOC_TESTS_GROUP.as_ref(), RE_DOC_TESTMOD_GROUP.as_ref()]
            .into_iter()
            .flatten()
        {
            for caps in re.captures_iter(line) {
                if let Some(m) = caps.get(1) {
                    for part in m.as_str().split(',') {
                        let name = part.trim();
                        if !name.is_empty()
                            && name.bytes().all(is_ident_byte)
                            && !name.starts_with(|c: char| c.is_ascii_uppercase())
                        {
                            cited.push(name.to_owned());
                        }
                    }
                }
            }
        }
        for fn_name in cited {
            if !defined_fns.contains(&fn_name) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "doc-test-citation",
                    format!("cites nonexistent Rust test or benchmark `{fn_name}`."),
                    "Update or remove the stale test/benchmark citation in docs/.",
                ));
            }
        }
    }
}

fn is_superseded_adr(text: &str) -> bool {
    text.lines().take(20).any(|line| {
        let lower = line.trim().to_lowercase();
        lower.starts_with("- status:") && lower.contains("superseded")
    })
}

/// Enforces that settings UI stays schema-driven with no new hand-built settings pages or sheets.
pub(crate) fn check_settings_ui_boundary(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let prefix = "apps/bistre_app/lib/features/settings/";
    for rel in files {
        if !rel.starts_with(prefix) || !has_ext_ci(rel, "dart") {
            continue;
        }
        if rel == SCHEMA_SETTINGS_SHEET_PATH
            || LEGACY_SETTINGS_VIEW_ALLOWLIST.contains(&rel.as_str())
        {
            continue;
        }
        let is_new_handbuilt_file = rel.ends_with("_settings_view.dart")
            || rel.ends_with("_settings_page.dart")
            || rel.ends_with("_settings_sheet.dart");
        if is_new_handbuilt_file {
            findings.push(Finding::error(
                rel,
                1,
                "settings-ui-boundary",
                "adds a new hand-built settings page/view/sheet outside `SchemaSettingsSheet`.",
                "Project new settings through Rust settings schema + `SchemaSettingsSheet`.",
            ));
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        if let Some(re) = RE_SETTINGS_VIEW_CLASS.as_ref() {
            for (idx, line) in text.split('\n').enumerate() {
                if re.is_match(line) {
                    findings.push(Finding::error(
                        rel,
                        idx + 1,
                        "settings-ui-boundary",
                        "declares a hand-built SettingsView/SettingsPage/SettingsSheet outside `SchemaSettingsSheet`.",
                        "Use Rust settings schema projection + `SchemaSettingsSheet` instead.",
                    ));
                }
            }
        }
    }
}
