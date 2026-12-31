//! Orphaned Rust source file and bidirectional C-ABI export parity guards for `bistre-tool`.

mod c_abi;

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::Path;

use syn::visit::{self, Visit};

use crate::Finding;
use crate::checks;
use crate::workspace::WorkspaceIndex;

pub use c_abi::check_dead_c_abi_exports;

/// Walks `crates/*/src/` and `tools/*/src/` in `idx` and flags any `.rs` file not reachable
/// from its crate's entry points (`lib.rs`, `main.rs`, `bin/*.rs`, or `bin/*/main.rs`).
pub fn check_orphaned_rust_files(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let mut crates_src: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for rel in &idx.tracked_paths {
        if !Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let Some(src_rel) = crate_src_root(rel) else {
            continue;
        };
        crates_src.entry(src_rel).or_default().insert(rel.clone());
    }

    for (src_rel, all_files) in &crates_src {
        check_crate_src(src_rel, all_files, idx, findings);
    }
}

pub(crate) fn crate_src_root(rel: &str) -> Option<String> {
    let mut parts = rel.split('/');
    let top = parts.next()?;
    if !matches!(top, "crates" | "tools") {
        return None;
    }
    let name = parts.next()?;
    if parts.next()? != "src" || parts.next().is_none() {
        return None;
    }
    Some(format!("{top}/{name}/src"))
}

fn check_crate_src(
    src_rel: &str,
    all_files: &BTreeSet<String>,
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) {
    let roots: Vec<String> = all_files
        .iter()
        .filter(|rel| is_crate_root(src_rel, rel))
        .cloned()
        .collect();
    let mut reachable: BTreeSet<String> = roots.iter().cloned().collect();
    let mut queue: VecDeque<String> = roots.into_iter().collect();

    while let Some(current) = queue.pop_front() {
        let Some(refs) = idx.orphan_refs.get(&current) else {
            continue;
        };
        for target in refs {
            if all_files.contains(target) && reachable.insert(target.clone()) {
                queue.push_back(target.clone());
            }
        }
    }

    for rel in all_files {
        if !reachable.contains(rel) {
            findings.push(Finding::error(
                rel,
                1,
                "orphaned-rust-file",
                format!(
                    "Rust source file `{rel}` is not reachable from any crate root (`lib.rs`, `main.rs`, or `bin/*.rs`)."
                ),
                "Delete unused files to remove complexity, or wire this file with `mod <name>;`, `#[path = \"...\"]`, or `include!(...)` (see `AGENTS.md` invariant 3).",
            ));
        }
    }
}

fn is_crate_root(src_rel: &str, rel: &str) -> bool {
    let Some(sub) = rel.strip_prefix(&format!("{src_rel}/")) else {
        return false;
    };
    if matches!(sub, "lib.rs" | "main.rs") {
        return true;
    }
    if let Some(bin_rest) = sub.strip_prefix("bin/") {
        return !bin_rest.contains('/')
            || (bin_rest.ends_with("/main.rs") && bin_rest.matches('/').count() == 1);
    }
    false
}

pub(crate) fn collect_referenced_files(
    src_rel: &str,
    parent_rel: &str,
    ast: &syn::File,
) -> Vec<String> {
    let mut out = Vec::new();
    let is_root = is_crate_root(src_rel, parent_rel);
    let mut inline_dirs = Vec::new();
    collect_mod_refs(parent_rel, is_root, &ast.items, &mut inline_dirs, &mut out);

    let parent_dir = parent_rel.rsplit_once('/').map_or("", |(d, _)| d);
    let mut include_visitor = IncludeMacroVisitor {
        parent_dir,
        targets: &mut out,
    };
    include_visitor.visit_file(ast);
    out
}

fn collect_mod_refs(
    parent_rel: &str,
    is_root: bool,
    items: &[syn::Item],
    inline_dirs: &mut Vec<String>,
    out: &mut Vec<String>,
) {
    for item in items {
        let syn::Item::Mod(item_mod) = item else {
            continue;
        };
        if let Some((_, inner_items)) = &item_mod.content {
            let segment = checks::extract_path_attr(&item_mod.attrs)
                .unwrap_or_else(|| item_mod.ident.to_string());
            inline_dirs.push(segment);
            collect_mod_refs(parent_rel, is_root, inner_items, inline_dirs, out);
            inline_dirs.pop();
            continue;
        }
        out.extend(resolve_mod_targets(
            parent_rel,
            is_root,
            inline_dirs,
            item_mod,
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
    let mut base = if is_root || parent_name == "mod.rs" {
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
            targets.push(crate::normalize_posix_rel(&join_posix(
                parent_dir, &explicit,
            )));
        } else {
            targets.push(crate::normalize_posix_rel(&join_posix(&base, &explicit)));
            targets.push(crate::normalize_posix_rel(&join_posix(
                parent_dir, &explicit,
            )));
        }
        return targets;
    }

    let mod_name = item_mod.ident.to_string();
    vec![
        crate::normalize_posix_rel(&join_posix(&base, &format!("{mod_name}.rs"))),
        crate::normalize_posix_rel(&join_posix(&base, &format!("{mod_name}/mod.rs"))),
    ]
}

fn join_posix(base: &str, sub: &str) -> String {
    if base.is_empty() {
        sub.to_owned()
    } else {
        format!("{base}/{sub}")
    }
}

struct IncludeMacroVisitor<'a> {
    parent_dir: &'a str,
    targets: &'a mut Vec<String>,
}

impl<'ast> Visit<'ast> for IncludeMacroVisitor<'_> {
    fn visit_macro(&mut self, mac: &'ast syn::Macro) {
        if mac.path.is_ident("include")
            && let Ok(lit) = syn::parse2::<syn::LitStr>(mac.tokens.clone())
        {
            self.targets.push(crate::normalize_posix_rel(&join_posix(
                self.parent_dir,
                &lit.value(),
            )));
        }
        visit::visit_macro(self, mac);
    }
}
