//! CLI entrypoint for `bistre-tool`.
//!
//! Subcommands:
//! - `bistre-tool check [--staged] [--with-fmt] [--json]`
//! - `bistre-tool generate-flutter-shards [--shards <N>]`
//! - `bistre-tool i18n-check [--json]`
//! - `bistre-tool i18n-gen`
//! - `bistre-tool verify-elf <path>`
//! - `bistre-tool verify-apk <apk-path> [--zipalign <path>] [--aapt2 <path>]`
//! - `bistre-tool version [show | bump <major|minor|patch|X.Y.Z[-pre]>]`
//! - `bistre-tool release-prepare [--dry-run] [--json] [--to <rev>] [--bump <major|minor|patch>] [--version <X.Y.Z[-pre]>]`
//! - `bistre-tool ffi-isolation`
//! - `bistre-tool perf [--mode all|release|profile] [--runs N] [--settle-secs N] [--json]`
//! - `bistre-tool size-check [--platform linux|windows] [--json]`

use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use bistre_tool::elf::verify_elf_path;
use bistre_tool::i18n::{check_i18n, gen_i18n};
use bistre_tool::perf::{PerfMode, PerfOptions, format_perf_report, run_perf};
use bistre_tool::size_check::{TargetPlatform, format_size_report, run_size_check};
use bistre_tool::text_checks::check_ffi_isolation;
use bistre_tool::verify_apk::{VerifyApkOptions, verify_apk};
use bistre_tool::version::{
    ReleaseBump, ReleasePrepareOptions, prepare_release, read_app_version, write_app_version,
};
use bistre_tool::{DEFAULT_FLUTTER_SHARDS, Finding, generate_flutter_shards, run_check};

fn main() -> ExitCode {
    match dispatch() {
        Ok(0) => ExitCode::SUCCESS,
        Ok(_) => ExitCode::from(1),
        Err(msg) => {
            let mut err = io::stderr().lock();
            if writeln!(err, "bistre-tool error: {msg}").is_err() {
                return ExitCode::from(2);
            }
            ExitCode::from(2)
        }
    }
}

fn dispatch() -> Result<usize, String> {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|s| s.to_string_lossy().into_owned())
        .collect();

    let Some(cmd) = args.first().map(String::as_str) else {
        print_usage()?;
        return Ok(0);
    };
    let rest = args.get(1..).unwrap_or_default();
    let root = bistre_tool::io_util::find_repo_root()?;

    match cmd {
        "-h" | "--help" | "help" => {
            print_usage()?;
            Ok(0)
        }
        "check" => {
            let staged = rest.iter().any(|a| a == "--staged");
            let with_fmt = rest.iter().any(|a| a == "--with-fmt");
            let json = rest.iter().any(|a| a == "--json");
            let findings = run_check(&root, staged, with_fmt)?;
            emit_findings(&findings, json)
        }
        "generate-flutter-shards" => handle_generate_flutter_shards(&root, rest),
        "i18n-check" => {
            let json = rest.iter().any(|a| a == "--json");
            let findings = check_i18n(&root);
            emit_findings(&findings, json)
        }
        "i18n-gen" => {
            let written = gen_i18n(&root)?;
            let mut out = io::stdout().lock();
            for path in written {
                writeln!(out, "updated {path}").map_err(|e| format!("stdout write failed: {e}"))?;
            }
            Ok(0)
        }
        "verify-elf" => {
            let Some(target) = rest.first() else {
                return Err("usage: bistre-tool verify-elf <apk|zip|so|dir>".into());
            };
            let results = verify_elf_path(&PathBuf::from(target));
            let mut out = io::stdout().lock();
            let mut failures = 0usize;
            for r in &results {
                writeln!(out, "{}", r.describe())
                    .map_err(|e| format!("stdout write failed: {e}"))?;
                if !r.is_valid() {
                    failures += 1;
                }
            }
            Ok(failures)
        }
        "verify-apk" => handle_verify_apk(rest),
        "version" => handle_version(&root, rest),
        "release-prepare" => handle_release_prepare(&root, rest),
        "ffi-isolation" => {
            check_ffi_isolation(&root)?;
            let mut out = io::stdout().lock();
            writeln!(out, "ffi-isolation: OK").map_err(|e| format!("stdout write failed: {e}"))?;
            Ok(0)
        }
        "perf" => handle_perf(&root, rest),
        "size-check" => handle_size_check(&root, rest),
        other => Err(format!(
            "unknown subcommand `{other}` (run `bistre-tool --help`)"
        )),
    }
}

fn handle_generate_flutter_shards(root: &Path, args: &[String]) -> Result<usize, String> {
    let mut shard_count = DEFAULT_FLUTTER_SHARDS;
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx).map(String::as_str) {
        match arg {
            "--shards" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "option `--shards` requires a positive integer".to_owned())?;
                shard_count = val
                    .parse::<usize>()
                    .map_err(|err| format!("invalid `--shards` value `{val}`: {err}"))?;
                if shard_count == 0 {
                    return Err("option `--shards` must be >= 1".to_owned());
                }
            }
            other => {
                return Err(format!("unknown generate-flutter-shards option `{other}`"));
            }
        }
        idx += 1;
    }

    let report = generate_flutter_shards(root, shard_count)?;
    let mut out = io::stdout().lock();
    writeln!(
        out,
        "generated {} Flutter test shard(s) covering {} suite(s) ({} updated, {} removed)",
        report.shard_count,
        report.total_suites,
        report.written.len(),
        report.removed.len()
    )
    .map_err(|e| format!("stdout write failed: {e}"))?;
    Ok(0)
}

fn handle_verify_apk(args: &[String]) -> Result<usize, String> {
    let mut apk_path: Option<PathBuf> = None;
    let mut opts = VerifyApkOptions::default();
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx).map(String::as_str) {
        match arg {
            "--zipalign" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "option `--zipalign` requires a path".to_owned())?;
                opts.zipalign_bin = Some(PathBuf::from(val));
            }
            "--aapt2" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "option `--aapt2` requires a path".to_owned())?;
                opts.aapt2_bin = Some(PathBuf::from(val));
            }
            other if other.starts_with('-') => {
                return Err(format!("unknown verify-apk option `{other}`"));
            }
            other if apk_path.is_none() => {
                apk_path = Some(PathBuf::from(other));
            }
            other => {
                return Err(format!("unexpected verify-apk argument `{other}`"));
            }
        }
        idx += 1;
    }
    let Some(apk) = apk_path else {
        return Err(
            "usage: bistre-tool verify-apk <apk-path> [--zipalign <path>] [--aapt2 <path>]".into(),
        );
    };
    let report = verify_apk(&apk, &opts)?;
    let mut out = io::stdout().lock();
    for line in &report.lines {
        writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
    }
    let mut err = io::stderr().lock();
    for line in &report.errors {
        writeln!(err, "{line}").map_err(|e| format!("stderr write failed: {e}"))?;
    }
    Ok(report.failures())
}

fn handle_perf(root: &Path, args: &[String]) -> Result<usize, String> {
    let mut opts = PerfOptions::default();
    let mut json = false;
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx).map(String::as_str) {
        match arg {
            "--json" => json = true,
            "--release-only" => opts.mode = PerfMode::Release,
            "--profile-only" => opts.mode = PerfMode::Profile,
            "--mode" => {
                idx += 1;
                let val = args.get(idx).ok_or_else(|| {
                    "option `--mode` requires a value (all|release|profile)".to_owned()
                })?;
                opts.mode = PerfMode::parse(val)?;
            }
            "--runs" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "option `--runs` requires a positive integer".to_owned())?;
                let runs = val
                    .parse::<usize>()
                    .map_err(|err| format!("invalid `--runs` value `{val}`: {err}"))?;
                if runs == 0 {
                    return Err("option `--runs` must be >= 1".to_owned());
                }
                opts.runs = runs;
            }
            "--settle-secs" => {
                idx += 1;
                let val = args.get(idx).ok_or_else(|| {
                    "option `--settle-secs` requires a non-negative integer".to_owned()
                })?;
                opts.settle_secs = val
                    .parse::<u64>()
                    .map_err(|err| format!("invalid `--settle-secs` value `{val}`: {err}"))?;
            }
            other => {
                return Err(format!("unknown perf option `{other}`"));
            }
        }
        idx += 1;
    }

    let report = run_perf(root, &opts)?;
    let mut out = io::stdout().lock();
    if json {
        let encoded = serde_json::to_string_pretty(&report)
            .map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{encoded}").map_err(|e| format!("stdout write failed: {e}"))?;
    } else {
        write!(out, "{}", format_perf_report(&report))
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(report.failures)
}

fn handle_size_check(root: &Path, args: &[String]) -> Result<usize, String> {
    let mut platform = TargetPlatform::current();
    let mut json = false;
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx).map(String::as_str) {
        match arg {
            "--json" => json = true,
            "--platform" => {
                idx += 1;
                let val = args.get(idx).ok_or_else(|| {
                    "option `--platform` requires a value (linux|windows)".to_owned()
                })?;
                platform = TargetPlatform::parse(val)?;
            }
            other => {
                return Err(format!("unknown size-check option `{other}`"));
            }
        }
        idx += 1;
    }

    let report = run_size_check(root, platform)?;
    let mut out = io::stdout().lock();
    if json {
        let encoded = serde_json::to_string_pretty(&report)
            .map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{encoded}").map_err(|e| format!("stdout write failed: {e}"))?;
    } else {
        write!(out, "{}", format_size_report(&report))
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(report.failures)
}

fn handle_version(root: &Path, args: &[String]) -> Result<usize, String> {
    let sub = args.first().map_or("show", String::as_str);
    let mut out = io::stdout().lock();
    match sub {
        "show" => {
            let ver = read_app_version(root)?;
            writeln!(out, "{ver}").map_err(|e| format!("stdout write failed: {e}"))?;
            Ok(0)
        }
        "bump" => {
            let Some(part) = args.get(1) else {
                return Err(
                    "usage: bistre-tool version bump <major|minor|patch|X.Y.Z[-pre]>".into(),
                );
            };
            let current = read_app_version(root)?;
            let next = current.bumped(part)?;
            write_app_version(root, &next)?;
            writeln!(out, "{current} -> {next}")
                .map_err(|e| format!("stdout write failed: {e}"))?;
            Ok(0)
        }
        other => Err(format!(
            "unknown version subcommand `{other}` (expected `show` or `bump`)"
        )),
    }
}

fn handle_release_prepare(root: &Path, args: &[String]) -> Result<usize, String> {
    let mut opts = ReleasePrepareOptions::default();
    let mut json = false;
    let mut idx = 0_usize;
    while let Some(arg) = args.get(idx).map(String::as_str) {
        match arg {
            "--dry-run" => opts.dry_run = true,
            "--json" => json = true,
            "--to" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "option `--to` requires a git revision".to_owned())?;
                opts.to_ref = Some(val.clone());
            }
            "--bump" => {
                idx += 1;
                let val = args.get(idx).ok_or_else(|| {
                    "option `--bump` requires a value (major|minor|patch)".to_owned()
                })?;
                opts.bump_override = Some(ReleaseBump::parse(val)?);
            }
            "--version" => {
                idx += 1;
                let val = args.get(idx).ok_or_else(|| {
                    "option `--version` requires a SemVer value (X.Y.Z[-pre])".to_owned()
                })?;
                opts.version_override = Some(val.clone());
            }
            other => {
                return Err(format!("unknown release-prepare option `{other}`"));
            }
        }
        idx += 1;
    }

    if opts.bump_override.is_some() && opts.version_override.is_some() {
        return Err("options `--bump` and `--version` cannot be used together".to_owned());
    }

    let report = prepare_release(root, &opts)?;
    let mut out = io::stdout().lock();
    if json {
        let encoded = serde_json::to_string_pretty(&report)
            .map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{encoded}").map_err(|e| format!("stdout write failed: {e}"))?;
    } else if let (Some(next_sem), Some(bump)) = (&report.next_semver, report.bump) {
        let mode = if report.applied {
            "prepared"
        } else {
            "dry-run"
        };
        writeln!(
            out,
            "release-prepare ({mode}): {} -> {next_sem} ({}, {} user-facing / {} total commits since {})",
            report.current_semver,
            bump.as_str(),
            report.user_facing_commits,
            report.total_commits,
            report.base_tag
        )
        .map_err(|e| format!("stdout write failed: {e}"))?;
        if let Some(section) = &report.changelog_section {
            writeln!(out, "\n{section}").map_err(|e| format!("stdout write failed: {e}"))?;
        }
    } else {
        writeln!(
            out,
            "release-prepare: no release needed (current {}, {} commits since {})",
            report.current_semver, report.total_commits, report.base_tag
        )
        .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(0)
}

fn emit_findings(findings: &[Finding], json: bool) -> Result<usize, String> {
    let mut out = io::stdout().lock();
    if json {
        for f in findings {
            let line = serde_json::to_string(f).map_err(|e| format!("json encode failed: {e}"))?;
            writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
        }
    } else if findings.is_empty() {
        writeln!(out, "bistre-tool: OK").map_err(|e| format!("stdout write failed: {e}"))?;
    } else {
        for f in findings {
            writeln!(
                out,
                "{}:{}: [{}] {} ({})",
                f.file, f.line, f.rule, f.message, f.fix_hint
            )
            .map_err(|e| format!("stdout write failed: {e}"))?;
        }
        writeln!(out, "bistre-tool: {} finding(s)", findings.len())
            .map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(findings.len())
}

fn print_usage() -> Result<(), String> {
    let mut out = io::stdout().lock();
    writeln!(
        out,
        "bistre-tool - consolidated Bistre developer CLI\n\n\
         Subcommands:\n\
           check [--staged] [--with-fmt] [--json]   Run AST, text, version, and i18n checks\n\
           generate-flutter-shards [--shards <N>]   Generate deterministic Flutter test shard files\n\
           i18n-check [--json]                      Validate l10n catalogs and generated assets\n\
           i18n-gen                                 Regenerate l10n Dart keys and compact assets\n\
           verify-elf <path>                        Verify Android 15+ 16 KiB ELF PT_LOAD alignment\n\
           verify-apk <apk-path>                    Verify Android APK budgets, assets, ELF, zipalign, and permissions\n\
           version [show | bump <part>]             Show or bump unified app version\n\
           release-prepare [--dry-run] [--json] [--bump <part> | --version <ver>]  Infer or override next SemVer bump and update CHANGELOG.md\n\
           ffi-isolation                            Verify bistre-ffi does not pull heavy crates\n\
           perf [--mode all|release|profile] [...]  Measure desktop cold-start, idle RSS, and Dart heap\n\
           size-check [--platform linux|windows]    Verify desktop binary and release bundle sizes"
    )
    .map_err(|e| format!("stdout write failed: {e}"))
}
