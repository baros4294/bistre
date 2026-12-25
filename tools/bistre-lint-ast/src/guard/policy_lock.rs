//! Policy lockfile SHA-256 verification, compiled numeric ratchets, generated-file header checks,
//! and `--sloc` reporting.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::Deserialize;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, read_bytes_opt, read_string_opt, sha256_hex};
use crate::guard::ratchets::FileRatchetMetrics;
use crate::guard::sloc::{
    count_executable_sloc, is_rust_crate_root_barrel_path, is_test_source_path,
};
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::EXACT_GENERATED_FILES;

pub(crate) const POLICY_LOCK_REL_PATH: &str = ".guard/policy.lock.json";
pub(crate) const MAX_FILES_PER_DIR: usize = 25;
pub(crate) const MAX_FILE_SLOC: usize = 450;
pub(crate) const MIN_SPLINTER_SLOC: usize = 30;
pub(crate) const MIN_SINGLE_TEST_ASSERTIONS: usize = 1;
pub(crate) const MAX_SINGLE_TEST_SLOC: usize = 100;
pub(crate) const MAX_SINGLE_TEST_ASSERTIONS: usize = 20;
pub(crate) const MAX_DOCS_TOTAL_BYTES: usize = 440_000;
pub(crate) const MAX_AGENTS_LINES: usize = 70;
pub(crate) const MAX_AGENTS_BYTES: usize = 7000;
pub(crate) const MAX_AGENTS_INVARIANTS: usize = 10;
pub(crate) const MAX_SESSION_STATE_LINES: usize = 65;
pub(crate) const MAX_SESSION_STATE_BYTES: usize = 6500;
pub(crate) const MAX_CARGO_LOCK_PACKAGES: usize = 380;
pub(crate) const MAX_DUPLICATE_CARGO_CRATES: usize = 18;
pub(crate) const MAX_FOLIO_CONTROLLER_LINES: usize = 8100;
pub(crate) const MAX_ENGINE_CLIENT_METHODS: usize = 160;
pub(crate) const MAX_FLUTTER_TEST_SUITE_RUNTIME_MS: usize = 10_000;
pub(crate) const MIN_FLUTTER_TEST_ASSERTIONS_PER_100_SLOC: usize = 3;
pub(crate) const MAX_FAKE_GATEWAY_BYTES: usize = 12_000;
pub(crate) const MAX_GOLDEN_BASELINES: usize = 96;
pub(crate) const MAX_TRACKED_FILE_BYTES: usize = 1024 * 1024;
pub(crate) const MAX_TOTAL_FONT_BYTES: usize = 2 * 1024 * 1024;
pub(crate) const MAX_FILE_NAME_LEN: usize = 38;
pub(crate) const MAX_FILE_NAME_SEGMENTS: usize = 4;
pub(crate) const MAX_IDENT_LEN: usize = 50;
pub(crate) const MAX_IDENT_SEGMENTS: usize = 6;

pub(crate) const ROOT_MD_ALLOWLIST: &[&str] = &[
    "AGENTS.md",
    "CHANGELOG.md",
    "CODE_OF_CONDUCT.md",
    "CONTRIBUTING.md",
    "README.md",
    "SECURITY.md",
    "SOUL.md",
    "THIRD_PARTY_NOTICES.md",
];

const POLICY_EXACT_FILES: &[&str] = &[
    "analysis_options.yaml",
    "apps/bistre_app/analysis_options.yaml",
    "clippy.toml",
    "deny.toml",
    "justfile",
];

const POLICY_COVERED_PREFIXES: &[&str] = &[".githooks/", ".github/codeql/"];

pub(crate) const RATCHETED_SUBSYSTEMS: &[&str] = &[
    "crates/bistre-core",
    "crates/bistre-storage",
    "crates/bistre-daemon",
    "apps/bistre_app/lib",
];

pub(crate) const REQUIRED_BANNED_LEGACY_SYMBOLS: &[&str] = &[
    "CompactionFrontier",
    "bench_grounding_and_compaction_scaling",
];

/// Parsed `.guard/policy.lock.json` document.
#[derive(Debug, Clone, Default, Deserialize)]
pub(crate) struct PolicyLockData {
    #[serde(default)]
    pub(crate) ratchets: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) dir_file_count_allowlist: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) subsystem_sloc_ratchets: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) splinter_file_allowlist: BTreeSet<String>,
    #[serde(default)]
    pub(crate) file_lines_allowlist: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) pre_2b_ast_allowlist: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) legacy_hygiene_allowlist: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) legacy_file_name_allowlist: BTreeSet<String>,
    #[serde(default)]
    pub(crate) legacy_ident_naming_allowlist: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) clippy_complexity_baseline: BTreeMap<String, usize>,
    #[serde(default)]
    pub(crate) banned_legacy_symbols: Option<BTreeSet<String>>,
    #[serde(default)]
    pub(crate) files: BTreeMap<String, String>,
}

pub(crate) fn compiled_numeric_ratchets() -> [(&'static str, usize); 25] {
    [
        ("max_cargo_lock_packages", MAX_CARGO_LOCK_PACKAGES),
        ("max_duplicate_cargo_crates", MAX_DUPLICATE_CARGO_CRATES),
        ("max_folio_controller_lines", MAX_FOLIO_CONTROLLER_LINES),
        ("max_engine_client_methods", MAX_ENGINE_CLIENT_METHODS),
        ("max_files_per_dir", MAX_FILES_PER_DIR),
        ("max_file_lines", MAX_FILE_SLOC),
        ("min_single_test_assertions", MIN_SINGLE_TEST_ASSERTIONS),
        ("max_single_test_sloc", MAX_SINGLE_TEST_SLOC),
        ("max_single_test_assertions", MAX_SINGLE_TEST_ASSERTIONS),
        ("max_agents_lines", MAX_AGENTS_LINES),
        ("max_agents_bytes", MAX_AGENTS_BYTES),
        ("max_agents_invariants", MAX_AGENTS_INVARIANTS),
        ("max_session_state_lines", MAX_SESSION_STATE_LINES),
        ("max_session_state_bytes", MAX_SESSION_STATE_BYTES),
        ("max_docs_total_bytes", MAX_DOCS_TOTAL_BYTES),
        (
            "max_flutter_test_suite_runtime_ms",
            MAX_FLUTTER_TEST_SUITE_RUNTIME_MS,
        ),
        (
            "min_flutter_test_assertions_per_100_sloc",
            MIN_FLUTTER_TEST_ASSERTIONS_PER_100_SLOC,
        ),
        ("max_fake_gateway_bytes", MAX_FAKE_GATEWAY_BYTES),
        ("max_golden_baselines", MAX_GOLDEN_BASELINES),
        ("max_tracked_file_bytes", MAX_TRACKED_FILE_BYTES),
        ("max_total_font_bytes", MAX_TOTAL_FONT_BYTES),
        ("max_file_name_len", MAX_FILE_NAME_LEN),
        ("max_file_name_segments", MAX_FILE_NAME_SEGMENTS),
        ("max_ident_len", MAX_IDENT_LEN),
        ("max_ident_segments", MAX_IDENT_SEGMENTS),
    ]
}

pub(crate) fn is_policy_covered_file(rel: &str) -> bool {
    POLICY_EXACT_FILES.contains(&rel)
        || POLICY_COVERED_PREFIXES
            .iter()
            .any(|prefix| rel.starts_with(prefix))
}

pub(crate) fn parse_policy_lock_bytes(bytes: &[u8]) -> Option<PolicyLockData> {
    match serde_json::from_slice::<PolicyLockData>(bytes) {
        Ok(lock) => Some(lock),
        Err(_) => None,
    }
}

pub(crate) fn load_policy_lock(repo_root: &Path) -> (Option<PolicyLockData>, String) {
    let Some(bytes) = read_bytes_opt(&repo_root.join(POLICY_LOCK_REL_PATH)) else {
        return (None, String::new());
    };
    let hash = sha256_hex(&bytes);
    (parse_policy_lock_bytes(&bytes), hash)
}

/// Fail-closed verification of `.guard/policy.lock.json` SHA-256 hashes and numeric ratchets.
pub(crate) fn check_policy_lock(
    repo_root: &Path,
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    findings: &mut Vec<Finding>,
) {
    check_policy_lock_mode(repo_root, files, lock, metrics, true, findings);
}

/// Policy lock verification with configurable disk fallback (disabled in `--pre-commit`).
pub(crate) fn check_policy_lock_mode(
    repo_root: &Path,
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    allow_disk_fallback: bool,
    findings: &mut Vec<Finding>,
) {
    let Some(lock) = lock else {
        findings.push(Finding::error(
            POLICY_LOCK_REL_PATH,
            1,
            "policy-lock",
            format!("{POLICY_LOCK_REL_PATH}:1 missing or invalid JSON; run `just policy-rehash`."),
            "Revert unauthorized edits or run `just policy-rehash`.",
        ));
        return;
    };

    let covered: Vec<&str> = files
        .iter()
        .map(String::as_str)
        .filter(|rel| is_policy_covered_file(rel))
        .collect();
    let covered_set: BTreeSet<&str> = covered.iter().copied().collect();

    for rel in &covered {
        let Some(expected) = lock.files.get(*rel).filter(|h| h.len() == 64) else {
            findings.push(Finding::error(
                rel,
                1,
                "policy-lock",
                format!("policy-protected file is not locked in {POLICY_LOCK_REL_PATH}."),
                "Revert unauthorized policy file additions or update via `just policy-rehash`.",
            ));
            continue;
        };
        let actual = if allow_disk_fallback {
            // Always hash policy-locked files live from disk (never trust mtime-cached digests).
            read_bytes_opt(&repo_root.join(rel)).map(|b| sha256_hex(&b))
        } else {
            metrics.get(*rel).and_then(|m| m.sha256.clone())
        };
        let Some(actual_hash) = actual else {
            findings.push(Finding::error(
                rel,
                1,
                "policy-lock",
                "could not read policy-protected file.",
                "Ensure the file exists and is readable.",
            ));
            continue;
        };
        if actual_hash != *expected {
            findings.push(Finding::error(
                rel,
                1,
                "policy-lock",
                format!(
                    "SHA-256 mismatch against {POLICY_LOCK_REL_PATH} (run `just policy-rehash` after intentional policy updates)."
                ),
                "Revert unauthorized guard/lint/hook/config edits or run `just policy-rehash`.",
            ));
        }
    }

    check_locked_deletions_and_ratchets(lock, &covered_set, findings);
}

fn check_locked_deletions_and_ratchets(
    lock: &PolicyLockData,
    covered_set: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    for locked_rel in lock.files.keys() {
        if !covered_set.contains(locked_rel.as_str()) {
            findings.push(Finding::error(
                locked_rel,
                1,
                "policy-lock",
                "locked policy file was deleted or is missing from workspace.",
                "Restore the deleted policy file or run `just policy-rehash`.",
            ));
        }
    }

    for (key, expected_val) in compiled_numeric_ratchets() {
        let locked_val = lock.ratchets.get(key).copied();
        if locked_val != Some(expected_val) {
            findings.push(Finding::error(
                POLICY_LOCK_REL_PATH,
                1,
                "policy-lock",
                format!(
                    "ratchet `{key}` ({locked_val:?}) disagrees with guard constant ({expected_val})."
                ),
                "Align ratchet constant with `.guard/policy.lock.json` via `just policy-rehash`.",
            ));
        }
    }

    if let Some(ref banned) = lock.banned_legacy_symbols {
        for &sym in REQUIRED_BANNED_LEGACY_SYMBOLS {
            if !banned.contains(sym) {
                findings.push(Finding::error(
                    POLICY_LOCK_REL_PATH,
                    1,
                    "policy-lock",
                    format!("banned_legacy_symbols is missing required legacy symbol `{sym}`."),
                    "Restore required banned_legacy_symbols entries via `just policy-rehash`.",
                ));
            }
        }
    }
}

/// Verifies every present exact generated file carries an official generator banner.
pub(crate) fn check_generated_file_headers(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let present: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    for &rel in EXACT_GENERATED_FILES {
        if !present.contains(rel) {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        check_generated_header_text(rel, &text, findings);
    }
}

/// Verifies generated-file header banners directly on in-memory staged blob bytes.
pub(crate) fn check_generated_file_headers_from_blobs(
    blobs: &BTreeMap<String, Vec<u8>>,
    staged: &[String],
    findings: &mut Vec<Finding>,
) {
    let staged_set: BTreeSet<&str> = staged.iter().map(String::as_str).collect();
    for &rel in EXACT_GENERATED_FILES {
        if !staged_set.contains(rel) {
            continue;
        }
        let Some(bytes) = blobs.get(rel) else {
            continue;
        };
        let text = String::from_utf8_lossy(bytes);
        check_generated_header_text(rel, &text, findings);
    }
}

fn check_generated_header_text(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let head: String = text.chars().take(240).collect();
    if !head.contains("GENERATED CODE") && !head.contains("This file is automatically generated") {
        findings.push(Finding::error(
            rel,
            1,
            "generated-integrity",
            "allowlisted generated file is missing its official generator header.",
            "Regenerate with `just codegen-frb` or `just i18n-gen`; never hand-edit generated files.",
        ));
    }
}

/// Computes `--sloc <paths...>` report lines and returns `true` when any path is missing or over cap.
pub(crate) fn run_sloc_report(repo_root: &Path, raw_paths: &[String]) -> (Vec<String>, bool) {
    let (lock, _) = load_policy_lock(repo_root);
    let root_prefix = format!("{}/", repo_root.to_string_lossy().replace('\\', "/"));
    let mut lines = Vec::new();
    let mut any_bad = false;
    for raw in raw_paths {
        let norm = raw.replace('\\', "/");
        let rel = norm
            .strip_prefix(&root_prefix)
            .or_else(|| norm.strip_prefix("./"))
            .unwrap_or(&norm);
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            any_bad = true;
            lines.push(format!("MISSING {rel}"));
            continue;
        };
        let is_rs = has_ext_ci(rel, "rs");
        let crate_root = is_rust_crate_root_barrel_path(rel);
        if is_test_source_path(rel) {
            let sloc = count_executable_sloc(&text, is_rs, crate_root);
            lines.push(format!(
                "OK   {rel}: {sloc} SLOC (test file; per-test bounds apply)"
            ));
            continue;
        }
        let allow_cap = lock
            .as_ref()
            .and_then(|l| l.file_lines_allowlist.get(rel).copied());
        let sloc = if is_rs {
            let prod = strip_rust_cfg_test_blocks(&text);
            count_executable_sloc(&prod, true, crate_root)
        } else {
            count_executable_sloc(&text, false, false)
        };
        let effective = allow_cap.unwrap_or(MAX_FILE_SLOC);
        let over = sloc > effective;
        if over {
            any_bad = true;
        }
        let status = if over { "OVER" } else { "OK  " };
        let cap_desc = match allow_cap {
            Some(c) => format!("allowlist cap {c} (default {MAX_FILE_SLOC})"),
            None => format!("limit {MAX_FILE_SLOC}"),
        };
        let delta = if effective >= sloc {
            format!("+{} headroom", effective - sloc)
        } else {
            format!("{} over", sloc - effective)
        };
        lines.push(format!(
            "{status} {rel}: {sloc} SLOC vs {cap_desc} ({delta})"
        ));
    }
    (lines, any_bad)
}
