//! Fast (<3s) staged-blob pre-commit verifier (`bistre-lint-ast --pre-commit`).
//!
//! Inspects ONLY staged git index blobs via `git cat-file --batch` (`:<path>`),
//! never reading dirty working-tree files.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Write as _};
use std::path::Path;
use std::time::Instant;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, run_cli_command, run_cli_command_with_stdin, sha256_hex};
use crate::guard::gates::naming_gates::check_staged_file_names;
use crate::guard::policy_lock::{
    POLICY_LOCK_REL_PATH, check_generated_file_headers_from_blobs, check_policy_lock_mode,
    is_policy_covered_file, parse_policy_lock_bytes,
};
use crate::guard::pre_commit_checks::{
    resolve_staged_cfg_test_targets, run_staged_fmt_checks, run_staged_rust_ast,
    scan_staged_blobs_hygiene,
};
use crate::guard::ratchets::{
    FileRatchetMetrics, check_monotonic_ratchets_filtered, compute_file_sloc_fields,
};
use crate::guard::terminal_cards::render_diagnostic_card;
use crate::guard::terminal_ui::{
    CheckRow, CheckStatus, DEFAULT_MAX_VIOLATIONS, TerminalCapabilities, TerminalStyle,
    render_check_row, render_verdict,
};
use crate::guard::{FLAG_JSONL, FLAG_VERBOSE, GuardOptions};
use crate::workspace_scan::EXACT_GENERATED_FILES;

/// CLI entrypoint for `bistre-lint-ast --pre-commit`.
pub(crate) fn run_pre_commit_mode(opts: &GuardOptions) -> Result<usize, String> {
    let start = Instant::now();
    let staged = list_staged_files(&opts.repo_root)?;
    let staged_deleted = list_staged_deleted_files(&opts.repo_root)?;
    if staged.is_empty() && staged_deleted.is_empty() {
        if !opts.has(FLAG_JSONL) {
            let mut out = io::stdout().lock();
            writeln!(out, "OK: pre-commit (no staged files).")
                .map_err(|e| format!("stdout write failed: {e}"))?;
        }
        return Ok(0);
    }

    let findings =
        run_pre_commit_on_staged_with_deletions(&opts.repo_root, &staged, &staged_deleted)?;
    let elapsed_ms = start.elapsed().as_millis();
    emit_pre_commit_result(
        opts,
        staged.len(),
        staged_deleted.len(),
        &findings,
        elapsed_ms,
    )?;
    Ok(usize::from(!findings.is_empty()))
}

/// Runs all staged-blob pre-commit checks against `repo_root` for `staged` paths.
#[cfg(test)]
pub(crate) fn run_pre_commit_on_staged(
    repo_root: &Path,
    staged: &[String],
) -> Result<Vec<Finding>, String> {
    let staged_deleted = list_staged_deleted_files(repo_root)?;
    run_pre_commit_on_staged_with_deletions(repo_root, staged, &staged_deleted)
}

/// Runs all staged-blob pre-commit checks including explicitly staged deletions.
pub(crate) fn run_pre_commit_on_staged_with_deletions(
    repo_root: &Path,
    staged: &[String],
    staged_deleted: &[String],
) -> Result<Vec<Finding>, String> {
    let index_files = list_index_files(repo_root)?;
    let touches_policy = staged
        .iter()
        .chain(staged_deleted.iter())
        .any(|p| p == POLICY_LOCK_REL_PATH || is_policy_covered_file(p));
    let staged_rs: Vec<String> = staged
        .iter()
        .filter(|rel| has_ext_ci(rel, "rs") && !EXACT_GENERATED_FILES.contains(&rel.as_str()))
        .cloned()
        .collect();
    let staged_dart: Vec<String> = staged
        .iter()
        .filter(|rel| has_ext_ci(rel, "dart") && !EXACT_GENERATED_FILES.contains(&rel.as_str()))
        .cloned()
        .collect();
    let touched_crates = collect_touched_crates(&staged_rs);

    let needed = collect_needed_blobs(staged, &index_files, touches_policy, &touched_crates);
    let blobs = read_staged_blobs_batch(repo_root, &needed)?;
    let lock = blobs
        .get(POLICY_LOCK_REL_PATH)
        .and_then(|bytes| parse_policy_lock_bytes(bytes));
    let metrics = build_staged_metrics(staged, &index_files, &blobs, touches_policy);

    let mut findings = Vec::new();
    let mut infos = Vec::new();
    if touches_policy {
        check_policy_lock_mode(
            repo_root,
            &index_files,
            lock.as_ref(),
            &metrics,
            false,
            &mut findings,
        );
    }
    let staged_set: BTreeSet<&str> = staged.iter().map(String::as_str).collect();
    check_monotonic_ratchets_filtered(
        &index_files,
        lock.as_ref(),
        &metrics,
        Some(&staged_set),
        &mut findings,
        &mut infos,
    );
    check_generated_file_headers_from_blobs(&blobs, staged, &mut findings);
    check_staged_file_names(staged, lock.as_ref(), &mut findings);

    let ast_sources = collect_touched_crate_rs_sources(&index_files, &touched_crates, &blobs);
    let cfg_test_targets = resolve_staged_cfg_test_targets(&ast_sources);
    scan_staged_blobs_hygiene(staged, &blobs, &cfg_test_targets, &mut findings);

    if !staged_rs.is_empty() {
        run_staged_rust_ast(&staged_rs, &ast_sources, lock.as_ref(), &mut findings);
    }
    run_staged_fmt_checks(repo_root, &staged_rs, &staged_dart, &blobs, &mut findings);

    findings.sort_by(|a, b| {
        (&a.file, a.line, &a.rule, &a.message).cmp(&(&b.file, b.line, &b.rule, &b.message))
    });
    Ok(findings)
}

fn list_git_diff_cached(repo_root: &Path, extra_args: &[&str]) -> Result<Vec<String>, String> {
    let mut args = vec!["diff", "--cached", "--name-only"];
    args.extend_from_slice(extra_args);
    args.push("-z");
    let out = run_cli_command("git", &args, repo_root)?;
    if !out.status.success() {
        return Err(format!(
            "git diff --cached failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(parse_nul_paths(&out.stdout))
}

fn list_staged_files(repo_root: &Path) -> Result<Vec<String>, String> {
    list_git_diff_cached(repo_root, &["--diff-filter=ACMR"])
}

pub(crate) fn list_staged_deleted_files(repo_root: &Path) -> Result<Vec<String>, String> {
    list_git_diff_cached(repo_root, &["--diff-filter=D", "--no-renames"])
}

fn list_index_files(repo_root: &Path) -> Result<Vec<String>, String> {
    let out = run_cli_command("git", &["ls-files", "-z"], repo_root)?;
    if !out.status.success() {
        return Err(format!(
            "git ls-files failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(parse_nul_paths(&out.stdout))
}

fn parse_nul_paths(raw: &[u8]) -> Vec<String> {
    let mut paths: Vec<String> = raw
        .split(|&b| b == 0)
        .filter(|c| !c.is_empty())
        .filter_map(|c| match std::str::from_utf8(c) {
            Ok(s) => Some(s.replace('\\', "/")),
            Err(_) => None,
        })
        .collect();
    paths.sort();
    paths.dedup();
    paths
}

fn collect_touched_crates(staged_rs: &[String]) -> BTreeSet<String> {
    let mut crates = BTreeSet::new();
    for rel in staged_rs {
        if let Some(rest) = rel.strip_prefix("crates/")
            && let Some((name, _)) = rest.split_once('/')
        {
            crates.insert(format!("crates/{name}"));
        } else if rel.starts_with("tools/bistre-lint-ast/") {
            crates.insert("tools/bistre-lint-ast".to_owned());
        }
    }
    crates
}

fn collect_needed_blobs(
    staged: &[String],
    index_files: &[String],
    touches_policy: bool,
    touched_crates: &BTreeSet<String>,
) -> Vec<String> {
    let mut needed: BTreeSet<String> = BTreeSet::new();
    needed.insert(POLICY_LOCK_REL_PATH.to_owned());
    for rel in staged {
        needed.insert(rel.clone());
    }
    if touches_policy {
        for rel in index_files {
            if is_policy_covered_file(rel) {
                needed.insert(rel.clone());
            }
        }
    }
    if !touched_crates.is_empty() {
        for rel in index_files {
            if !has_ext_ci(rel, "rs") || EXACT_GENERATED_FILES.contains(&rel.as_str()) {
                continue;
            }
            if touched_crates.iter().any(|prefix| {
                rel.starts_with(prefix) && rel.as_bytes().get(prefix.len()) == Some(&b'/')
            }) {
                needed.insert(rel.clone());
            }
        }
    }
    needed.into_iter().collect()
}

/// Batch-reads staged git index blobs (`:<path>`) via a single `git cat-file --batch` call.
pub(crate) fn read_staged_blobs_batch(
    repo_root: &Path,
    ordered_paths: &[String],
) -> Result<BTreeMap<String, Vec<u8>>, String> {
    if ordered_paths.is_empty() {
        return Ok(BTreeMap::new());
    }
    let mut stdin_buf = Vec::new();
    for rel in ordered_paths {
        stdin_buf.extend_from_slice(b":");
        stdin_buf.extend_from_slice(rel.as_bytes());
        stdin_buf.push(b'\n');
    }
    let out = run_cli_command_with_stdin("git", &["cat-file", "--batch"], repo_root, &stdin_buf)?;
    if !out.status.success() {
        return Err(format!(
            "git cat-file --batch failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(parse_cat_file_batch(&out.stdout, ordered_paths))
}

fn parse_cat_file_batch(raw: &[u8], ordered_paths: &[String]) -> BTreeMap<String, Vec<u8>> {
    let mut result = BTreeMap::new();
    let mut offset = 0;
    for rel in ordered_paths {
        let Some(rel_nl) = raw
            .get(offset..)
            .and_then(|s| s.iter().position(|&b| b == b'\n'))
        else {
            break;
        };
        let header_slice = raw.get(offset..offset + rel_nl).unwrap_or(&[]);
        let header = String::from_utf8_lossy(header_slice).trim().to_owned();
        offset += rel_nl + 1;
        if header.ends_with(" missing") {
            continue;
        }
        let parts: Vec<&str> = header.split(' ').collect();
        let Some(size) = parts.get(2).and_then(|s| match s.parse::<usize>() {
            Ok(n) => Some(n),
            Err(_) => None,
        }) else {
            continue;
        };
        let Some(end) = offset.checked_add(size) else {
            break;
        };
        let Some(blob) = raw.get(offset..end) else {
            break;
        };
        result.insert(rel.clone(), blob.to_vec());
        offset = end;
        if raw.get(offset) == Some(&b'\n') {
            offset += 1;
        }
    }
    result
}

fn build_staged_metrics(
    staged: &[String],
    index_files: &[String],
    blobs: &BTreeMap<String, Vec<u8>>,
    touches_policy: bool,
) -> BTreeMap<String, FileRatchetMetrics> {
    let mut metrics = BTreeMap::new();
    if touches_policy {
        for rel in index_files {
            if is_policy_covered_file(rel)
                && let Some(bytes) = blobs.get(rel)
            {
                metrics.insert(
                    rel.clone(),
                    FileRatchetMetrics {
                        sha256: Some(sha256_hex(bytes)),
                        sloc: None,
                        prod_sloc: None,
                        is_barrel: false,
                    },
                );
            }
        }
    }
    for rel in staged {
        if (!has_ext_ci(rel, "rs") && !has_ext_ci(rel, "dart"))
            || EXACT_GENERATED_FILES.contains(&rel.as_str())
        {
            continue;
        }
        let Some(bytes) = blobs.get(rel) else {
            continue;
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            continue;
        };
        let (sloc, prod_sloc, is_barrel) = compute_file_sloc_fields(rel, text);
        let entry = metrics.entry(rel.clone()).or_insert(FileRatchetMetrics {
            sha256: None,
            sloc: None,
            prod_sloc: None,
            is_barrel: false,
        });
        entry.sloc = Some(sloc);
        entry.prod_sloc = prod_sloc;
        entry.is_barrel = is_barrel;
    }
    metrics
}

fn collect_touched_crate_rs_sources(
    index_files: &[String],
    touched_crates: &BTreeSet<String>,
    blobs: &BTreeMap<String, Vec<u8>>,
) -> BTreeMap<String, String> {
    let mut sources = BTreeMap::new();
    if touched_crates.is_empty() {
        return sources;
    }
    for rel in index_files {
        if !has_ext_ci(rel, "rs") || EXACT_GENERATED_FILES.contains(&rel.as_str()) {
            continue;
        }
        if !touched_crates
            .iter()
            .any(|p| rel.starts_with(p) && rel.as_bytes().get(p.len()) == Some(&b'/'))
        {
            continue;
        }
        if let Some(bytes) = blobs.get(rel)
            && let Ok(text) = std::str::from_utf8(bytes)
        {
            sources.insert(rel.clone(), text.to_owned());
        }
    }
    sources
}

fn emit_pre_commit_result(
    opts: &GuardOptions,
    staged_count: usize,
    deleted_count: usize,
    findings: &[Finding],
    elapsed_ms: u128,
) -> Result<(), String> {
    if !findings.is_empty() {
        if opts.has(FLAG_JSONL) {
            let mut out = io::stdout().lock();
            for f in findings {
                let line =
                    serde_json::to_string(f).map_err(|e| format!("json encode failed: {e}"))?;
                writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
            }
            return Ok(());
        }
        let style = TerminalStyle::new(TerminalCapabilities::detect(
            opts.has(FLAG_VERBOSE).then_some(true),
        ));
        let mut err = io::stderr().lock();
        let cap = if style.caps.verbose {
            findings.len()
        } else {
            DEFAULT_MAX_VIOLATIONS
        };
        for f in findings.iter().take(cap) {
            writeln!(
                err,
                "{}",
                render_diagnostic_card(f, &style, Some(&opts.repo_root), "just guard")
            )
            .map_err(|e| format!("stderr write failed: {e}"))?;
        }
        writeln!(
            err,
            "{}",
            render_verdict(
                &style,
                false,
                "pre-commit failed",
                &format!("{} staged-blob violation(s) detected.", findings.len()),
                elapsed_ms,
                "",
            )
        )
        .map_err(|e| format!("stderr write failed: {e}"))?;
        return Ok(());
    }

    if !opts.has(FLAG_JSONL) {
        let style = TerminalStyle::new(TerminalCapabilities::detect(
            opts.has(FLAG_VERBOSE).then_some(true),
        ));
        let detail = if deleted_count == 0 {
            format!("verified {staged_count} staged blob(s)")
        } else if staged_count == 0 {
            format!("verified {deleted_count} staged deletion(s)")
        } else {
            format!("verified {staged_count} staged blob(s), {deleted_count} deletion(s)")
        };
        let row = CheckRow {
            status: CheckStatus::Pass,
            label: "pre-commit".to_owned(),
            detail,
            elapsed_ms: Some(elapsed_ms),
        };
        let mut out = io::stdout().lock();
        writeln!(out, "{}", render_check_row(&style, &row, row.label.len()))
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(())
}
