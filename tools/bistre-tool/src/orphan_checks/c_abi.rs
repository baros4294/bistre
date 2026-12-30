//! Bidirectional C-ABI symbol parity guard between `crates/bistre-ffi/src/c_abi/`
//! and `apps/bistre_app/lib/bridge/api*.dart`.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::checks;
use crate::io_util::{collect_files, path_is_dir, path_is_file, read_string_opt};

const C_ABI_REL: &str = "crates/bistre-ffi/src/c_abi.rs";
const C_ABI_DIR_REL: &str = "crates/bistre-ffi/src/c_abi";
const DART_BRIDGE_DIR_REL: &str = "apps/bistre_app/lib/bridge";
const DART_BRIDGE_API_GLOB: &str = "apps/bistre_app/lib/bridge/api*.dart";
const NATIVE_RUNNER_FILES: &[&str] = &[
    "apps/bistre_app/linux/runner/my_application.cc",
    "apps/bistre_app/windows/runner/main.cpp",
];
const SYMBOL_PREFIX: &str = "bistre_";

static DART_COMMENT_OR_STR_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    match Regex::new(r#"'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/"#) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

static NATIVE_RUNNER_SYM_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    match Regex::new(r#"(?:dlsym|GetProcAddress)\s*\([^,]+,\s*"(bistre_[A-Za-z0-9_]+)"\s*\)"#) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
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

fn is_c_abi_symbol(raw: &str) -> bool {
    raw.starts_with(SYMBOL_PREFIX)
        && raw.len() > SYMBOL_PREFIX.len()
        && raw.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn extract_dart_c_abi_refs(src: &str) -> Vec<(usize, String)> {
    let Some(re) = DART_COMMENT_OR_STR_RE.as_ref() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    let mut line: usize = 1;
    let mut last_offset: usize = 0;

    for m in re.find_iter(src) {
        let start = m.start();
        if let Some(gap) = src.get(last_offset..start) {
            line += gap.bytes().filter(|&b| b == b'\n').count();
        }
        last_offset = start;

        let matched = m.as_str();
        if matched.starts_with('/') {
            continue;
        }
        let Some(inner) = matched.get(1..matched.len().saturating_sub(1)) else {
            continue;
        };
        if !is_c_abi_symbol(inner) {
            continue;
        }
        let key = (line, inner.to_owned());
        if seen.insert(key.clone()) {
            out.push(key);
        }
    }
    out
}

fn collect_native_runner_refs(repo_root: &Path) -> Vec<(String, Vec<(usize, String)>)> {
    let Some(re) = NATIVE_RUNNER_SYM_RE.as_ref() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for rel in NATIVE_RUNNER_FILES {
        let Some(src) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        let mut refs = Vec::new();
        let mut seen = BTreeSet::new();
        let mut line: usize = 1;
        let mut last_offset: usize = 0;
        for caps in re.captures_iter(&src) {
            let Some(m) = caps.get(1) else {
                continue;
            };
            let start = m.start();
            if let Some(gap) = src.get(last_offset..start) {
                line += gap.bytes().filter(|&b| b == b'\n').count();
            }
            last_offset = start;
            let sym = m.as_str();
            if !is_c_abi_symbol(sym) {
                continue;
            }
            let key = (line, sym.to_owned());
            if seen.insert(key.clone()) {
                refs.push(key);
            }
        }
        if !refs.is_empty() {
            out.push(((*rel).to_owned(), refs));
        }
    }
    out
}

/// Verifies bidirectional C-ABI symbol parity between `crates/bistre-ffi/src/c_abi/`
/// (or legacy `crates/bistre-ffi/src/c_abi.rs`) and `apps/bistre_app/lib/bridge/api*.dart`:
/// flags unreferenced Rust exports (`dead-c-abi-export`) and Dart C-ABI symbol references
/// targeting nonexistent Rust exports (`missing-c-abi-export`).
pub fn check_dead_c_abi_exports(repo_root: &Path, findings: &mut Vec<Finding>) {
    let c_abi_sources = collect_c_abi_sources(repo_root);
    let dart_sources = collect_dart_bridge_sources(repo_root);
    if c_abi_sources.is_empty() || dart_sources.is_empty() {
        return;
    }

    let dart_refs: Vec<(String, Vec<(usize, String)>)> = dart_sources
        .into_iter()
        .map(|(rel, src)| (rel, extract_dart_c_abi_refs(&src)))
        .collect();
    let native_refs: Vec<(String, Vec<(usize, String)>)> = collect_native_runner_refs(repo_root);
    let referenced_symbols: BTreeSet<&str> = dart_refs
        .iter()
        .chain(native_refs.iter())
        .flat_map(|(_, refs)| refs.iter().map(|(_, sym)| sym.as_str()))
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
            if !name.starts_with(SYMBOL_PREFIX) {
                continue;
            }
            if !referenced_symbols.contains(name.as_str()) {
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
            exported_symbols.insert(name);
        }
    }

    for (ref_rel, refs) in dart_refs.iter().chain(native_refs.iter()) {
        for (line, symbol) in refs {
            if !exported_symbols.contains(symbol) {
                findings.push(Finding::error(
                    ref_rel,
                    *line,
                    "missing-c-abi-export",
                    format!(
                        "FFI lookup references `{symbol}`, which is not exported as `pub [unsafe] extern \"C\" fn` in `{C_ABI_DIR_REL}/`."
                    ),
                    format!(
                        "Export `pub [unsafe] extern \"C\" fn {symbol}` in `{C_ABI_DIR_REL}/`, or remove the stale lookup in `{ref_rel}`."
                    ),
                ));
            }
        }
    }
}
