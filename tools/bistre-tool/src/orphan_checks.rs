//! Guard verifying every `.rs` file under `crates/*/src/` and `tools/*/src/` is reachable from a
//! crate root (`lib.rs`, `main.rs`, or `bin/*.rs`) via `mod`, `#[path = "..."]`, or `include!`.

use std::collections::{BTreeSet, VecDeque};
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;
use syn::visit::{self, Visit};

use crate::Finding;
use crate::checks;
use crate::io_util::{collect_files, path_is_dir, path_is_file, read_string_opt};

/// Walks `crates/*/src/` and `tools/*/src/` and flags any `.rs` file not reachable from its
/// crate's entry points (`lib.rs`, `main.rs`, `bin/*.rs`, or `bin/*/main.rs`).
pub fn check_orphaned_rust_files(repo_root: &Path, findings: &mut Vec<Finding>) {
    for top in ["crates", "tools"] {
        let top_dir = repo_root.join(top);
        if !path_is_dir(&top_dir) {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&top_dir) else {
            continue;
        };
        let mut crate_names: Vec<String> = entries
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .filter_map(|e| e.file_name().to_str().map(str::to_owned))
            .collect();
        crate_names.sort();

        for name in crate_names {
            let src_rel = format!("{top}/{name}/src");
            if path_is_dir(&repo_root.join(&src_rel)) {
                check_crate_src(repo_root, &src_rel, findings);
            }
        }
    }
}

fn check_crate_src(repo_root: &Path, src_rel: &str, findings: &mut Vec<Finding>) {
    let src_dir = repo_root.join(src_rel);
    let mut all_files = BTreeSet::new();
    collect_rs_files(repo_root, &src_dir, &mut all_files);
    if all_files.is_empty() {
        return;
    }

    let roots: Vec<String> = all_files
        .iter()
        .filter(|rel| is_crate_root(src_rel, rel))
        .cloned()
        .collect();
    let mut reachable: BTreeSet<String> = roots.iter().cloned().collect();
    let mut queue: VecDeque<String> = roots.into_iter().collect();

    while let Some(current) = queue.pop_front() {
        let Some(text) = read_string_opt(&repo_root.join(&current)) else {
            continue;
        };
        let Ok(ast) = syn::parse_file(&text) else {
            continue;
        };
        for target in collect_referenced_files(src_rel, &current, &ast) {
            if all_files.contains(&target) && reachable.insert(target.clone()) {
                queue.push_back(target);
            }
        }
    }

    for rel in all_files {
        if !reachable.contains(&rel) {
            findings.push(Finding::error(
                &rel,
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

fn collect_rs_files(repo_root: &Path, dir: &Path, out: &mut BTreeSet<String>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().is_ok_and(|t| t.is_dir()) {
            collect_rs_files(repo_root, &path, out);
            continue;
        }
        if path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
            && let Ok(rel) = path.strip_prefix(repo_root)
        {
            out.insert(crate::normalize_posix_rel(&rel.to_string_lossy()));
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

fn collect_referenced_files(src_rel: &str, parent_rel: &str, ast: &syn::File) -> Vec<String> {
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

const C_ABI_REL: &str = "crates/bistre-ffi/src/c_abi.rs";
const C_ABI_DIR_REL: &str = "crates/bistre-ffi/src/c_abi";
const DART_BRIDGE_DIR_REL: &str = "apps/bistre_app/lib/bridge";
const DART_BRIDGE_API_GLOB: &str = "apps/bistre_app/lib/bridge/api*.dart";

static DART_COMMENT_OR_STR_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    match Regex::new(r#"'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/"#) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

static DART_FFI_LOOKUP_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| match Regex::new(r"\b(?:lookupFunction|lookup)\b") {
        Ok(re) => Some(re),
        Err(_) => None,
    });

fn collect_c_abi_sources(repo_root: &Path) -> Vec<(String, String)> {
    let mut files = Vec::new();
    let single_file = repo_root.join(C_ABI_REL);
    if let Some(src) = read_string_opt(&single_file) {
        files.push((C_ABI_REL.to_owned(), src));
    }
    let dir = repo_root.join(C_ABI_DIR_REL);
    if path_is_dir(&dir) {
        for path in collect_files(&dir) {
            if path
                .extension()
                .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
            {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name == "tests.rs" || name.ends_with("_tests.rs") {
                continue;
            }
            let Ok(rel) = path.strip_prefix(repo_root) else {
                continue;
            };
            if let Some(src) = read_string_opt(&path) {
                files.push((crate::normalize_posix_rel(&rel.to_string_lossy()), src));
            }
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    files
}

fn collect_dart_bridge_sources(repo_root: &Path) -> Vec<(String, String)> {
    let dir = repo_root.join(DART_BRIDGE_DIR_REL);
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut files = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path_is_file(&path) {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let is_dart = path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"));
        let is_api_file = is_dart && (name == "api.dart" || name.starts_with("api_"));
        if !is_api_file {
            continue;
        }
        if let Some(src) = read_string_opt(&path) {
            files.push((format!("{DART_BRIDGE_DIR_REL}/{name}"), src));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    files
}

fn strip_dart_comments_preserving_newlines(src: &str) -> String {
    let Some(re) = DART_COMMENT_OR_STR_RE.as_ref() else {
        return src.to_owned();
    };
    re.replace_all(src, |caps: &regex_lite::Captures<'_>| {
        let matched = caps.get(0).map_or("", |m| m.as_str());
        if matched.starts_with('/') {
            matched
                .chars()
                .map(|c| if c == '\n' { '\n' } else { ' ' })
                .collect()
        } else {
            matched.to_owned()
        }
    })
    .into_owned()
}

fn parse_lookup_symbol(rest: &str) -> Option<(usize, String)> {
    let mut chars = rest.char_indices().peekable();
    let skip_ws = |it: &mut std::iter::Peekable<std::str::CharIndices<'_>>| {
        while it.peek().is_some_and(|&(_, c)| c.is_whitespace()) {
            it.next();
        }
    };
    skip_ws(&mut chars);
    if chars.peek().is_some_and(|&(_, c)| c == '<') {
        let mut depth: usize = 0;
        for (_, c) in chars.by_ref() {
            if c == '<' {
                depth += 1;
            } else if c == '>' {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    break;
                }
            }
        }
        if depth != 0 {
            return None;
        }
        skip_ws(&mut chars);
    }
    if chars.next()?.1 != '(' {
        return None;
    }
    skip_ws(&mut chars);
    let (quote_offset, quote) = chars.next()?;
    if quote != '\'' && quote != '"' {
        return None;
    }
    let mut symbol = String::new();
    for (_, c) in chars {
        if c == quote {
            let valid = symbol.starts_with("bistre_")
                && symbol
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_');
            return valid.then_some((quote_offset, symbol));
        }
        if c == '\n' || c == '\\' {
            return None;
        }
        symbol.push(c);
    }
    None
}

fn extract_dart_ffi_lookups(sanitized: &str) -> Vec<(usize, String)> {
    let Some(re) = DART_FFI_LOOKUP_RE.as_ref() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for m in re.find_iter(sanitized) {
        let Some(rest) = sanitized.get(m.end()..) else {
            continue;
        };
        let Some((quote_offset, symbol)) = parse_lookup_symbol(rest) else {
            continue;
        };
        let abs_offset = m.end() + quote_offset;
        let line = sanitized.get(..abs_offset).map_or(1, |prefix| {
            prefix.bytes().filter(|&b| b == b'\n').count() + 1
        });
        out.push((line, symbol));
    }
    out
}

/// Verifies bidirectional C-ABI symbol parity between `crates/bistre-ffi/src/c_abi/`
/// (or legacy `crates/bistre-ffi/src/c_abi.rs`) and `apps/bistre_app/lib/bridge/api*.dart`:
/// flags unreferenced Rust exports (`dead-c-abi-export`) and Dart FFI lookups targeting
/// nonexistent Rust exports (`missing-c-abi-export`).
pub fn check_dead_c_abi_exports(repo_root: &Path, findings: &mut Vec<Finding>) {
    let c_abi_sources = collect_c_abi_sources(repo_root);
    let dart_sources = collect_dart_bridge_sources(repo_root);
    if c_abi_sources.is_empty() || dart_sources.is_empty() {
        return;
    }

    let sanitized_dart: Vec<(String, String)> = dart_sources
        .into_iter()
        .map(|(rel, src)| (rel, strip_dart_comments_preserving_newlines(&src)))
        .collect();

    let mut exported_symbols = BTreeSet::new();
    for (rel, c_abi_src) in c_abi_sources {
        let Ok(ast) = syn::parse_file(&c_abi_src) else {
            continue;
        };

        for item in &ast.items {
            let syn::Item::Fn(item_fn) = item else {
                continue;
            };
            if checks::has_cfg_test(&item_fn.attrs) {
                continue;
            }
            if !matches!(item_fn.vis, syn::Visibility::Public(_)) {
                continue;
            }
            let is_c_abi = item_fn
                .sig
                .abi
                .as_ref()
                .is_some_and(|abi| abi.name.as_ref().is_none_or(|lit| lit.value() == "C"));
            if !is_c_abi {
                continue;
            }
            let name = item_fn.sig.ident.to_string();
            if !name.starts_with("bistre_") {
                continue;
            }
            exported_symbols.insert(name.clone());
            let single_quoted = format!("'{name}'");
            let double_quoted = format!("\"{name}\"");
            let referenced = sanitized_dart
                .iter()
                .any(|(_, src)| src.contains(&single_quoted) || src.contains(&double_quoted));
            if !referenced {
                let line = item_fn.sig.ident.span().start().line;
                findings.push(Finding::error(
                    &rel,
                    line,
                    "dead-c-abi-export",
                    format!("C-ABI export `{name}` is not referenced in `{DART_BRIDGE_API_GLOB}`."),
                    format!(
                        "Delete the unused C-ABI export and its Rust API wrapper, or bind `{name}` in `{DART_BRIDGE_API_GLOB}`."
                    ),
                ));
            }
        }
    }

    for (dart_rel, sanitized) in &sanitized_dart {
        for (line, symbol) in extract_dart_ffi_lookups(sanitized) {
            if !exported_symbols.contains(&symbol) {
                findings.push(Finding::error(
                    dart_rel,
                    line,
                    "missing-c-abi-export",
                    format!(
                        "Dart FFI lookup references `{symbol}`, which is not exported as `pub [unsafe] extern \"C\" fn` in `{C_ABI_DIR_REL}/`."
                    ),
                    format!(
                        "Export `pub [unsafe] extern \"C\" fn {symbol}` in `{C_ABI_DIR_REL}/`, or remove the stale lookup in `{dart_rel}`."
                    ),
                ));
            }
        }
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
