//! Parallel multi-threaded workspace file scanner, incremental cache aggregator,
//! in-process `syn` AST runner, and concurrent `--with-fmt` subprocess helper.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Instant;

use crate::guard::cache::{CachedFileEntry, GuardCache};
use crate::guard::fs_util::{file_stat_key, has_ext_ci, read_bytes_opt, sha256_hex};
use crate::guard::gates::code_gates::{
    check_error_silencing_file, check_process_spawn_and_mmap_file, check_rust_ffi_and_sqlite_file,
};
use crate::guard::gates::naming_gates::{scan_dart_ident_naming, scan_rust_ident_naming};
use crate::guard::gates::rust_perf_gates::check_rust_static_perf_slop_file;
use crate::guard::gates::sprawl_gates::has_dart_part_of;
use crate::guard::gates::test_hygiene::scan_test_hygiene_file;
use crate::guard::gates::test_retry_gates::check_test_retries_tautologies_and_shortcuts_file;
use crate::guard::policy_lock::is_policy_covered_file;
use crate::guard::ratchets::{FileRatchetMetrics, compute_file_sloc_fields};
use crate::guard::run_fmt_checks;
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::{EXACT_GENERATED_FILES, is_binary_rel, scan_single_file_bytes};
use crate::workspace_text_rules::TextPatterns;
use crate::{Finding, collect_file_mod_decls, is_integration_test_path, lint_parsed_file};

pub(crate) struct FileScanOutput {
    pub(crate) rel: String,
    pub(crate) cache_hit: bool,
    pub(crate) entry: Option<CachedFileEntry>,
    pub(crate) fresh_ast_hits: Option<(Vec<Finding>, Vec<Finding>)>,
}

pub(crate) struct AggregatedScan {
    pub(crate) next_cache: GuardCache,
    pub(crate) metrics: BTreeMap<String, FileRatchetMetrics>,
    pub(crate) raw_hygiene: BTreeMap<String, Vec<Finding>>,
    pub(crate) total_font_bytes: usize,
    pub(crate) folio_lines: usize,
    pub(crate) part_of_files: Vec<String>,
    pub(crate) mod_decls: BTreeMap<String, Vec<(String, bool)>>,
    pub(crate) cached_ast: BTreeMap<String, (Option<bool>, Vec<Finding>)>,
    pub(crate) fresh_ast_hits: BTreeMap<String, (Vec<Finding>, Vec<Finding>)>,
    pub(crate) prod_silencing: Vec<(String, Vec<Finding>)>,
    pub(crate) ident_naming: BTreeMap<String, Vec<Finding>>,
    pub(crate) cache_hits: usize,
}

pub(crate) fn execute_parallel_scan_and_fmt(
    repo_root: &Path,
    files: &[String],
    cache: &GuardCache,
    patterns: &TextPatterns,
    include_ast: bool,
    with_fmt: bool,
) -> (Vec<FileScanOutput>, Vec<Finding>, u128, u128) {
    let threads = std::thread::available_parallelism()
        .map_or(4, std::num::NonZeroUsize::get)
        .clamp(1, 16);
    let next_idx = AtomicUsize::new(0);
    let t_scan = Instant::now();
    let (mut outputs, fmt_findings, fmt_ms) = std::thread::scope(|scope| {
        let fmt_handle = with_fmt.then(|| {
            scope.spawn(|| {
                let tf = Instant::now();
                (run_fmt_checks(repo_root), tf.elapsed().as_millis())
            })
        });
        let mut workers = Vec::with_capacity(threads);
        for _ in 0..threads {
            workers.push(scope.spawn(|| {
                let mut local = Vec::new();
                loop {
                    let idx = next_idx.fetch_add(1, Ordering::Relaxed);
                    let Some(rel) = files.get(idx) else { break };
                    local.push(scan_one_workspace_file(
                        repo_root,
                        rel,
                        cache,
                        patterns,
                        include_ast,
                    ));
                }
                local
            }));
        }
        let mut all = Vec::with_capacity(files.len());
        for w in workers {
            if let Ok(chunk) = w.join() {
                all.extend(chunk);
            }
        }
        let (fmt_out, fmt_elapsed) = match fmt_handle {
            Some(h) => match h.join() {
                Ok(pair) => pair,
                Err(_) => (
                    vec![Finding::error(
                        "justfile",
                        1,
                        "fmt",
                        "formatter worker thread panicked during guard run.",
                        "Re-run `just guard --with-fmt` to diagnose formatter failure.",
                    )],
                    0,
                ),
            },
            None => (Vec::new(), 0),
        };
        (all, fmt_out, fmt_elapsed)
    });
    let parallel_ms = t_scan.elapsed().as_millis();
    outputs.sort_by(|a, b| a.rel.cmp(&b.rel));
    (outputs, fmt_findings, fmt_ms, parallel_ms)
}

pub(crate) fn aggregate_scan_outputs(
    outputs: Vec<FileScanOutput>,
    lock_sha: String,
    findings: &mut Vec<Finding>,
) -> AggregatedScan {
    let mut agg = AggregatedScan {
        next_cache: GuardCache::empty(lock_sha),
        metrics: BTreeMap::new(),
        raw_hygiene: BTreeMap::new(),
        total_font_bytes: 0,
        folio_lines: 0,
        part_of_files: Vec::new(),
        mod_decls: BTreeMap::new(),
        cached_ast: BTreeMap::new(),
        fresh_ast_hits: BTreeMap::new(),
        prod_silencing: Vec::new(),
        ident_naming: BTreeMap::new(),
        cache_hits: 0,
    };
    for item in outputs {
        if item.cache_hit {
            agg.cache_hits += 1;
        }
        if let Some(hit_pair) = item.fresh_ast_hits {
            agg.fresh_ast_hits.insert(item.rel.clone(), hit_pair);
        }
        let Some(entry) = item.entry else { continue };
        agg.total_font_bytes = agg.total_font_bytes.saturating_add(entry.font_bytes);
        agg.folio_lines = agg.folio_lines.saturating_add(entry.folio_lines);
        if entry.is_part_of {
            agg.part_of_files.push(item.rel.clone());
        }
        findings.extend(entry.single_file_findings.iter().cloned());
        if !entry.rust_prod_silencing.is_empty() {
            agg.prod_silencing
                .push((item.rel.clone(), entry.rust_prod_silencing.clone()));
        }
        for (k, v) in &entry.raw_hygiene_hits {
            agg.raw_hygiene
                .entry(k.clone())
                .or_default()
                .extend(v.iter().cloned());
        }
        if !entry.ast_mod_decls.is_empty() {
            agg.mod_decls
                .insert(item.rel.clone(), entry.ast_mod_decls.clone());
        }
        if entry.ast_is_test.is_some() {
            agg.cached_ast.insert(
                item.rel.clone(),
                (entry.ast_is_test, entry.ast_findings.clone()),
            );
        }
        if !entry.ident_naming_hits.is_empty() {
            agg.ident_naming
                .insert(item.rel.clone(), entry.ident_naming_hits.clone());
        }
        agg.metrics.insert(
            item.rel.clone(),
            FileRatchetMetrics {
                sha256: entry.sha256.clone(),
                sloc: entry.sloc,
                prod_sloc: entry.prod_sloc,
                is_barrel: entry.is_barrel,
            },
        );
        agg.next_cache.entries.insert(item.rel, entry);
    }
    agg
}

fn scan_one_workspace_file(
    repo_root: &Path,
    rel: &str,
    cache: &GuardCache,
    patterns: &TextPatterns,
    include_ast: bool,
) -> FileScanOutput {
    let full = repo_root.join(rel);
    let Some((size, mtime_nanos)) = file_stat_key(&full) else {
        return FileScanOutput {
            rel: rel.to_owned(),
            cache_hit: false,
            entry: None,
            fresh_ast_hits: None,
        };
    };
    if let Some(cached) = cache.lookup(rel, size, mtime_nanos) {
        return FileScanOutput {
            rel: rel.to_owned(),
            cache_hit: true,
            entry: Some(cached.clone()),
            fresh_ast_hits: None,
        };
    }
    if is_binary_rel(rel) {
        return scan_binary_file(&full, rel, size, mtime_nanos, patterns);
    }
    let Some(bytes) = read_bytes_opt(&full) else {
        return FileScanOutput {
            rel: rel.to_owned(),
            cache_hit: false,
            entry: None,
            fresh_ast_hits: None,
        };
    };
    scan_text_file(rel, size, mtime_nanos, &bytes, patterns, include_ast)
}

fn scan_binary_file(
    full: &Path,
    rel: &str,
    size: u64,
    mtime_nanos: u128,
    patterns: &TextPatterns,
) -> FileScanOutput {
    let mut findings = Vec::new();
    let len = usize::try_from(size).unwrap_or(usize::MAX);
    let font_bytes = scan_single_file_bytes(rel, None, len, patterns, &mut findings);
    let sha = is_policy_covered_file(rel)
        .then(|| read_bytes_opt(full).map(|b| sha256_hex(&b)))
        .flatten();
    FileScanOutput {
        rel: rel.to_owned(),
        cache_hit: false,
        entry: Some(CachedFileEntry {
            size,
            mtime_nanos,
            sha256: sha,
            sloc: None,
            prod_sloc: None,
            is_barrel: false,
            is_part_of: false,
            font_bytes,
            folio_lines: 0,
            single_file_findings: findings,
            rust_prod_silencing: Vec::new(),
            raw_hygiene_hits: BTreeMap::new(),
            ast_mod_decls: Vec::new(),
            ast_is_test: None,
            ast_findings: Vec::new(),
            ident_naming_hits: Vec::new(),
        }),
        fresh_ast_hits: None,
    }
}

fn scan_text_file(
    rel: &str,
    size: u64,
    mtime_nanos: u128,
    bytes: &[u8],
    patterns: &TextPatterns,
    include_ast: bool,
) -> FileScanOutput {
    let sha = is_policy_covered_file(rel).then(|| sha256_hex(bytes));
    let mut single_findings = Vec::new();
    let mut rust_prod_silencing = Vec::new();
    let mut raw_hits: BTreeMap<String, Vec<Finding>> = BTreeMap::new();
    let font_bytes = scan_single_file_bytes(
        rel,
        Some(bytes),
        bytes.len(),
        patterns,
        &mut single_findings,
    );
    let mut entry = CachedFileEntry {
        size,
        mtime_nanos,
        sha256: sha,
        sloc: None,
        prod_sloc: None,
        is_barrel: false,
        is_part_of: false,
        font_bytes,
        folio_lines: 0,
        single_file_findings: single_findings,
        rust_prod_silencing: Vec::new(),
        raw_hygiene_hits: BTreeMap::new(),
        ast_mod_decls: Vec::new(),
        ast_is_test: None,
        ast_findings: Vec::new(),
        ident_naming_hits: Vec::new(),
    };
    let mut fresh_ast_hits = None;

    if let Ok(text) = std::str::from_utf8(bytes) {
        let not_gen = !EXACT_GENERATED_FILES.contains(&rel);
        if (has_ext_ci(rel, "rs") || has_ext_ci(rel, "dart")) && not_gen {
            let (s, ps, barrel) = compute_file_sloc_fields(rel, text);
            entry.sloc = Some(s);
            entry.prod_sloc = ps;
            entry.is_barrel = barrel;
        }
        entry.is_part_of = has_dart_part_of(rel, text);
        if rel.starts_with("apps/bistre_app/lib/features/shell/controller/folio_controller")
            && has_ext_ci(rel, "dart")
        {
            entry.folio_lines = entry
                .sloc
                .unwrap_or_else(|| crate::guard::sloc::count_executable_sloc(text, false, false));
        }
        check_process_spawn_and_mmap_file(rel, text, &mut entry.single_file_findings);
        check_test_retries_tautologies_and_shortcuts_file(
            rel,
            text,
            &mut entry.single_file_findings,
        );
        scan_test_hygiene_file(rel, text, &mut raw_hits);
        if rel.starts_with("crates/") && has_ext_ci(rel, "rs") && not_gen {
            let prod = strip_rust_cfg_test_blocks(text);
            check_error_silencing_file(
                rel,
                text,
                &prod,
                &mut entry.single_file_findings,
                &mut rust_prod_silencing,
            );
            check_rust_ffi_and_sqlite_file(rel, text, &prod, &mut entry.single_file_findings);
            check_rust_static_perf_slop_file(rel, text, &prod, &mut raw_hits);
        }
        if has_ext_ci(rel, "dart") && not_gen && is_dart_ident_target(rel) {
            entry.ident_naming_hits = scan_dart_ident_naming(rel, text);
        }
        fresh_ast_hits = parse_ast_if_needed(rel, text, include_ast && not_gen, &mut entry);
    }
    entry.rust_prod_silencing = rust_prod_silencing;
    entry.raw_hygiene_hits = raw_hits;
    FileScanOutput {
        rel: rel.to_owned(),
        cache_hit: false,
        entry: Some(entry),
        fresh_ast_hits,
    }
}

fn is_dart_ident_target(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/") || rel.starts_with("tools/")
}

fn parse_ast_if_needed(
    rel: &str,
    text: &str,
    enabled: bool,
    entry: &mut CachedFileEntry,
) -> Option<(Vec<Finding>, Vec<Finding>)> {
    if !enabled
        || !has_ext_ci(rel, "rs")
        || (!rel.starts_with("crates/") && !rel.starts_with("tools/bistre-lint-ast/"))
    {
        return None;
    }
    match syn::parse_file(text) {
        Ok(ast) => {
            entry.ast_mod_decls = collect_file_mod_decls(rel, &ast);
            entry.ident_naming_hits = scan_rust_ident_naming(rel, &ast);
            let prod_hits = if is_integration_test_path(rel) {
                Vec::new()
            } else {
                lint_parsed_file(rel, text, &ast, false)
            };
            let test_hits = lint_parsed_file(rel, text, &ast, true);
            Some((prod_hits, test_hits))
        }
        Err(err) => {
            entry.single_file_findings.push(Finding::error(
                rel,
                err.span().start().line,
                "rust-parse-error",
                format!("Failed to parse Rust file: {err}"),
                "Fix the Rust syntax error before running `bistre-lint-ast`.",
            ));
            None
        }
    }
}
