//! Single-pass `Send + Sync` workspace index caching tracked files and extracted Rust metadata.
//!
//! `bistre-tool check` and `bistre-tool i18n-check` load tracked UTF-8 files once in parallel.
//! Non-`Send` `syn::File` trees are parsed and dropped inside worker threads so only compact
//! `Send + Sync` metadata (`crate_test_modules`, `orphan_refs`, `crate_rust_idents`) is retained.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use crate::checks;
use crate::dart_index::{self, DartFileIndex};
use crate::io_util::{
    collect_files_skipping, list_staged_blobs, list_workspace_paths, path_is_dir, path_is_file,
    read_string_opt,
};
use crate::scan_util::is_binary_ext;
use crate::{orphan_checks, settings_checks};

pub(crate) type ExternalModDecls = Vec<(bool, Vec<String>)>;

const WALK_SKIP_DIRS: &[&str] = &[".git", "target", ".dart_tool", "build", ".gradle"];

const CORE_ROOT_DOCS: &[&str] = &[
    "AGENTS.md",
    "SOUL.md",
    "README.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "THIRD_PARTY_NOTICES.md",
];

pub(crate) fn is_rs_file(rel: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
}

/// Cached `Send + Sync` repository snapshot built once per `bistre-tool` run (or test directory).
#[derive(Debug)]
pub struct WorkspaceIndex {
    pub(crate) repo_root: PathBuf,
    pub(crate) tracked_paths: Vec<String>,
    pub(crate) files: BTreeMap<String, String>,
    pub(crate) crate_test_modules: BTreeSet<String>,
    pub(crate) orphan_refs: BTreeMap<String, Vec<String>>,
    pub(crate) crate_rust_idents: BTreeMap<String, BTreeSet<String>>,
    pub(crate) app_settings_fields: Vec<settings_checks::AppSettingFieldMeta>,
    pub(crate) settings_ui_anchors: BTreeMap<String, String>,
    pub(crate) c_abi_exports: BTreeMap<String, Vec<orphan_checks::c_abi::CAbiExport>>,
    pub(crate) dart_index: BTreeMap<String, DartFileIndex>,
}

impl WorkspaceIndex {
    /// Loads tracked (or staged) UTF-8 files in parallel without parsing Rust ASTs.
    pub(crate) fn load_files(repo_root: &Path, staged: bool) -> Result<Self, String> {
        let (tracked_paths, files) = if staged {
            let blobs = list_staged_blobs(repo_root)?;
            let paths: Vec<String> = blobs.keys().cloned().collect();
            (paths, blobs)
        } else {
            let paths = list_workspace_paths(repo_root)?;
            let loaded = read_text_files_parallel(repo_root, &paths)?;
            (paths, loaded)
        };
        let mut idx = Self::from_files_only(repo_root, tracked_paths, files);
        if !staged {
            idx.dart_index = dart_index::build_dart_index(&idx.files)?;
        }
        Ok(idx)
    }

    /// Loads tracked UTF-8 files via `git ls-files` when `repo_root` is a git repository or
    /// worktree, falling back to a direct directory walk for non-git trees (skips Rust AST parsing).
    pub(crate) fn load_or_walk(repo_root: &Path) -> Result<Self, String> {
        let git_marker = repo_root.join(".git");
        if path_is_dir(&git_marker) || path_is_file(&git_marker) {
            Self::load_files(repo_root, false)
        } else {
            Self::walk_files_only(repo_root)
        }
    }

    /// Builds a complete `WorkspaceIndex` by walking `repo_root` directly (used by unit tests).
    #[must_use]
    pub fn from_dir(repo_root: &Path) -> Self {
        let tracked_paths = collect_walk_paths(repo_root);
        let text_candidates: Vec<&String> =
            tracked_paths.iter().filter(|p| !is_binary_ext(p)).collect();
        let files: BTreeMap<String, String> = read_text_files_chunk(repo_root, &text_candidates)
            .into_iter()
            .collect();
        let mut idx = Self::from_files_only(repo_root, tracked_paths, files);
        if let Ok(dart_index) = dart_index::build_dart_index(&idx.files) {
            idx.dart_index = dart_index;
        }
        idx.populate_rust_meta();
        idx
    }

    fn walk_files_only(repo_root: &Path) -> Result<Self, String> {
        let tracked_paths = collect_walk_paths(repo_root);
        let files = read_text_files_parallel(repo_root, &tracked_paths)?;
        let mut idx = Self::from_files_only(repo_root, tracked_paths, files);
        idx.dart_index = dart_index::build_dart_index(&idx.files)?;
        Ok(idx)
    }

    fn from_files_only(
        repo_root: &Path,
        tracked_paths: Vec<String>,
        files: BTreeMap<String, String>,
    ) -> Self {
        Self {
            repo_root: repo_root.to_path_buf(),
            tracked_paths,
            files,
            crate_test_modules: BTreeSet::new(),
            orphan_refs: BTreeMap::new(),
            crate_rust_idents: BTreeMap::new(),
            app_settings_fields: Vec::new(),
            settings_ui_anchors: BTreeMap::new(),
            c_abi_exports: BTreeMap::new(),
            dart_index: BTreeMap::new(),
        }
    }

    fn populate_rust_meta(&mut self) {
        let mut mod_decls = BTreeMap::new();
        let mut orphan_refs = BTreeMap::new();
        let mut crate_rust_idents = BTreeMap::new();
        let mut app_settings_fields = Vec::new();
        let mut settings_ui_anchors = BTreeMap::new();
        let mut c_abi_exports = BTreeMap::new();

        for (rel, src) in &self.files {
            if !is_rs_file(rel) || !(rel.starts_with("crates/") || rel.starts_with("tools/")) {
                continue;
            }
            let Ok(ast) = syn::parse_file(src) else {
                continue;
            };
            let src_rel = orphan_checks::crate_src_root(rel);
            let is_root = src_rel
                .as_deref()
                .is_some_and(|s| orphan_checks::is_crate_root(s, rel));
            let decls = extract_external_mod_decls(rel, is_root, &ast);
            if src_rel.is_some() {
                let refs = orphan_checks::collect_referenced_files_with_mods(rel, &decls, &ast);
                orphan_refs.insert(rel.clone(), refs);
            }
            if rel.starts_with("crates/") {
                mod_decls.insert(rel.clone(), decls);
                if let Some(idents) = settings_checks::extract_crate_idents(rel, &ast) {
                    crate_rust_idents.insert(rel.clone(), idents);
                }
                if let Some(fields) = settings_checks::extract_app_settings_meta(rel, &ast) {
                    app_settings_fields = fields;
                }
                if let Some(anchors) = settings_checks::extract_settings_ui_anchors(rel, &ast) {
                    settings_ui_anchors.extend(anchors);
                }
                if let Some(exports) = orphan_checks::c_abi::extract_c_abi_exports(rel, &ast) {
                    c_abi_exports.insert(rel.clone(), exports);
                }
            }
        }

        self.crate_test_modules = compute_test_modules_from_decls(&mod_decls);
        self.orphan_refs = orphan_refs;
        self.crate_rust_idents = crate_rust_idents;
        self.app_settings_fields = app_settings_fields;
        self.settings_ui_anchors = settings_ui_anchors;
        self.c_abi_exports = c_abi_exports;
    }

    /// Returns cached UTF-8 contents for `rel`, if tracked and readable.
    #[must_use]
    pub(crate) fn get(&self, rel: &str) -> Option<&str> {
        self.files.get(rel).map(String::as_str)
    }

    /// Returns precomputed Dart lexical facts for `rel`, if indexed.
    #[must_use]
    pub(crate) fn dart_file_index(&self, rel: &str) -> Option<&DartFileIndex> {
        self.dart_index.get(rel)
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

    /// Iterates sorted `(rel, text)` for top-level workflow YAML files under `.github/workflows/`.
    pub(crate) fn workflow_files(&self) -> impl Iterator<Item = (&str, &str)> {
        self.files.iter().filter_map(|(rel, src)| {
            let name = rel.strip_prefix(".github/workflows/")?;
            let is_yaml = !name.contains('/')
                && Path::new(name).extension().is_some_and(|x| {
                    x.eq_ignore_ascii_case("yml") || x.eq_ignore_ascii_case("yaml")
                });
            is_yaml.then_some((rel.as_str(), src.as_str()))
        })
    }

    /// Returns the sorted list of core markdown docs tracked in this index:
    /// root docs, top-level `docs/*.md`, and `.agents/skills/*/SKILL.md`.
    #[must_use]
    pub(crate) fn doc_files(&self) -> Vec<String> {
        let mut out: Vec<String> = CORE_ROOT_DOCS.iter().map(|&s| s.to_owned()).collect();
        for rel in self.files.keys() {
            if let Some(name) = rel.strip_prefix("docs/")
                && !name.contains('/')
                && Path::new(name)
                    .extension()
                    .is_some_and(|x| x.eq_ignore_ascii_case("md"))
            {
                out.push(rel.clone());
            }
        }
        for rel in self.files.keys() {
            if let Some(rest) = rel.strip_prefix(".agents/skills/")
                && let Some(dir_name) = rest.strip_suffix("/SKILL.md")
                && !dir_name.is_empty()
                && !dir_name.contains('/')
            {
                out.push(rel.clone());
            }
        }
        out
    }
}

pub(crate) fn worker_count(len: usize) -> usize {
    if len < 8 {
        return 1;
    }
    std::thread::available_parallelism()
        .map_or(4, std::num::NonZeroUsize::get)
        .clamp(1, 8)
}

fn collect_walk_paths(repo_root: &Path) -> Vec<String> {
    let mut tracked_paths: Vec<String> = collect_files_skipping(repo_root, WALK_SKIP_DIRS)
        .into_iter()
        .filter_map(|p| match p.strip_prefix(repo_root) {
            Ok(rel) => Some(normalize_posix_rel(&rel.to_string_lossy())),
            Err(_) => None,
        })
        .collect();
    tracked_paths.sort();
    tracked_paths
}

fn read_text_files_chunk(repo_root: &Path, chunk: &[&String]) -> Vec<(String, String)> {
    let mut local = Vec::with_capacity(chunk.len());
    for rel in chunk {
        if let Some(text) = read_string_opt(&repo_root.join(rel)) {
            local.push(((*rel).clone(), text));
        }
    }
    local
}

fn read_text_files_parallel(
    repo_root: &Path,
    paths: &[String],
) -> Result<BTreeMap<String, String>, String> {
    let text_candidates: Vec<&String> = paths.iter().filter(|p| !is_binary_ext(p)).collect();
    if text_candidates.is_empty() {
        return Ok(BTreeMap::new());
    }

    let workers = worker_count(text_candidates.len());
    let chunk_size = text_candidates.len().div_ceil(workers);
    let mut out = BTreeMap::new();
    std::thread::scope(|scope| -> Result<(), String> {
        let handles: Vec<_> = text_candidates
            .chunks(chunk_size)
            .map(|chunk| scope.spawn(move || read_text_files_chunk(repo_root, chunk)))
            .collect();

        for handle in handles {
            let entries = handle
                .join()
                .map_err(|_| "workspace file reader worker thread panicked".to_owned())?;
            for (rel, text) in entries {
                out.insert(rel, text);
            }
        }
        Ok(())
    })?;
    Ok(out)
}

/// Extracts external `mod` declarations from `ast` as `(local_cfg_test, candidate_paths)`,
/// tracking both `#[cfg(test)]` propagation and nested inline `mod` directory segments in one walk.
pub(crate) fn extract_external_mod_decls(
    parent_rel: &str,
    is_root: bool,
    ast: &syn::File,
) -> ExternalModDecls {
    let mut out = Vec::new();
    let mut inline_dirs = Vec::new();
    collect_external_mod_decls(
        parent_rel,
        is_root,
        &ast.items,
        false,
        &mut inline_dirs,
        &mut out,
    );
    out
}

/// Determines which files are genuine `#[cfg(test)]` external modules from extracted `mod`
/// declarations, propagating `#[cfg(test)]` transitively to child `mod` declarations.
pub(crate) fn compute_test_modules_from_decls(
    decls: &BTreeMap<String, ExternalModDecls>,
) -> BTreeSet<String> {
    let mut known_test_files: BTreeSet<String> = BTreeSet::new();
    loop {
        let mut cfg_test_targets: BTreeSet<String> = BTreeSet::new();
        let mut non_test_targets: BTreeSet<String> = BTreeSet::new();
        for (parent_rel, entries) in decls {
            let parent_is_test =
                is_integration_test_path(parent_rel) || known_test_files.contains(parent_rel);
            for (local_cfg_test, targets) in entries {
                let is_test = parent_is_test || *local_cfg_test;
                for target in targets {
                    if is_test {
                        cfg_test_targets.insert(target.clone());
                    } else {
                        non_test_targets.insert(target.clone());
                    }
                }
            }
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

/// Determines which files are genuine `#[cfg(test)]` external modules by walking `syn::Item::Mod`,
/// propagating `#[cfg(test)]` transitively to child `mod` declarations inside test-only files.
pub(crate) fn compute_test_modules(parsed: &BTreeMap<String, syn::File>) -> BTreeSet<String> {
    let decls: BTreeMap<String, ExternalModDecls> = parsed
        .iter()
        .map(|(rel, ast)| {
            let is_root = orphan_checks::is_crate_root_path(rel);
            (rel.clone(), extract_external_mod_decls(rel, is_root, ast))
        })
        .collect();
    compute_test_modules_from_decls(&decls)
}

fn collect_external_mod_decls(
    parent_rel: &str,
    is_root: bool,
    items: &[syn::Item],
    in_cfg_test: bool,
    inline_dirs: &mut Vec<String>,
    out: &mut ExternalModDecls,
) {
    for item in items {
        let syn::Item::Mod(item_mod) = item else {
            continue;
        };
        let item_is_test = in_cfg_test || checks::has_cfg_test(&item_mod.attrs);
        if let Some((_, inner_items)) = &item_mod.content {
            let segment = checks::extract_path_attr(&item_mod.attrs)
                .unwrap_or_else(|| item_mod.ident.to_string());
            inline_dirs.push(segment);
            collect_external_mod_decls(
                parent_rel,
                is_root,
                inner_items,
                item_is_test,
                inline_dirs,
                out,
            );
            inline_dirs.pop();
            continue;
        }
        out.push((
            item_is_test,
            resolve_mod_targets(parent_rel, is_root, inline_dirs, item_mod),
        ));
    }
}

fn resolve_mod_targets(
    parent_rel: &str,
    is_root: bool,
    inline_dirs: &[String],
    item_mod: &syn::ItemMod,
) -> Vec<String> {
    let (parent_dir, parent_name) = match parent_rel.rsplit_once('/') {
        Some((dir, name)) => (dir, name),
        None => ("", parent_rel),
    };
    let is_root_mod = is_root || matches!(parent_name, "lib.rs" | "main.rs" | "mod.rs");
    let mut base = if is_root_mod {
        parent_dir.to_owned()
    } else {
        let stem = parent_name.strip_suffix(".rs").unwrap_or(parent_name);
        join_posix(parent_dir, stem)
    };
    for seg in inline_dirs {
        base = join_posix(&base, seg);
    }

    if let Some(explicit) = checks::extract_path_attr(&item_mod.attrs) {
        let mut targets = Vec::new();
        if inline_dirs.is_empty() {
            targets.push(normalize_posix_rel(&join_posix(parent_dir, &explicit)));
        } else {
            targets.push(normalize_posix_rel(&join_posix(&base, &explicit)));
            targets.push(normalize_posix_rel(&join_posix(parent_dir, &explicit)));
        }
        return targets;
    }

    let mod_name = item_mod.ident.to_string();
    vec![
        normalize_posix_rel(&join_posix(&base, &format!("{mod_name}.rs"))),
        normalize_posix_rel(&join_posix(&base, &format!("{mod_name}/mod.rs"))),
    ]
}

pub(crate) fn join_posix(base: &str, sub: &str) -> String {
    if base.is_empty() {
        sub.to_owned()
    } else {
        format!("{base}/{sub}")
    }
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
