//! Pure-AST (`syn`) static analyzer for Bistre Rust crates.
//!
//! Replaces regex-based `rustProdPart()` truncation and `isRustTestModule()` heuristics with
//! exact `syn` AST inspection so `#[cfg(test)]` blocks never hide trailing production code.

mod attr_checks;
mod checks;
pub mod guard;
mod visitor;
pub mod workspace_scan;
mod workspace_text_rules;

#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::{Deserialize, Serialize};

/// One structured AST or guard lint finding, serialized as JSONL.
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

/// Exact generated Rust files exempted from hand-written AST rules.
pub const EXACT_GENERATED_RUST_FILES: &[&str] = &["crates/bistre-ffi/src/frb_generated.rs"];

/// Audited Rust files permitted to use an audited `unsafe_code` expect attribute.
pub const AUDITED_UNSAFE_FILES: &[&str] = &[
    // Audited Win32 owner-only protected DACL shim shared across protocol and crypto.
    "crates/bistre-protocol/src/win32_acl.rs",
    "crates/bistre-crypto/src/lib.rs",
    "crates/bistre-crypto/src/containment.rs",
    // Audited Win32/POSIX handle verification and no-follow confinement shims.
    "crates/bistre-crypto/src/fs_confinement.rs",
    "crates/bistre-crypto/src/pipe_identity.rs",
    // Isolated integration-test counting #[global_allocator] for office text heap-cap tests.
    "crates/bistre-core/tests/office_text_alloc.rs",
    "crates/bistre-daemon/src/main.rs",
    "crates/bistre-daemon/src/power_win32.rs",
    "crates/bistre-ffi/src/lib.rs",
];

/// Lints an in-memory map of `repo-relative-path -> source` (used for both disk scans and
/// staged git-index blobs in `.githooks/pre-commit`).
#[must_use]
pub fn lint_source_map(sources: &BTreeMap<String, String>) -> Vec<Finding> {
    let mut parsed: BTreeMap<String, syn::File> = BTreeMap::new();
    let mut findings: Vec<Finding> = Vec::new();

    for (rel, src) in sources {
        if EXACT_GENERATED_RUST_FILES.contains(&rel.as_str()) {
            continue;
        }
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
                    "Fix the Rust syntax error before running guards.",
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

    findings.sort_by(|a, b| {
        a.file
            .cmp(&b.file)
            .then_with(|| a.line.cmp(&b.line))
            .then_with(|| a.rule.cmp(&b.rule))
            .then_with(|| a.message.cmp(&b.message))
    });
    findings
}

/// Reads the given repo-relative `.rs` paths from `repo_root` and runs all AST checks.
pub fn lint_repo_files(repo_root: &Path, rel_paths: &[String]) -> Result<Vec<Finding>, String> {
    let mut sources = BTreeMap::new();
    for rel in rel_paths {
        if !Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
            || EXACT_GENERATED_RUST_FILES.contains(&rel.as_str())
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

/// Determines which files are genuine `#[cfg(test)]` external modules by walking the actual
/// `syn::Item::Mod` graph across parent files.
///
/// Unlike filename heuristics (`*_tests.rs` / `tests.rs`), a file is only marked test-only if
/// EVERY external `mod ...;` declaration targeting it carries `#[cfg(test)]`, and at least one
/// such `#[cfg(test)]` declaration exists.
fn compute_test_modules(parsed: &BTreeMap<String, syn::File>) -> BTreeSet<String> {
    let mut cfg_test_targets: BTreeSet<String> = BTreeSet::new();
    let mut non_test_targets: BTreeSet<String> = BTreeSet::new();

    for (parent_rel, ast) in parsed {
        collect_external_mod_decls(
            parent_rel,
            &ast.items,
            false,
            &mut cfg_test_targets,
            &mut non_test_targets,
        );
    }

    cfg_test_targets
        .difference(&non_test_targets)
        .cloned()
        .collect()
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
        let targets = resolve_mod_targets(parent_rel, item_mod);
        for target in targets {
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

pub(crate) fn collect_file_mod_decls(parent_rel: &str, ast: &syn::File) -> Vec<(String, bool)> {
    let mut cfg_test_targets = BTreeSet::new();
    let mut non_test_targets = BTreeSet::new();
    collect_external_mod_decls(
        parent_rel,
        &ast.items,
        false,
        &mut cfg_test_targets,
        &mut non_test_targets,
    );
    let mut out = Vec::with_capacity(cfg_test_targets.len() + non_test_targets.len());
    for target in cfg_test_targets {
        out.push((target, true));
    }
    for target in non_test_targets {
        out.push((target, false));
    }
    out
}

pub(crate) fn lint_parsed_file(
    rel: &str,
    src: &str,
    ast: &syn::File,
    is_test_file: bool,
) -> Vec<Finding> {
    let mut findings = Vec::new();
    visitor::lint_file(rel, src, ast, is_test_file, &mut findings);
    findings
}

pub(crate) fn is_integration_test_path(rel: &str) -> bool {
    rel.contains("/tests/") || rel.starts_with("tests/")
}
