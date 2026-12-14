//! CLI entrypoint for `bistre-lint-ast`.
//!
//! Modes:
//! - `bistre-lint-ast --root <dir> <rel1.rs> [rel2.rs ...]`
//! - `bistre-lint-ast --blobs-json` (reads JSON map `{"rel/path.rs": "source"}` from stdin)
//!
//! Emits one JSONL `Finding` object per line on stdout. Exits 0 on clean run, 1 when findings
//! exist, or 2 on CLI/I/O error.

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;

use bistre_lint_ast::{lint_repo_files, lint_source_map};

fn main() -> ExitCode {
    match run() {
        Ok(0) => ExitCode::SUCCESS,
        Ok(_) => ExitCode::from(1),
        Err(msg) => {
            let mut err = io::stderr().lock();
            if writeln!(err, "bistre-lint-ast error: {msg}").is_err() {
                return ExitCode::from(2);
            }
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<usize, String> {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|s| s.to_string_lossy().into_owned())
        .collect();

    if args.iter().any(|a| a == "--blobs-json") {
        let mut raw = String::new();
        io::stdin()
            .read_to_string(&mut raw)
            .map_err(|e| format!("failed reading stdin: {e}"))?;
        let sources: BTreeMap<String, String> =
            serde_json::from_str(&raw).map_err(|e| format!("invalid --blobs-json payload: {e}"))?;
        let findings = lint_source_map(&sources);
        return emit_jsonl(&findings);
    }

    if let Some(pos) = args.iter().position(|a| a == "--blobs-file") {
        let Some(path) = args.get(pos + 1) else {
            return Err("--blobs-file requires a JSON file path".to_owned());
        };
        let raw = std::fs::read_to_string(path)
            .map_err(|e| format!("failed reading --blobs-file {path}: {e}"))?;
        let sources: BTreeMap<String, String> =
            serde_json::from_str(&raw).map_err(|e| format!("invalid --blobs-file payload: {e}"))?;
        let findings = lint_source_map(&sources);
        return emit_jsonl(&findings);
    }

    let mut root = PathBuf::from(".");
    let mut files: Vec<String> = Vec::new();
    let mut idx = 0;
    while idx < args.len() {
        let Some(arg) = args.get(idx) else {
            break;
        };
        if arg == "--root" {
            let Some(next) = args.get(idx + 1) else {
                return Err("--root requires a directory path".to_owned());
            };
            root = PathBuf::from(next);
            idx += 2;
        } else {
            files.push(arg.clone());
            idx += 1;
        }
    }

    let findings = lint_repo_files(&root, &files)?;
    emit_jsonl(&findings)
}

fn emit_jsonl(findings: &[bistre_lint_ast::Finding]) -> Result<usize, String> {
    let mut out = io::stdout().lock();
    for f in findings {
        let line = serde_json::to_string(f).map_err(|e| format!("json encode failed: {e}"))?;
        writeln!(out, "{line}").map_err(|e| format!("stdout write failed: {e}"))?;
    }
    Ok(findings.len())
}
