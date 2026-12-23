//! CLI argument parsing, subcommand dispatch, and editorial terminal/JSON/Markdown emission
//! for native `bistre-lint-ast --guard`.

use std::collections::BTreeMap;
use std::io::{self, Write as _};
use std::path::PathBuf;
use std::time::Instant;

use crate::guard::fs_util::{atomic_write_bytes, find_repo_root, list_workspace_files};
use crate::guard::gates::i18n_catalog::check_i18n_in_guard;
use crate::guard::policy_lock::{
    POLICY_LOCK_REL_PATH, check_policy_lock, load_policy_lock, run_sloc_report,
};
use crate::guard::policy_rehash::run_policy_rehash_mode;
use crate::guard::pre_commit::run_pre_commit_mode;
use crate::guard::terminal_cards::{format_github_annotation, render_diagnostic_card};
use crate::guard::terminal_ui::{
    CheckRow, CheckStatus, DEFAULT_MAX_VIOLATIONS, PALETTE_MUTED, TerminalCapabilities,
    TerminalStyle, render_banner, render_check_row, render_summary_markdown, render_verdict,
};
use crate::guard::{
    FLAG_GH_ANNOTATIONS, FLAG_I18N, FLAG_I18N_ONLY, FLAG_JSON, FLAG_JSONL, FLAG_POLICY_LOCK,
    FLAG_POLICY_REHASH, FLAG_POLICY_REHASH_YES, FLAG_POLICY_VERIFY_ONLY, FLAG_PRE_COMMIT,
    FLAG_RUST_AST, FLAG_TIMINGS, FLAG_USE_CACHE, FLAG_VERBOSE, FLAG_WITH_FMT, GuardOptions,
    GuardReport, PhaseTimings, run_repo_guards,
};

/// Parses `--guard` CLI arguments and runs the requested guard mode, returning process exit code.
///
/// # Errors
/// Returns an error string on invalid CLI flags or I/O failures.
pub fn run_guard_cli(args: &[String]) -> Result<usize, String> {
    let opts = parse_guard_args(args)?;
    if !opts.sloc_paths.is_empty() {
        let (lines, any_bad) = run_sloc_report(&opts.repo_root, &opts.sloc_paths);
        let mut out = io::stdout().lock();
        for line in lines {
            writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
        }
        return Ok(usize::from(any_bad));
    }
    if opts.has(FLAG_POLICY_REHASH) {
        return run_policy_rehash_mode(&opts.repo_root, opts.has(FLAG_POLICY_REHASH_YES));
    }
    if opts.has(FLAG_PRE_COMMIT) {
        return run_pre_commit_mode(&opts);
    }
    if opts.has(FLAG_POLICY_VERIFY_ONLY) {
        return run_policy_verify_mode(&opts);
    }
    if opts.has(FLAG_I18N_ONLY) {
        return run_i18n_only_mode(&opts);
    }
    let report = run_repo_guards(&opts);
    emit_guard_report(&opts, &report)?;
    Ok(usize::from(!report.passed))
}

fn parse_guard_args(args: &[String]) -> Result<GuardOptions, String> {
    let cwd = match std::env::current_dir() {
        Ok(p) => p,
        Err(_) => PathBuf::from("."),
    };
    let mut opts = GuardOptions::defaults(find_repo_root(&cwd));
    let mut explicit_root = false;
    let mut i = 0;
    while i < args.len() {
        let Some(arg) = args.get(i).map(String::as_str) else {
            break;
        };
        if let Some(step) = apply_guard_flag(&mut opts, &mut explicit_root, arg, args.get(i + 1))? {
            i += step;
        } else if arg == "--sloc" {
            opts.sloc_paths
                .extend(args.get(i + 1..).unwrap_or(&[]).iter().cloned());
            break;
        } else {
            i += 1;
        }
    }
    if !explicit_root {
        opts.repo_root = find_repo_root(&opts.repo_root);
    }
    if std::env::var("GITHUB_ACTIONS").is_ok_and(|v| v == "true")
        && !opts.has(FLAG_JSONL)
        && !opts.has(FLAG_JSON)
    {
        opts.set(FLAG_GH_ANNOTATIONS, true);
    }
    Ok(opts)
}

fn apply_guard_flag(
    opts: &mut GuardOptions,
    explicit_root: &mut bool,
    arg: &str,
    next: Option<&String>,
) -> Result<Option<usize>, String> {
    if let Some((mask, val)) = bool_flag_for(arg) {
        opts.set(mask, val);
        return Ok(Some(1));
    }
    let step = match arg {
        "--guard" | "guard" => 1,
        "--root" => {
            let val = next.ok_or_else(|| "--root requires a directory path".to_owned())?;
            opts.repo_root = PathBuf::from(val);
            *explicit_root = true;
            2
        }
        "--summary-file" => {
            let val = next.ok_or_else(|| "--summary-file requires a path".to_owned())?;
            opts.summary_file = Some(PathBuf::from(val));
            2
        }
        "--format" => {
            let val = next.ok_or_else(|| "--format requires a value (jsonl)".to_owned())?;
            if val == "jsonl" {
                opts.set(FLAG_JSONL, true);
            }
            2
        }
        other if other.starts_with("--summary-file=") => {
            opts.summary_file = Some(PathBuf::from(other.trim_start_matches("--summary-file=")));
            1
        }
        other if other.starts_with("--root=") => {
            opts.repo_root = PathBuf::from(other.trim_start_matches("--root="));
            *explicit_root = true;
            1
        }
        _ => return Ok(None),
    };
    Ok(Some(step))
}

fn bool_flag_for(arg: &str) -> Option<(u16, bool)> {
    match arg {
        "--format=jsonl" => Some((FLAG_JSONL, true)),
        "--json" => Some((FLAG_JSON, true)),
        "--with-fmt" => Some((FLAG_WITH_FMT, true)),
        "--timings" => Some((FLAG_TIMINGS, true)),
        "--github-annotations" => Some((FLAG_GH_ANNOTATIONS, true)),
        "--verbose" => Some((FLAG_VERBOSE, true)),
        "--no-cache" => Some((FLAG_USE_CACHE, false)),
        "--no-policy-lock" => Some((FLAG_POLICY_LOCK, false)),
        "--no-rust-ast" => Some((FLAG_RUST_AST, false)),
        "--no-i18n" => Some((FLAG_I18N, false)),
        "--policy-verify" | "policy-verify" => Some((FLAG_POLICY_VERIFY_ONLY, true)),
        "--i18n-check" | "i18n-check" => Some((FLAG_I18N_ONLY, true)),
        "--pre-commit" | "pre-commit" => Some((FLAG_PRE_COMMIT, true)),
        "--policy-rehash" | "policy-rehash" => Some((FLAG_POLICY_REHASH, true)),
        "--yes" | "-y" | "--non-interactive" => Some((FLAG_POLICY_REHASH_YES, true)),
        _ => None,
    }
}

fn run_policy_verify_mode(opts: &GuardOptions) -> Result<usize, String> {
    let start = Instant::now();
    let files = list_workspace_files(&opts.repo_root);
    let (lock, _) = load_policy_lock(&opts.repo_root);
    let mut findings = Vec::new();
    check_policy_lock(
        &opts.repo_root,
        &files,
        lock.as_ref(),
        &BTreeMap::new(),
        &mut findings,
    );
    let elapsed = start.elapsed().as_millis();
    let report = GuardReport {
        passed: findings.is_empty(),
        elapsed_ms: elapsed,
        findings,
        infos: Vec::new(),
        timings: PhaseTimings {
            total_ms: elapsed,
            files_scanned: files.len(),
            ..PhaseTimings::default()
        },
    };
    emit_single_gate_report(
        opts,
        "policy-verify",
        POLICY_LOCK_REL_PATH,
        "just policy-verify",
        &report,
    )?;
    Ok(usize::from(!report.passed))
}

fn run_i18n_only_mode(opts: &GuardOptions) -> Result<usize, String> {
    let start = Instant::now();
    let mut findings = Vec::new();
    check_i18n_in_guard(&opts.repo_root, &mut findings);
    let elapsed = start.elapsed().as_millis();
    let report = GuardReport {
        passed: findings.is_empty(),
        elapsed_ms: elapsed,
        findings,
        infos: Vec::new(),
        timings: PhaseTimings {
            total_ms: elapsed,
            ..PhaseTimings::default()
        },
    };
    emit_single_gate_report(
        opts,
        "i18n-check",
        "ICU catalogs, DiagnosticKey & generated assets synced",
        "just i18n-check",
        &report,
    )?;
    Ok(usize::from(!report.passed))
}

fn emit_single_gate_report(
    opts: &GuardOptions,
    name: &str,
    ok_detail: &str,
    repro: &str,
    report: &GuardReport,
) -> Result<(), String> {
    if !report.passed {
        return emit_guard_report(opts, report);
    }
    if opts.has(FLAG_JSON) {
        let mut out = io::stdout().lock();
        let line = serde_json::to_string(report).map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
        return Ok(());
    }
    if !opts.has(FLAG_JSONL) {
        let style = TerminalStyle::new(TerminalCapabilities::detect(
            opts.has(FLAG_VERBOSE).then_some(true),
        ));
        let row = CheckRow {
            status: CheckStatus::Pass,
            label: name.to_owned(),
            detail: ok_detail.to_owned(),
            elapsed_ms: Some(report.elapsed_ms),
        };
        let mut out = io::stdout().lock();
        writeln!(out, "{}", render_check_row(&style, &row, row.label.len()))
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    if let Some(ref path) = opts.summary_file {
        let md = render_summary_markdown(
            name,
            true,
            &[CheckRow {
                status: CheckStatus::Pass,
                label: name.to_owned(),
                detail: ok_detail.to_owned(),
                elapsed_ms: Some(report.elapsed_ms),
            }],
            &[],
            repro,
        );
        atomic_write_bytes(path, md.as_bytes())?;
    }
    Ok(())
}

fn emit_guard_report(opts: &GuardOptions, report: &GuardReport) -> Result<(), String> {
    let style = TerminalStyle::new(TerminalCapabilities::detect(
        opts.has(FLAG_VERBOSE).then_some(true),
    ));
    let rows = build_summary_rows(opts, report);
    if let Some(ref path) = opts.summary_file {
        let md = render_summary_markdown(
            "Bistre repository guards",
            report.passed,
            &rows,
            &report.findings,
            "just guard",
        );
        atomic_write_bytes(path, md.as_bytes())?;
    }
    if opts.has(FLAG_GH_ANNOTATIONS) && !report.passed {
        let mut out = io::stdout().lock();
        for f in &report.findings {
            writeln!(out, "{}", format_github_annotation(f))
                .map_err(|e| format!("stdout write failed: {e}"))?;
        }
    }
    if opts.has(FLAG_JSONL) {
        let mut out = io::stdout().lock();
        for f in &report.findings {
            let line = serde_json::to_string(f).map_err(|e| format!("json encode failed: {e}"))?;
            writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
        }
        return Ok(());
    }
    if opts.has(FLAG_JSON) {
        let mut out = io::stdout().lock();
        let line = serde_json::to_string(report).map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
        return Ok(());
    }
    if !report.passed {
        return emit_failure_cards(&style, opts, report);
    }
    emit_pass_output(&style, opts, report, &rows)
}

fn build_summary_rows(opts: &GuardOptions, report: &GuardReport) -> Vec<CheckRow> {
    let st = if report.passed {
        CheckStatus::Pass
    } else {
        CheckStatus::Fail
    };
    let show_t = opts.has(FLAG_TIMINGS);
    let policy_st = if !opts.has(FLAG_POLICY_LOCK) {
        CheckStatus::Skip
    } else if report.passed && !report.infos.is_empty() {
        CheckStatus::Warn
    } else {
        st
    };
    let ast_st = if opts.has(FLAG_RUST_AST) {
        st
    } else {
        CheckStatus::Skip
    };
    let i18n_st = if opts.has(FLAG_I18N) {
        st
    } else {
        CheckStatus::Skip
    };
    let mut rows = vec![
        CheckRow {
            status: policy_st,
            label: "policy-lock & ratchets".to_owned(),
            detail: "SHA-256 lockfile, SLOC caps, subsystem totals".to_owned(),
            elapsed_ms: show_t.then_some(report.timings.policy_and_ratchets_ms),
        },
        CheckRow {
            status: st,
            label: "parallel scan & hygiene".to_owned(),
            detail: format!(
                "{} files ({} cached)",
                report.timings.files_scanned, report.timings.cache_hits
            ),
            elapsed_ms: show_t.then_some(report.timings.parallel_scan_ms),
        },
        CheckRow {
            status: ast_st,
            label: "rust syn AST".to_owned(),
            detail: "error-handling, ffi, secrets, models".to_owned(),
            elapsed_ms: show_t.then_some(report.timings.rust_ast_ms),
        },
        CheckRow {
            status: st,
            label: "docs, shards, version & ci".to_owned(),
            detail: "4-shard coverage, links, anchors, workflows".to_owned(),
            elapsed_ms: show_t.then_some(report.timings.cross_file_gates_ms),
        },
        CheckRow {
            status: i18n_st,
            label: "i18n catalogs & keys".to_owned(),
            detail: "ICU catalogs, DiagnosticKey & assets".to_owned(),
            elapsed_ms: show_t.then_some(report.timings.i18n_ms),
        },
    ];
    if opts.has(FLAG_WITH_FMT) {
        rows.push(CheckRow {
            status: st,
            label: "formatting".to_owned(),
            detail: "rustfmt & dart format".to_owned(),
            elapsed_ms: show_t.then_some(report.timings.fmt_ms),
        });
    }
    rows
}

fn emit_failure_cards(
    style: &TerminalStyle,
    opts: &GuardOptions,
    report: &GuardReport,
) -> Result<(), String> {
    let mut err = io::stderr().lock();
    let meta = format!("{} violation(s)", report.findings.len());
    writeln!(
        err,
        "{}\n",
        render_banner(
            style,
            "guard",
            "Policy lock, AST hygiene, ratchets, shard coverage, i18n, docs & CI",
            &meta,
        )
    )
    .map_err(|e| format!("stderr write failed: {e}"))?;
    let cap = if style.caps.verbose {
        report.findings.len()
    } else {
        DEFAULT_MAX_VIOLATIONS
    };
    for finding in report.findings.iter().take(cap) {
        writeln!(
            err,
            "{}\n",
            render_diagnostic_card(finding, style, Some(&opts.repo_root), "just guard")
        )
        .map_err(|e| format!("stderr write failed: {e}"))?;
    }
    if report.findings.len() > cap {
        let more = report.findings.len() - cap;
        writeln!(
            err,
            "{}\n",
            style.paint(
                &format!(
                    "... {more} more violation(s); pass --verbose or --format jsonl to inspect all."
                ),
                PALETTE_MUTED,
                false,
            )
        )
        .map_err(|e| format!("stderr write failed: {e}"))?;
    }
    writeln!(
        err,
        "{}",
        render_verdict(
            style,
            false,
            "guard failed",
            &format!(
                "{} repository violation(s) detected.",
                report.findings.len()
            ),
            report.elapsed_ms,
            "Fix the reported violations and re-run `just guard`.",
        )
    )
    .map_err(|e| format!("stderr write failed: {e}"))?;
    Ok(())
}

fn emit_pass_output(
    style: &TerminalStyle,
    opts: &GuardOptions,
    report: &GuardReport,
    rows: &[CheckRow],
) -> Result<(), String> {
    let mut out = io::stdout().lock();
    let meta = if opts.has(FLAG_WITH_FMT) {
        "native + fmt"
    } else {
        "native"
    };
    writeln!(
        out,
        "{}\n",
        render_banner(style, "repository guards", "", meta)
    )
    .map_err(|e| format!("stdout write failed: {e}"))?;
    let label_width = rows.iter().map(|r| r.label.len()).max().unwrap_or(0);
    for row in rows {
        writeln!(out, "{}", render_check_row(style, row, label_width))
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    for info in &report.infos {
        writeln!(
            out,
            "{}",
            style.paint(
                &format!("  {}  {info}", style.glyphs.warn),
                PALETTE_MUTED,
                false
            )
        )
        .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    writeln!(
        out,
        "\n{}",
        render_verdict(
            style,
            true,
            "all repository guards passed",
            "",
            report.elapsed_ms,
            "",
        )
    )
    .map_err(|e| format!("stdout write failed: {e}"))?;
    Ok(())
}
