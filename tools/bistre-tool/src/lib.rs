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
use crate::workspace::WorkspaceIndex;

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
    let idx = WorkspaceIndex::load(repo_root, staged)?;
    let mut findings = scan_workspace_text_parallel(&idx);

    for (rel, text) in &idx.files {
        let ast = idx.rust_asts.get(rel);
        naming_checks::scan_history_noise_with_ast(rel, text, ast, &mut findings);
    }
    naming_checks::check_repo_file_names(&idx.tracked_paths, &mut findings);

    for (rel, line, msg) in &idx.crate_parse_errors {
        findings.push(Finding::error(
            rel,
            *line,
            "rust-parse-error",
            format!("Failed to parse Rust file with syn: {msg}"),
            "Fix the Rust syntax error before running checks.",
        ));
    }
    for (rel, ast) in &idx.rust_asts {
        if !rel.starts_with("crates/") {
            continue;
        }
        let is_test_file = idx.is_crate_test_file(rel);
        let src = idx.get(rel).unwrap_or("");
        visitor::lint_file(rel, src, ast, is_test_file, &mut findings);
    }

    if !staged {
        text_checks::check_version_sync(repo_root, &mut findings);
        text_checks::check_rust_toolchain_sync(repo_root, &mut findings);
        doc_checks::verify_readme_toolchain_parity(repo_root, &mut findings);
        text_checks::check_analysis_options_excludes(repo_root, &mut findings);
        allowlist_checks::check_stale_guard_allowlists_with_index(&idx, &mut findings);
        lints_registry_checks::check_bistre_lints_registry_sync_with_index(&idx, &mut findings);
        doc_checks::check_doc_links_with_index(&idx, &mut findings);
        doc_checks::check_doc_refs_with_index(&idx, &mut findings);
        workflow_checks::run_all_workflow_checks(&idx, &mut findings);
        if let Some(json_text) = idx.get("docs/tokens/sepia_palettes.json") {
            color_checks::check_sepia_palettes_json(
                "docs/tokens/sepia_palettes.json",
                json_text,
                &mut findings,
            );
        }
        asset_checks::check_flutter_assets_with_index(&idx, &mut findings);
        orphan_checks::check_orphaned_rust_files_with_index(&idx, &mut findings);
        orphan_checks::check_dead_c_abi_exports_with_index(&idx, &mut findings);
        settings_checks::check_dead_app_settings_fields_with_index(&idx, &mut findings);
        settings_checks::check_settings_ui_parity_with_index(&idx, &mut findings);
        host_guards::check_host_channel_method_parity_with_index(&idx, &mut findings);
        findings.extend(i18n::check_i18n_with_index(&idx));
    }

    if with_fmt {
        check_formatting(repo_root, &mut findings);
    }

    sort_findings(&mut findings);
    Ok(findings)
}

fn scan_workspace_text_parallel(idx: &WorkspaceIndex) -> Vec<Finding> {
    let entries: Vec<(&str, &str)> = idx
        .files
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    if entries.is_empty() {
        return Vec::new();
    }
    let workers = std::thread::available_parallelism()
        .map_or(4, std::num::NonZeroUsize::get)
        .clamp(1, 8);
    let chunk_size = entries.len().div_ceil(workers);
    let mut findings = Vec::new();

    std::thread::scope(|scope| {
        let handles: Vec<_> = entries
            .chunks(chunk_size)
            .map(|chunk| {
                scope.spawn(move || {
                    let mut local = Vec::new();
                    for &(rel, text) in chunk {
                        text_checks::scan_text_file(rel, text, &mut local);
                    }
                    local
                })
            })
            .collect();

        for handle in handles {
            if let Ok(part) = handle.join() {
                findings.extend(part);
            }
        }
    });
    findings
}

fn check_formatting(repo_root: &Path, findings: &mut Vec<Finding>) {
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

    let test_modules = compute_test_modules(&parsed);

    for (rel, ast) in &parsed {
        let is_test_file = is_integration_test_path(rel) || test_modules.contains(rel);
        let src = sources.get(rel).map_or("", String::as_str);
        visitor::lint_file(rel, src, ast, is_test_file, &mut findings);
    }

    sort_findings(&mut findings);
    findings
}

/// Reads the given repo-relative `.rs` paths from `repo_root` and runs all AST checks.
pub fn lint_repo_files(repo_root: &Path, rel_paths: &[String]) -> Result<Vec<Finding>, String> {
    let mut sources = BTreeMap::new();
    for rel in rel_paths {
        if !Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let full = repo_root.join(rel);
        let content = std::fs::read_to_string(&full)
            .map_err(|err| format!("failed to read {}: {err}", full.display()))?;
        sources.insert(rel.clone(), content);
    }
    Ok(lint_source_map(&sources))
}

/// Determines which files are genuine `#[cfg(test)]` external modules by walking `syn::Item::Mod`,
/// propagating `#[cfg(test)]` transitively to child `mod` declarations inside test-only files.
pub(crate) fn compute_test_modules(parsed: &BTreeMap<String, syn::File>) -> BTreeSet<String> {
    let mut known_test_files: BTreeSet<String> = BTreeSet::new();
    loop {
        let mut cfg_test_targets: BTreeSet<String> = BTreeSet::new();
        let mut non_test_targets: BTreeSet<String> = BTreeSet::new();
        for (parent_rel, ast) in parsed {
            let parent_is_test =
                is_integration_test_path(parent_rel) || known_test_files.contains(parent_rel);
            collect_external_mod_decls(
                parent_rel,
                &ast.items,
                parent_is_test,
                &mut cfg_test_targets,
                &mut non_test_targets,
            );
        }
        let next: BTreeSet<String> = cfg_test_targets
            .difference(&non_test_targets)
            .cloned()
            .collect();
        if next == known_test_files {
            return known_test_files;
        }
        known_test_files = next;
    }
}

fn collect_external_mod_decls(
    parent_rel: &str,
    items: &[syn::Item],
    in_cfg_test: bool,
    cfg_test_targets: &mut BTreeSet<String>,
    non_test_targets: &mut BTreeSet<String>,
) {
    for item in items {
        let syn::Item::Mod(item_mod) = item else {
            continue;
        };
        let item_is_test = in_cfg_test || checks::has_cfg_test(&item_mod.attrs);
        if let Some((_, inner_items)) = &item_mod.content {
            collect_external_mod_decls(
                parent_rel,
                inner_items,
                item_is_test,
                cfg_test_targets,
                non_test_targets,
            );
            continue;
        }
        for target in resolve_mod_targets(parent_rel, item_mod) {
            if item_is_test {
                cfg_test_targets.insert(target);
            } else {
                non_test_targets.insert(target);
            }
        }
    }
}

fn resolve_mod_targets(parent_rel: &str, item_mod: &syn::ItemMod) -> Vec<String> {
    let parent_dir = match parent_rel.rsplit_once('/') {
        Some((dir, _)) => dir,
        None => "",
    };
    let parent_name = match parent_rel.rsplit_once('/') {
        Some((_, name)) => name,
        None => parent_rel,
    };

    if let Some(explicit_path) = checks::extract_path_attr(&item_mod.attrs) {
        let joined = if parent_dir.is_empty() {
            explicit_path
        } else {
            format!("{parent_dir}/{explicit_path}")
        };
        return vec![normalize_rel_path(&joined)];
    }

    let mod_name = item_mod.ident.to_string();
    let is_root_mod = matches!(parent_name, "lib.rs" | "main.rs" | "mod.rs");
    let base_dir = if is_root_mod {
        parent_dir.to_owned()
    } else {
        let stem = parent_name.strip_suffix(".rs").unwrap_or(parent_name);
        if parent_dir.is_empty() {
            stem.to_owned()
        } else {
            format!("{parent_dir}/{stem}")
        }
    };

    let join = |sub: &str| -> String {
        if base_dir.is_empty() {
            sub.to_owned()
        } else {
            format!("{base_dir}/{sub}")
        }
    };
    vec![
        normalize_rel_path(&join(&format!("{mod_name}.rs"))),
        normalize_rel_path(&join(&format!("{mod_name}/mod.rs"))),
    ]
}

fn normalize_rel_path(raw: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            other => parts.push(other),
        }
    }
    parts.join("/")
}

pub(crate) fn is_integration_test_path(rel: &str) -> bool {
    rel.contains("/tests/") || rel.starts_with("tests/")
}

pub(crate) fn normalize_posix_rel(raw: &str) -> String {
    normalize_rel_path(&raw.replace('\\', "/"))
}
