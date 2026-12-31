//! Consolidated Bistre developer CLI library (`bistre-tool`).
//!
//! Provides Rust AST safety lints, fast text hygiene (zero em-dash, banned approximation
//! phrasing, credential scan), FFI and crate-boundary isolation checks, i18n catalog
//! validation/generation, Android 16 KiB ELF/APK verification, workflow config parity
//! guards, and unified app version management.

mod allowlist_checks;
mod apk_zip;
pub mod asset_checks;
pub(crate) mod async_blocking;
mod attr_checks;
mod checks;
pub mod color_checks;
pub mod doc_checks;
pub mod elf;
mod fs_read_checks;
pub mod host_guards;
mod host_guards_dart;
mod host_guards_native;
pub mod i18n;
pub mod io_util;
mod json_dom_checks;
pub mod lints_registry_checks;
pub mod naming_checks;
pub mod orphan_checks;
pub mod perf;
pub mod release_prepare;
mod scan_util;
pub mod settings_checks;
pub mod size_check;
pub mod slop_checks;
pub mod text_checks;
pub mod verify_apk;
pub mod version;
mod version_surfaces;
mod visitor;
pub mod workflow_checks;
mod workspace;

#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::io_util::run_cmd;

/// One structured lint or verification finding.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Finding {
    pub file: String,
    pub line: usize,
    pub rule: String,
    pub severity: String,
    pub message: String,
    pub fix_hint: String,
}

impl Finding {
    pub(crate) fn error(
        file: &str,
        line: usize,
        rule: &str,
        message: impl Into<String>,
        fix_hint: impl Into<String>,
    ) -> Self {
        Self {
            file: file.to_owned(),
            line,
            rule: rule.to_owned(),
            severity: "error".to_owned(),
            message: message.into(),
            fix_hint: fix_hint.into(),
        }
    }
}

pub use allowlist_checks::check_stale_guard_allowlists;
#[cfg(test)]
pub(crate) use allowlist_checks::{
    check_allowlist_dirs, check_allowlist_paths, check_dart_lint_allowlists,
};
pub use async_blocking::AUDITED_BLOCK_IN_PLACE_FILES;
pub use workspace::WorkspaceIndex;
pub(crate) use workspace::normalize_posix_rel;

/// Live `bistre-tool` CLI subcommands handled by `tools/bistre-tool/src/main.rs`.
pub const CLI_SUBCOMMANDS: &[&str] = &[
    "check",
    "i18n-check",
    "i18n-gen",
    "verify-apk",
    "verify-elf",
    "version",
    "release-prepare",
    "ffi-isolation",
    "perf",
    "size-check",
    "help",
];

/// Audited Rust files permitted to use an audited `unsafe_code` expect attribute.
pub const AUDITED_UNSAFE_FILES: &[&str] = &[
    // Audited Win32 owner-only protected DACL shim shared across protocol and crypto.
    "crates/bistre-protocol/src/win32_acl.rs",
    "crates/bistre-crypto/src/lib.rs",
    "crates/bistre-crypto/src/containment.rs",
    // Audited Win32/POSIX handle verification and no-follow confinement shims.
    "crates/bistre-crypto/src/fs_confinement.rs",
    "crates/bistre-crypto/src/pipe_identity.rs",
    // Audited OS-native audio FFI shims (PulseAudio/ALSA dlopen on Linux, WASAPI COM on Windows).
    "crates/bistre-core/src/platform/audio/backend_linux.rs",
    "crates/bistre-core/src/platform/audio/backend_linux_alsa.rs",
    "crates/bistre-core/src/platform/audio/backend_linux_pulse.rs",
    "crates/bistre-core/src/platform/audio/backend_windows.rs",
    "crates/bistre-core/src/platform/audio/backend_windows_capture.rs",
    "crates/bistre-core/src/platform/audio/backend_windows_com.rs",
    "crates/bistre-core/src/platform/audio/backend_windows_render.rs",
    // Audited OS-native HTTP/TLS FFI transport shims (libcurl dlopen on Linux, WinHTTP on Windows, JNI on Android).
    "crates/bistre-core/src/platform/http_clients/curl_ffi.rs",
    "crates/bistre-core/src/platform/http_clients/jni_raw.rs",
    "crates/bistre-core/src/platform/http_clients/winhttp_async.rs",
    "crates/bistre-core/src/platform/http_clients/winhttp_ffi.rs",
    // Audited SQLite SQLITE_DBCONFIG_LOOKASIDE null-buffer configuration shim.
    "crates/bistre-storage/src/durability/mod.rs",
    // Isolated integration-test counting #[global_allocator] for office text heap-cap tests.
    "crates/bistre-core/tests/office_text_alloc.rs",
    "crates/bistre-daemon/src/power_win32.rs",
    "crates/bistre-ffi/src/c_abi/audio.rs",
    "crates/bistre-ffi/src/c_abi/linux_host.rs",
    "crates/bistre-ffi/src/c_abi/mod.rs",
    "crates/bistre-ffi/src/c_abi/projections.rs",
    "crates/bistre-ffi/src/c_abi/runtime.rs",
    "crates/bistre-ffi/src/lib.rs",
];

/// Runs the full `bistre-tool check` suite against tracked files (or staged files when `staged`).
pub fn run_check(repo_root: &Path, staged: bool, with_fmt: bool) -> Result<Vec<Finding>, String> {
    std::thread::scope(|scope| {
        let fmt_handle = with_fmt.then(|| scope.spawn(|| run_formatting_check(repo_root)));
        let mut idx = WorkspaceIndex::load_files(repo_root, staged)?;

        let stage = run_parallel_scan_stage(&idx, staged)?;
        let mut findings = stage.findings;
        idx.crate_test_modules = stage.meta.crate_test_modules;
        idx.orphan_refs = stage.meta.orphan_refs;
        idx.crate_rust_idents = stage.meta.crate_rust_idents;

        naming_checks::check_repo_file_names(&idx.tracked_paths, &mut findings);
        if !staged {
            orphan_checks::check_orphaned_rust_files(&idx, &mut findings);
            settings_checks::check_dead_app_settings_fields(&idx, &mut findings);
        }
        findings.extend(stage.repo_findings);
        findings.extend(stage.i18n_findings);

        if let Some(handle) = fmt_handle {
            let fmt_findings = handle
                .join()
                .map_err(|_| "rustfmt check worker thread panicked".to_owned())?;
            findings.extend(fmt_findings);
        }

        sort_findings(&mut findings);
        Ok(findings)
    })
}

struct ParallelRustMeta {
    crate_test_modules: BTreeSet<String>,
    orphan_refs: BTreeMap<String, Vec<String>>,
    crate_rust_idents: BTreeMap<String, BTreeSet<String>>,
}

struct ParallelScanStage {
    findings: Vec<Finding>,
    meta: ParallelRustMeta,
    i18n_findings: Vec<Finding>,
    repo_findings: Vec<Finding>,
}

fn run_parallel_scan_stage(
    idx: &WorkspaceIndex,
    staged: bool,
) -> Result<ParallelScanStage, String> {
    if staged {
        let (findings, meta) = scan_workspace_parallel(idx)?;
        return Ok(ParallelScanStage {
            findings,
            meta,
            i18n_findings: Vec::new(),
            repo_findings: Vec::new(),
        });
    }
    std::thread::scope(|scope| {
        let i18n_handle = scope.spawn(|| i18n::check_i18n_with_index(idx));
        let repo_handle = scope.spawn(|| run_fast_repo_checks(idx));
        let (findings, meta) = scan_workspace_parallel(idx)?;
        let i18n_findings = i18n_handle
            .join()
            .map_err(|_| "i18n check worker thread panicked".to_owned())?;
        let repo_findings = repo_handle
            .join()
            .map_err(|_| "repo-wide check worker thread panicked".to_owned())?;
        Ok(ParallelScanStage {
            findings,
            meta,
            i18n_findings,
            repo_findings,
        })
    })
}

fn run_fast_repo_checks(idx: &WorkspaceIndex) -> Vec<Finding> {
    let mut findings = Vec::new();
    text_checks::check_version_sync(idx, &mut findings);
    text_checks::check_rust_toolchain_sync(idx, &mut findings);
    doc_checks::verify_readme_toolchain_parity(idx, &mut findings);
    text_checks::check_analysis_options_excludes(idx, &mut findings);
    check_stale_guard_allowlists(idx, &mut findings);
    lints_registry_checks::check_bistre_lints_registry_sync(idx, &mut findings);
    doc_checks::check_doc_links(idx, &mut findings);
    doc_checks::check_doc_refs(idx, &mut findings);
    workflow_checks::run_all_workflow_checks(idx, &mut findings);
    color_checks::check_bistre_palette_colors(idx, &mut findings);
    asset_checks::check_flutter_assets(idx, &mut findings);
    orphan_checks::check_dead_c_abi_exports(idx, &mut findings);
    settings_checks::check_settings_ui_parity(idx, &mut findings);
    host_guards::check_host_channel_method_parity(idx, &mut findings);
    findings
}

#[derive(Default)]
struct ChunkScanResult {
    findings: Vec<Finding>,
    optimistic_prod: Vec<(String, Vec<Finding>)>,
    mod_decls: Vec<(String, workspace::ExternalModDecls)>,
    orphan_refs: Vec<(String, Vec<String>)>,
    crate_rust_idents: Vec<(String, BTreeSet<String>)>,
}

fn scan_chunk_entry(rel: &str, text: &str, out: &mut ChunkScanResult) {
    text_checks::scan_text_file(rel, text, &mut out.findings);
    let is_rust_workspace =
        workspace::is_rs_file(rel) && (rel.starts_with("crates/") || rel.starts_with("tools/"));
    if !is_rust_workspace {
        naming_checks::scan_history_noise_with_ast(rel, text, None, &mut out.findings);
        return;
    }

    match syn::parse_file(text) {
        Ok(ast) => {
            naming_checks::scan_history_noise_with_ast(rel, text, Some(&ast), &mut out.findings);
            if let Some(src_rel) = orphan_checks::crate_src_root(rel) {
                let refs = orphan_checks::collect_referenced_files(&src_rel, rel, &ast);
                out.orphan_refs.push((rel.to_owned(), refs));
            }
            if rel.starts_with("crates/") {
                out.mod_decls.push((
                    rel.to_owned(),
                    workspace::extract_external_mod_decls(rel, &ast),
                ));
                if let Some(idents) = settings_checks::extract_crate_idents(rel, &ast) {
                    out.crate_rust_idents.push((rel.to_owned(), idents));
                }
                if workspace::is_integration_test_path(rel) {
                    visitor::lint_file(rel, text, &ast, true, &mut out.findings);
                } else {
                    let mut prod_hits = Vec::new();
                    visitor::lint_file(rel, text, &ast, false, &mut prod_hits);
                    out.optimistic_prod.push((rel.to_owned(), prod_hits));
                }
            }
        }
        Err(err) => {
            naming_checks::scan_history_noise_with_ast(rel, text, None, &mut out.findings);
            if rel.starts_with("crates/") {
                out.findings.push(Finding::error(
                    rel,
                    err.span().start().line,
                    "rust-parse-error",
                    format!("Failed to parse Rust file with syn: {err}"),
                    "Fix the Rust syntax error before running checks.",
                ));
            }
        }
    }
}

fn scan_workspace_parallel(
    idx: &WorkspaceIndex,
) -> Result<(Vec<Finding>, ParallelRustMeta), String> {
    let entries: Vec<(&str, &str)> = idx
        .files
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let workers = workspace::worker_count(entries.len());
    let chunk_size = entries.len().div_ceil(workers).max(1);

    let mut findings = Vec::new();
    let mut optimistic_prod = Vec::new();
    let mut mod_decls = BTreeMap::new();
    let mut orphan_refs = BTreeMap::new();
    let mut crate_rust_idents = BTreeMap::new();

    if !entries.is_empty() {
        std::thread::scope(|scope| -> Result<(), String> {
            let handles: Vec<_> = entries
                .chunks(chunk_size)
                .map(|chunk| {
                    scope.spawn(move || {
                        let mut out = ChunkScanResult::default();
                        for &(rel, text) in chunk {
                            scan_chunk_entry(rel, text, &mut out);
                        }
                        out
                    })
                })
                .collect();

            for handle in handles {
                let part = handle
                    .join()
                    .map_err(|_| "workspace scan worker thread panicked".to_owned())?;
                findings.extend(part.findings);
                optimistic_prod.extend(part.optimistic_prod);
                mod_decls.extend(part.mod_decls);
                orphan_refs.extend(part.orphan_refs);
                crate_rust_idents.extend(part.crate_rust_idents);
            }
            Ok(())
        })?;
    }

    let crate_test_modules = workspace::compute_test_modules_from_decls(&mod_decls);
    for (rel, prod_hits) in optimistic_prod {
        if !crate_test_modules.contains(&rel) {
            findings.extend(prod_hits);
        }
    }
    findings.extend(lint_cfg_test_files_parallel(idx, &crate_test_modules)?);

    let meta = ParallelRustMeta {
        crate_test_modules,
        orphan_refs,
        crate_rust_idents,
    };
    Ok((findings, meta))
}

fn lint_cfg_test_files_parallel(
    idx: &WorkspaceIndex,
    crate_test_modules: &BTreeSet<String>,
) -> Result<Vec<Finding>, String> {
    let targets: Vec<(&str, &str)> = crate_test_modules
        .iter()
        .filter_map(|rel| idx.get(rel).map(|src| (rel.as_str(), src)))
        .collect();
    if targets.is_empty() {
        return Ok(Vec::new());
    }
    let workers = workspace::worker_count(targets.len());
    let chunk_size = targets.len().div_ceil(workers);
    let mut findings = Vec::new();
    std::thread::scope(|scope| -> Result<(), String> {
        let handles: Vec<_> = targets
            .chunks(chunk_size)
            .map(|chunk| {
                scope.spawn(move || {
                    let mut local = Vec::new();
                    for &(rel, text) in chunk {
                        if let Ok(ast) = syn::parse_file(text) {
                            visitor::lint_file(rel, text, &ast, true, &mut local);
                        }
                    }
                    local
                })
            })
            .collect();
        for handle in handles {
            let part = handle
                .join()
                .map_err(|_| "cfg(test) lint worker thread panicked".to_owned())?;
            findings.extend(part);
        }
        Ok(())
    })?;
    Ok(findings)
}

fn run_formatting_check(repo_root: &Path) -> Vec<Finding> {
    let mut findings = Vec::new();
    match run_cmd("cargo", &["fmt", "--all", "--", "--check"], repo_root) {
        Ok(out) if out.status.success() => {}
        Ok(out) => {
            let stderr = String::from_utf8_lossy(&out.stderr);
            let stdout = String::from_utf8_lossy(&out.stdout);
            let detail = if stderr.trim().is_empty() {
                stdout.trim().to_owned()
            } else {
                stderr.trim().to_owned()
            };
            findings.push(Finding::error(
                "Cargo.toml",
                1,
                "rustfmt",
                format!("Rust formatting drift detected: {detail}"),
                "Run `cargo fmt --all`.",
            ));
        }
        Err(err) => {
            findings.push(Finding::error(
                "Cargo.toml",
                1,
                "rustfmt",
                format!("Failed to run cargo fmt: {err}"),
                "Ensure rustfmt is installed.",
            ));
        }
    }
    findings
}

fn sort_findings(findings: &mut [Finding]) {
    findings.sort_by(|a, b| {
        a.file
            .cmp(&b.file)
            .then_with(|| a.line.cmp(&b.line))
            .then_with(|| a.rule.cmp(&b.rule))
            .then_with(|| a.message.cmp(&b.message))
    });
}

/// Lints an in-memory map of `repo-relative-path -> source`.
#[must_use]
pub fn lint_source_map(sources: &BTreeMap<String, String>) -> Vec<Finding> {
    let mut parsed: BTreeMap<String, syn::File> = BTreeMap::new();
    let mut findings: Vec<Finding> = Vec::new();

    for (rel, src) in sources {
        match syn::parse_file(src) {
            Ok(ast) => {
                parsed.insert(rel.clone(), ast);
            }
            Err(err) => {
                let line = err.span().start().line;
                findings.push(Finding::error(
                    rel,
                    line,
                    "rust-parse-error",
                    format!("Failed to parse Rust file with syn: {err}"),
                    "Fix the Rust syntax error before running checks.",
                ));
            }
        }
    }

    let test_modules = workspace::compute_test_modules(&parsed);

    for (rel, ast) in &parsed {
        let is_test_file = workspace::is_integration_test_path(rel) || test_modules.contains(rel);
        let src = sources.get(rel).map_or("", String::as_str);
        visitor::lint_file(rel, src, ast, is_test_file, &mut findings);
    }

    sort_findings(&mut findings);
    findings
}
