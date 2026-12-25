//! CLI entrypoint for `bistre-tool`.
//!
//! Subcommands:
//! - `bistre-tool check [--staged] [--with-fmt] [--json]`
//! - `bistre-tool i18n-check [--json]`
//! - `bistre-tool i18n-gen`
//! - `bistre-tool verify-elf <path>`
//! - `bistre-tool version [show | bump <major|minor|patch|X.Y.Z[-pre]>]`
//! - `bistre-tool ffi-isolation`

use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use bistre_tool::elf::verify_elf_path;
use bistre_tool::i18n::{check_i18n, gen_i18n};
use bistre_tool::text_checks::check_ffi_isolation;
use bistre_tool::version::{read_app_version, write_app_version};
use bistre_tool::{Finding, run_check};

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
        "version" => handle_version(&root, rest),
        "ffi-isolation" => {
            check_ffi_isolation(&root)?;
            let mut out = io::stdout().lock();
            writeln!(out, "ffi-isolation: OK").map_err(|e| format!("stdout write failed: {e}"))?;
            Ok(0)
        }
        other => Err(format!(
            "unknown subcommand `{other}` (run `bistre-tool --help`)"
        )),
    }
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
           i18n-check [--json]                      Validate l10n catalogs and generated assets\n\
           i18n-gen                                 Regenerate l10n Dart keys and compact assets\n\
           verify-elf <path>                        Verify Android 15+ 16 KiB ELF PT_LOAD alignment\n\
           version [show | bump <part>]             Show or bump unified app version\n\
           ffi-isolation                            Verify bistre-ffi does not pull heavy crates"
    )
    .map_err(|e| format!("stdout write failed: {e}"))
}
