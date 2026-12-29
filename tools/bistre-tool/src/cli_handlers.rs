//! Subcommand option-parsing and execution handlers for `bistre-tool`.

use std::io::{self, Write};
use std::path::{Path, PathBuf};

use bistre_tool::perf::{PerfMode, PerfOptions, format_perf_report, run_perf};
use bistre_tool::size_check::{TargetPlatform, format_size_report, run_size_check};
use bistre_tool::verify_apk::{VerifyApkOptions, verify_apk};
use bistre_tool::version::{
    ReleaseBump, ReleasePrepareOptions, prepare_release, read_app_version, write_app_version,
};
use bistre_tool::{DEFAULT_FLUTTER_SHARDS, generate_flutter_shards};

pub(crate) fn handle_generate_flutter_shards(
    root: &Path,
    args: &[String],
) -> Result<usize, String> {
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

pub(crate) fn handle_verify_apk(args: &[String]) -> Result<usize, String> {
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

pub(crate) fn handle_perf(root: &Path, args: &[String]) -> Result<usize, String> {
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

pub(crate) fn handle_size_check(root: &Path, args: &[String]) -> Result<usize, String> {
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

pub(crate) fn handle_version(root: &Path, args: &[String]) -> Result<usize, String> {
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

pub(crate) fn handle_release_prepare(root: &Path, args: &[String]) -> Result<usize, String> {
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
