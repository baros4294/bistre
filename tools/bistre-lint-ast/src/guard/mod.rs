//! Unified native multi-threaded `bistre-guard` + `bistre-lint-ast` engine.
//!
//! Runs policy-lock SHA-256 verification, monotonic ratchets, single-pass text/encoding/secrets/
//! hygiene/perf/test-hygiene scans, in-process `syn` AST linting, doc/manifest/workflow/i18n
//! gates, and optional concurrent `--with-fmt` checks with incremental caching.

pub(crate) mod ast_runner;
pub(crate) mod cache;
pub(crate) mod cli;
pub(crate) mod fs_util;
pub(crate) mod gates;
pub(crate) mod policy_lock;
pub(crate) mod policy_rehash;
pub(crate) mod pre_commit;
pub(crate) mod pre_commit_checks;
pub(crate) mod ratchets;
pub(crate) mod scanner;
pub(crate) mod sloc;
pub(crate) mod source_scanner;
pub(crate) mod terminal_cards;
pub(crate) mod terminal_tokens;
pub(crate) mod terminal_ui;

#[cfg(test)]
mod guard_code_gates_tests;
#[cfg(test)]
mod guard_precommit_tests;
#[cfg(test)]
mod guard_spec_parity_extended_tests;
#[cfg(test)]
mod guard_spec_parity_tests;
#[cfg(test)]
mod guard_tests;
#[cfg(test)]
mod guard_workspace_gates_tests;

pub use crate::guard::cli::run_guard_cli;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Instant;

use serde::Serialize;

use crate::Finding;
use crate::guard::ast_runner::{resolve_cfg_test_targets, run_in_process_rust_ast};
use crate::guard::cache::GuardCache;
use crate::guard::fs_util::{list_workspace_files, run_cli_command};
use crate::guard::gates::clean_sheet_gates::check_clean_sheet_guards;
use crate::guard::gates::doc_indexes::check_doc_paths_and_indexes;
use crate::guard::gates::doc_links::{check_doc_budgets, check_markdown_links_and_anchors};
use crate::guard::gates::i18n_catalog::check_i18n_in_guard;
use crate::guard::gates::manifest_gates::{
    check_renderer_security_and_handoffs, check_workspace_manifest_hygiene,
};
use crate::guard::gates::naming_gates::{apply_ident_naming_allowlist, check_file_names_with_lock};
use crate::guard::gates::spec_parity::check_spec_parity;
use crate::guard::gates::sprawl_gates::check_cross_file_code_gates;
use crate::guard::gates::test_pyramid::check_flutter_pyramid_and_shards;
use crate::guard::gates::version_gates::check_toolchain_and_version_sync;
use crate::guard::gates::workflow_gates::check_workflow_security;
use crate::guard::policy_lock::{
    MAX_TOTAL_FONT_BYTES, POLICY_LOCK_REL_PATH, PolicyLockData, check_generated_file_headers,
    check_policy_lock, load_policy_lock,
};
use crate::guard::ratchets::check_monotonic_ratchets;
use crate::guard::scanner::{
    AggregatedScan, aggregate_scan_outputs, execute_parallel_scan_and_fmt,
};
use crate::workspace_text_rules::TextPatterns;

pub(crate) const FLAG_POLICY_LOCK: u16 = 1 << 0;
pub(crate) const FLAG_RUST_AST: u16 = 1 << 1;
pub(crate) const FLAG_I18N: u16 = 1 << 2;
pub(crate) const FLAG_WITH_FMT: u16 = 1 << 3;
pub(crate) const FLAG_USE_CACHE: u16 = 1 << 4;
pub(crate) const FLAG_JSONL: u16 = 1 << 5;
pub(crate) const FLAG_JSON: u16 = 1 << 6;
pub(crate) const FLAG_GH_ANNOTATIONS: u16 = 1 << 7;
pub(crate) const FLAG_TIMINGS: u16 = 1 << 8;
pub(crate) const FLAG_VERBOSE: u16 = 1 << 9;
pub(crate) const FLAG_POLICY_VERIFY_ONLY: u16 = 1 << 10;
pub(crate) const FLAG_I18N_ONLY: u16 = 1 << 11;
pub(crate) const FLAG_PRE_COMMIT: u16 = 1 << 12;
pub(crate) const FLAG_POLICY_REHASH: u16 = 1 << 13;

/// Configuration for running native repository guards.
#[derive(Debug, Clone)]
pub struct GuardOptions {
    pub repo_root: PathBuf,
    pub summary_file: Option<PathBuf>,
    pub sloc_paths: Vec<String>,
    pub(crate) flags: u16,
}

impl GuardOptions {
    #[must_use]
    pub fn defaults(repo_root: PathBuf) -> Self {
        Self {
            repo_root,
            summary_file: None,
            sloc_paths: Vec::new(),
            flags: FLAG_POLICY_LOCK | FLAG_RUST_AST | FLAG_I18N | FLAG_USE_CACHE,
        }
    }

    pub(crate) fn has(&self, mask: u16) -> bool {
        (self.flags & mask) != 0
    }

    pub(crate) fn set(&mut self, mask: u16, value: bool) {
        if value {
            self.flags |= mask;
        } else {
            self.flags &= !mask;
        }
    }
}

/// Phase-by-phase timing breakdown in milliseconds (`--timings`).
#[derive(Debug, Clone, Default, Serialize)]
pub struct PhaseTimings {
    pub list_files_ms: u128,
    pub parallel_scan_ms: u128,
    pub policy_and_ratchets_ms: u128,
    pub cross_file_gates_ms: u128,
    pub i18n_ms: u128,
    pub rust_ast_ms: u128,
    pub fmt_ms: u128,
    pub total_ms: u128,
    pub files_scanned: usize,
    pub cache_hits: usize,
}

/// Complete report from [`run_repo_guards`].
#[derive(Debug, Clone, Serialize)]
pub struct GuardReport {
    pub passed: bool,
    pub elapsed_ms: u128,
    pub findings: Vec<Finding>,
    pub infos: Vec<String>,
    pub timings: PhaseTimings,
}

/// Runs the complete native repository guard suite and returns structured findings & timings.
#[must_use]
pub fn run_repo_guards(opts: &GuardOptions) -> GuardReport {
    let total_start = Instant::now();
    let mut timings = PhaseTimings::default();
    let mut findings = Vec::new();
    let mut infos = Vec::new();

    let t_list = Instant::now();
    let files = list_workspace_files(&opts.repo_root);
    timings.list_files_ms = t_list.elapsed().as_millis();
    timings.files_scanned = files.len();

    let (lock_data, lock_sha) = load_policy_lock(&opts.repo_root);
    let prev_cache = if opts.has(FLAG_USE_CACHE) {
        GuardCache::load(&opts.repo_root, &lock_sha)
    } else {
        GuardCache::empty(lock_sha.clone())
    };
    let patterns = TextPatterns::new();
    let (outputs, fmt_findings, fmt_ms, parallel_ms) = execute_parallel_scan_and_fmt(
        &opts.repo_root,
        &files,
        &prev_cache,
        &patterns,
        opts.has(FLAG_RUST_AST),
        opts.has(FLAG_WITH_FMT),
    );
    timings.parallel_scan_ms = parallel_ms;
    timings.fmt_ms = fmt_ms;

    let mut agg = aggregate_scan_outputs(outputs, lock_sha, &mut findings);
    timings.cache_hits = agg.cache_hits;
    let mut ctx = PostScanCtx {
        timings: &mut timings,
        findings: &mut findings,
        infos: &mut infos,
    };
    run_post_scan_phases(opts, &files, lock_data.as_ref(), &mut agg, &mut ctx);
    findings.extend(fmt_findings);

    if opts.has(FLAG_USE_CACHE) {
        agg.next_cache.save(&opts.repo_root);
    }
    findings.sort_by(|a, b| {
        (&a.file, a.line, &a.rule, &a.message).cmp(&(&b.file, b.line, &b.rule, &b.message))
    });
    timings.total_ms = total_start.elapsed().as_millis();
    GuardReport {
        passed: findings.is_empty(),
        elapsed_ms: timings.total_ms,
        findings,
        infos,
        timings,
    }
}

struct PostScanCtx<'a> {
    timings: &'a mut PhaseTimings,
    findings: &'a mut Vec<Finding>,
    infos: &'a mut Vec<String>,
}

fn run_post_scan_phases(
    opts: &GuardOptions,
    files: &[String],
    lock: Option<&PolicyLockData>,
    agg: &mut AggregatedScan,
    ctx: &mut PostScanCtx<'_>,
) {
    let cfg_test_targets = resolve_cfg_test_targets(&agg.mod_decls);
    for (rel, hits) in &agg.prod_silencing {
        if !cfg_test_targets.contains(rel) {
            ctx.findings.extend(hits.iter().cloned());
        }
    }
    if agg.total_font_bytes > MAX_TOTAL_FONT_BYTES {
        ctx.findings.push(Finding::error(
            "apps/bistre_app/assets/fonts/",
            1,
            "font-budget",
            format!(
                "apps/bistre_app/assets/fonts/ totals {} bytes (> {MAX_TOTAL_FONT_BYTES} cap).",
                agg.total_font_bytes
            ),
            "Keep bundled font files under the 2 MiB budget.",
        ));
    }
    apply_legacy_hygiene_allowlist(files, &agg.raw_hygiene, lock, ctx.findings, ctx.infos);
    apply_ident_naming_allowlist(files, &agg.ident_naming, lock, ctx.findings, ctx.infos);

    let t_policy = Instant::now();
    if opts.has(FLAG_POLICY_LOCK) {
        check_policy_lock(&opts.repo_root, files, lock, &agg.metrics, ctx.findings);
    }
    check_monotonic_ratchets(files, lock, &agg.metrics, ctx.findings, ctx.infos);
    check_generated_file_headers(&opts.repo_root, files, ctx.findings);
    ctx.timings.policy_and_ratchets_ms = t_policy.elapsed().as_millis();

    let (cross_res, cross_ms, i18n_res, i18n_ms) = run_cross_and_i18n_gates(opts, files, lock, agg);
    ctx.findings.extend(cross_res);
    ctx.timings.cross_file_gates_ms = cross_ms;
    ctx.findings.extend(i18n_res);
    ctx.timings.i18n_ms = i18n_ms;

    let t_ast = Instant::now();
    if opts.has(FLAG_RUST_AST) {
        let ast_infos = run_in_process_rust_ast(
            &opts.repo_root,
            files,
            &cfg_test_targets,
            agg,
            lock,
            ctx.findings,
        );
        ctx.infos.extend(ast_infos);
    }
    ctx.timings.rust_ast_ms = t_ast.elapsed().as_millis();
}

fn run_cross_and_i18n_gates(
    opts: &GuardOptions,
    files: &[String],
    lock: Option<&PolicyLockData>,
    agg: &AggregatedScan,
) -> (Vec<Finding>, u128, Vec<Finding>, u128) {
    std::thread::scope(|scope| {
        let i18n_h = opts.has(FLAG_I18N).then(|| {
            scope.spawn(|| {
                let t = Instant::now();
                let mut out = Vec::new();
                check_i18n_in_guard(&opts.repo_root, &mut out);
                (out, t.elapsed().as_millis())
            })
        });
        let doc_h = scope.spawn(|| {
            let mut out = Vec::new();
            let max_docs = lock.and_then(|l| l.ratchets.get("max_docs_total_bytes").copied());
            check_doc_budgets(&opts.repo_root, files, max_docs, &mut out);
            check_markdown_links_and_anchors(&opts.repo_root, files, &mut out);
            check_doc_paths_and_indexes(&opts.repo_root, files, &mut out);
            check_spec_parity(&opts.repo_root, files, &mut out);
            out
        });
        let t_cross = Instant::now();
        let mut cross_out = Vec::new();
        check_cross_file_code_gates(
            &opts.repo_root,
            files,
            agg.folio_lines,
            &agg.part_of_files,
            &mut cross_out,
        );
        check_flutter_pyramid_and_shards(&opts.repo_root, files, &mut cross_out);
        check_file_names_with_lock(files, lock, &mut cross_out);
        check_workspace_manifest_hygiene(&opts.repo_root, &mut cross_out);
        check_toolchain_and_version_sync(&opts.repo_root, &mut cross_out);
        check_renderer_security_and_handoffs(&opts.repo_root, files, &mut cross_out);
        check_workflow_security(&opts.repo_root, &mut cross_out);
        check_clean_sheet_guards(&opts.repo_root, files, lock, &mut cross_out);
        if let Ok(doc_out) = doc_h.join() {
            cross_out.extend(doc_out);
        }
        let c_ms = t_cross.elapsed().as_millis();
        let (i_out, i_ms) = match i18n_h {
            Some(h) => match h.join() {
                Ok(pair) => pair,
                Err(_) => (
                    vec![Finding::error(
                        "l10n/catalog",
                        1,
                        "i18n",
                        "i18n validation thread panicked during guard run.",
                        "Re-run `just i18n-check` to inspect catalog failure.",
                    )],
                    0,
                ),
            },
            None => (Vec::new(), 0),
        };
        (cross_out, c_ms, i_out, i_ms)
    })
}

fn apply_legacy_hygiene_allowlist(
    files: &[String],
    raw_hits: &BTreeMap<String, Vec<Finding>>,
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
    infos: &mut Vec<String>,
) {
    for (key, list) in raw_hits {
        let cap = lock
            .and_then(|l| l.legacy_hygiene_allowlist.get(key).copied())
            .unwrap_or(0);
        if list.len() > cap {
            findings.extend(list.iter().skip(cap).cloned());
        }
    }
    let Some(lock) = lock else {
        return;
    };
    let tracked: std::collections::BTreeSet<&str> = files.iter().map(String::as_str).collect();
    for (key, &cap) in &lock.legacy_hygiene_allowlist {
        let rel = key.split("::").next().unwrap_or(key.as_str());
        if !tracked.contains(rel) {
            findings.push(Finding::error(
                POLICY_LOCK_REL_PATH,
                1,
                "legacy-hygiene-stale",
                format!(
                    "legacy_hygiene_allowlist entry `{key}` references removed or untracked file `{rel}`."
                ),
                "Prune stale legacy_hygiene_allowlist entries via `just policy-rehash`.",
            ));
            continue;
        }
        let actual = raw_hits.get(key).map_or(0, Vec::len);
        if actual < cap {
            infos.push(format!(
                "INFO: [legacy-hygiene-stale] {POLICY_LOCK_REL_PATH}:1 legacy_hygiene_allowlist `{key}` improved ({actual} < cap {cap}); tighten via `just policy-rehash`."
            ));
        }
    }
}

pub(crate) fn run_fmt_checks(repo_root: &Path) -> Vec<Finding> {
    let (rust_res, dart_res) = std::thread::scope(|scope| {
        let r =
            scope.spawn(|| run_cli_command("cargo", &["fmt", "--all", "--", "--check"], repo_root));
        let d = scope.spawn(|| {
            run_cli_command(
                "dart",
                &[
                    "format",
                    "--output=none",
                    "--set-exit-if-changed",
                    "apps/bistre_app/lib",
                    "apps/bistre_app/test",
                    "apps/bistre_app/hook",
                    "tools/bistre_lints",
                    "tools/bistre_i18n",
                    "tools/bistre_guard",
                ],
                repo_root,
            )
        });
        (r.join(), d.join())
    });
    let mut out = Vec::new();
    if !matches!(rust_res, Ok(Ok(ref o)) if o.status.success()) {
        out.push(Finding::error(
            "Cargo.toml",
            1,
            "fmt",
            "Rust workspace has unformatted files (`cargo fmt --all -- --check` failed).",
            "Run `just fmt` (`cargo fmt --all`); never pack lines to stay under SLOC caps.",
        ));
    }
    if !matches!(dart_res, Ok(Ok(ref o)) if o.status.success()) {
        out.push(Finding::error(
            "apps/bistre_app/pubspec.yaml",
            1,
            "fmt",
            "Dart workspace has unformatted files (`dart format --output=none --set-exit-if-changed` failed).",
            "Run `just fmt` (`dart format`); never pack expressions onto long lines to dodge SLOC caps.",
        ));
    }
    out
}
