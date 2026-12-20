//! Staged-blob hygiene, in-process Rust AST, and rustfmt/dart-format checks for `--pre-commit`.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use crate::guard::ast_runner::{apply_pre_2b_ast_allowlist, resolve_cfg_test_targets};
use crate::guard::fs_util::{
    atomic_write_bytes, has_ext_ci, run_cli_command, run_cli_command_with_stdin,
};
use crate::guard::gates::code_gates::{
    check_error_silencing_file, check_process_spawn_and_mmap_file,
};
use crate::guard::gates::test_retry_gates::check_test_retries_tautologies_and_shortcuts_file;
use crate::guard::policy_lock::{POLICY_LOCK_REL_PATH, PolicyLockData};
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::{EXACT_GENERATED_FILES, is_binary_rel, scan_single_file_bytes};
use crate::workspace_text_rules::TextPatterns;
use crate::{Finding, collect_file_mod_decls, lint_source_map};

static STAGE_TMP_SEQ: AtomicUsize = AtomicUsize::new(0);

struct TempStageDir(PathBuf);

impl TempStageDir {
    fn create(repo_root: &Path) -> Result<Self, String> {
        let seq = STAGE_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir =
            repo_root
                .join(".git")
                .join(format!("bistre_precommit_{}_{}", std::process::id(), seq));
        fs::create_dir_all(&dir)
            .map_err(|e| format!("failed to create staging temp dir {}: {e}", dir.display()))?;
        Ok(Self(dir))
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempStageDir {
    fn drop(&mut self) {
        if fs::remove_dir_all(&self.0).is_err() {
            // Best-effort cleanup of temporary staged-blob directory.
        }
    }
}

pub(crate) fn resolve_staged_cfg_test_targets(
    ast_sources: &BTreeMap<String, String>,
) -> BTreeSet<String> {
    let mut mod_decls: BTreeMap<String, Vec<(String, bool)>> = BTreeMap::new();
    for (rel, src) in ast_sources {
        if let Ok(ast) = syn::parse_file(src) {
            let decls = collect_file_mod_decls(rel, &ast);
            if !decls.is_empty() {
                mod_decls.insert(rel.clone(), decls);
            }
        }
    }
    resolve_cfg_test_targets(&mod_decls)
}

pub(crate) fn scan_staged_blobs_hygiene(
    staged: &[String],
    blobs: &BTreeMap<String, Vec<u8>>,
    cfg_test_targets: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let patterns = TextPatterns::new();
    for rel in staged {
        let Some(bytes) = blobs.get(rel) else {
            continue;
        };
        let payload = if is_binary_rel(rel) {
            None
        } else {
            Some(bytes.as_slice())
        };
        let _font_bytes = scan_single_file_bytes(rel, payload, bytes.len(), &patterns, findings);
        if is_binary_rel(rel) {
            continue;
        }
        let Ok(text) = std::str::from_utf8(bytes) else {
            continue;
        };
        check_process_spawn_and_mmap_file(rel, text, findings);
        check_test_retries_tautologies_and_shortcuts_file(rel, text, findings);
        if rel.starts_with("crates/")
            && has_ext_ci(rel, "rs")
            && !EXACT_GENERATED_FILES.contains(&rel.as_str())
        {
            let prod = strip_rust_cfg_test_blocks(text);
            let mut prod_silencing = Vec::new();
            check_error_silencing_file(rel, text, &prod, findings, &mut prod_silencing);
            if !cfg_test_targets.contains(rel) {
                findings.extend(prod_silencing);
            }
        }
    }
}

pub(crate) fn run_staged_rust_ast(
    staged_rs: &[String],
    ast_sources: &BTreeMap<String, String>,
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let raw_ast = lint_source_map(ast_sources);
    let rs_paths: Vec<&str> = ast_sources.keys().map(String::as_str).collect();
    let mut filtered_ast = Vec::new();
    apply_pre_2b_ast_allowlist(&rs_paths, raw_ast, lock, &mut filtered_ast);
    let staged_rs_set: BTreeSet<&str> = staged_rs.iter().map(String::as_str).collect();
    for f in filtered_ast {
        if staged_rs_set.contains(f.file.as_str()) || f.file == POLICY_LOCK_REL_PATH {
            findings.push(f);
        }
    }
}

pub(crate) fn run_staged_fmt_checks(
    repo_root: &Path,
    staged_rs: &[String],
    staged_dart: &[String],
    blobs: &BTreeMap<String, Vec<u8>>,
    findings: &mut Vec<Finding>,
) {
    if staged_rs.is_empty() && staged_dart.is_empty() {
        return;
    }
    let (rs_bad_file, dart_bad) = std::thread::scope(|scope| {
        let r_h = (!staged_rs.is_empty()).then(|| {
            scope.spawn(|| {
                for rel in staged_rs {
                    let Some(bytes) = blobs.get(rel) else {
                        continue;
                    };
                    let ok = matches!(
                        run_cli_command_with_stdin(
                            "rustfmt",
                            &["--edition", "2024", "--check"],
                            repo_root,
                            bytes,
                        ),
                        Ok(o) if o.status.success() && o.stdout.is_empty()
                    );
                    if !ok {
                        return Some(rel.clone());
                    }
                }
                None
            })
        });
        let d_h = (!staged_dart.is_empty())
            .then(|| scope.spawn(|| check_staged_dart_fmt(repo_root, staged_dart, blobs)));
        let r = match r_h {
            Some(h) => match h.join() {
                Ok(hit) => hit,
                Err(_) => staged_rs.first().cloned(),
            },
            None => None,
        };
        let d = d_h.is_some_and(|h| !matches!(h.join(), Ok(Ok(false))));
        (r, d)
    });
    if let Some(bad_rs) = rs_bad_file {
        findings.push(Finding::error(
            &bad_rs,
            1,
            "fmt",
            "staged Rust file(s) are not formatted; run `just fmt` and re-stage.",
            "Run `just fmt` (`cargo fmt --all`) and re-stage.",
        ));
    }
    if dart_bad && let Some(first) = staged_dart.first() {
        findings.push(Finding::error(
            first,
            1,
            "fmt",
            "staged Dart file(s) are not formatted; run `just fmt` and re-stage.",
            "Run `just fmt` (`dart format`) and re-stage.",
        ));
    }
}

fn check_staged_dart_fmt(
    repo_root: &Path,
    staged_dart: &[String],
    blobs: &BTreeMap<String, Vec<u8>>,
) -> Result<bool, String> {
    let stage_tmp = TempStageDir::create(repo_root)?;
    let mut dart_paths = Vec::with_capacity(staged_dart.len());
    for rel in staged_dart {
        if let Some(bytes) = blobs.get(rel) {
            let dst = stage_tmp.path().join(rel);
            atomic_write_bytes(&dst, bytes)?;
            dart_paths.push(dst.to_string_lossy().into_owned());
        }
    }
    if dart_paths.is_empty() {
        return Ok(false);
    }
    let mut args = vec!["format", "--output=none", "--set-exit-if-changed"];
    args.extend(dart_paths.iter().map(String::as_str));
    Ok(!matches!(
        run_cli_command("dart", &args, stage_tmp.path()),
        Ok(o) if o.status.success()
    ))
}
