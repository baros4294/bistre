//! Single-pass workspace index caching tracked files, parsed Rust ASTs, and test-module sets.
//!
//! `bistre-tool check` loads every UTF-8 tracked file once (in parallel across worker threads)
//! and parses every Rust source file with `syn::parse_file` once so AST lints, orphan checks,
//! settings checks, test-name hygiene, asset checks, and i18n checks share one snapshot.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use crate::io_util::{list_staged_blobs, list_workspace_paths, read_string_opt};
use crate::{compute_test_modules, is_integration_test_path};

const SKIP_READ_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".zip", ".apk", ".so", ".dll", ".exe", ".bin", ".pdf", ".wav", ".mp3", ".mp4", ".ogg", ".flac",
    ".vec", ".gz", ".jar", ".class",
];

fn is_binary_ext(rel: &str) -> bool {
    let lower = rel.to_ascii_lowercase();
    SKIP_READ_EXTS.iter().any(|ext| lower.ends_with(ext))
}

fn is_rs_file(rel: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
}

/// Cached repository snapshot built once per `bistre-tool check` run.
pub(crate) struct WorkspaceIndex {
    pub(crate) repo_root: PathBuf,
    pub(crate) tracked_paths: Vec<String>,
    pub(crate) files: BTreeMap<String, String>,
    pub(crate) rust_asts: BTreeMap<String, syn::File>,
    pub(crate) crate_parse_errors: Vec<(String, usize, String)>,
    pub(crate) crate_test_modules: BTreeSet<String>,
}

impl WorkspaceIndex {
    /// Loads tracked (or staged) UTF-8 files in parallel and parses all Rust files once.
    pub(crate) fn load(repo_root: &Path, staged: bool) -> Result<Self, String> {
        let (tracked_paths, files) = if staged {
            let blobs = list_staged_blobs(repo_root)?;
            let paths: Vec<String> = blobs.keys().cloned().collect();
            (paths, blobs)
        } else {
            let paths = list_workspace_paths(repo_root)?;
            let loaded = read_text_files_parallel(repo_root, &paths);
            (paths, loaded)
        };

        let mut rust_asts = BTreeMap::new();
        let mut crate_asts = BTreeMap::new();
        let mut crate_parse_errors = Vec::new();

        for (rel, src) in &files {
            if !is_rs_file(rel) {
                continue;
            }
            let is_crate = rel.starts_with("crates/");
            let needs_ast = is_crate || rel.starts_with("tools/");
            if !needs_ast {
                continue;
            }
            match syn::parse_file(src) {
                Ok(ast) => {
                    if is_crate {
                        crate_asts.insert(rel.clone(), ast);
                    } else {
                        rust_asts.insert(rel.clone(), ast);
                    }
                }
                Err(err) => {
                    if is_crate {
                        crate_parse_errors.push((
                            rel.clone(),
                            err.span().start().line,
                            err.to_string(),
                        ));
                    }
                }
            }
        }

        let crate_test_modules = compute_test_modules(&crate_asts);
        rust_asts.extend(crate_asts);

        Ok(Self {
            repo_root: repo_root.to_path_buf(),
            tracked_paths,
            files,
            rust_asts,
            crate_parse_errors,
            crate_test_modules,
        })
    }

    /// Returns cached UTF-8 contents for `rel`, if tracked and readable.
    #[must_use]
    pub(crate) fn get(&self, rel: &str) -> Option<&str> {
        self.files.get(rel).map(String::as_str)
    }

    /// Returns true if `rel` is a tracked test file (integration test or `#[cfg(test)]` module).
    #[must_use]
    pub(crate) fn is_crate_test_file(&self, rel: &str) -> bool {
        is_integration_test_path(rel) || self.crate_test_modules.contains(rel)
    }

    /// Iterates `(rel, src)` for non-generated `.dart` files under `apps/bistre_app/lib/`.
    pub(crate) fn dart_lib_files(&self) -> impl Iterator<Item = (&str, &str)> {
        self.files.iter().filter_map(|(rel, src)| {
            crate::scan_util::is_prod_dart_file(rel).then_some((rel.as_str(), src.as_str()))
        })
    }

    /// Iterates `(rel, src)` for all `.dart` files under `apps/bistre_app/lib/` (including `.g.dart`).
    pub(crate) fn all_dart_lib_files(&self) -> impl Iterator<Item = (&str, &str)> {
        self.files.iter().filter_map(|(rel, src)| {
            (rel.starts_with("apps/bistre_app/lib/")
                && Path::new(rel)
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("dart")))
            .then_some((rel.as_str(), src.as_str()))
        })
    }
}

fn read_text_files_parallel(repo_root: &Path, paths: &[String]) -> BTreeMap<String, String> {
    let text_candidates: Vec<&String> = paths.iter().filter(|p| !is_binary_ext(p)).collect();
    if text_candidates.is_empty() {
        return BTreeMap::new();
    }

    let workers = std::thread::available_parallelism()
        .map_or(4, std::num::NonZeroUsize::get)
        .clamp(1, 8);
    let chunk_size = text_candidates.len().div_ceil(workers);

    let mut out = BTreeMap::new();
    std::thread::scope(|scope| {
        let handles: Vec<_> = text_candidates
            .chunks(chunk_size)
            .map(|chunk| {
                scope.spawn(move || {
                    let mut local = Vec::with_capacity(chunk.len());
                    for rel in chunk {
                        if let Some(text) = read_string_opt(&repo_root.join(rel)) {
                            local.push(((*rel).clone(), text));
                        }
                    }
                    local
                })
            })
            .collect();

        for handle in handles {
            if let Ok(entries) = handle.join() {
                for (rel, text) in entries {
                    out.insert(rel, text);
                }
            }
        }
    });
    out
}
