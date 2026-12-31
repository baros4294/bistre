//! Bidirectional C-ABI symbol parity guard between `crates/bistre-ffi/src/c_abi/`
//! and `apps/bistre_app/lib/bridge/api*.dart`.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::checks;
use crate::scan_util::{StaticRegex, resolve_re};
use crate::workspace::WorkspaceIndex;

const C_ABI_DIR_REL: &str = "crates/bistre-ffi/src/c_abi";
const DART_BRIDGE_DIR_REL: &str = "apps/bistre_app/lib/bridge";
const DART_BRIDGE_API_GLOB: &str = "apps/bistre_app/lib/bridge/api*.dart";
const NATIVE_RUNNER_FILES: &[&str] = &[
    "apps/bistre_app/linux/runner/my_application.cc",
    "apps/bistre_app/windows/runner/main.cpp",
];
const SYMBOL_PREFIX: &str = "bistre_";

pub(crate) static DART_COMMENT_OR_STR_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/"#));

pub(crate) static NATIVE_RUNNER_SYM_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(r#"(?:dlsym|GetProcAddress)\s*\([^,]+,\s*"(bistre_[A-Za-z0-9_]+)"\s*\)"#)
});

fn is_c_abi_symbol(raw: &str) -> bool {
    raw.starts_with(SYMBOL_PREFIX)
        && raw.len() > SYMBOL_PREFIX.len()
        && raw.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn extract_dart_c_abi_refs(src: &str, findings: &mut Vec<Finding>) -> Vec<(usize, String)> {
    let Some(re) = resolve_re(&DART_COMMENT_OR_STR_RE, "DART_COMMENT_OR_STR_RE", findings) else {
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

fn collect_native_runner_refs(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) -> Vec<(String, Vec<(usize, String)>)> {
    let Some(re) = resolve_re(&NATIVE_RUNNER_SYM_RE, "NATIVE_RUNNER_SYM_RE", findings) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for rel in NATIVE_RUNNER_FILES {
        let Some(src) = idx.get(rel) else {
            continue;
        };
        let mut refs = Vec::new();
        let mut seen = BTreeSet::new();
        let mut line: usize = 1;
        let mut last_offset: usize = 0;
        for caps in re.captures_iter(src) {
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

#[derive(Debug, Clone)]
pub(crate) struct CAbiExport {
    pub(crate) name: String,
    pub(crate) line: usize,
}

/// Extracts `pub extern "C" fn bistre_*` exports from non-test files under `crates/bistre-ffi/src/c_abi/`.
pub(crate) fn extract_c_abi_exports(rel: &str, ast: &syn::File) -> Option<Vec<CAbiExport>> {
    let c_abi_dir_prefix = format!("{C_ABI_DIR_REL}/");
    if !rel.starts_with(&c_abi_dir_prefix)
        || !Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        || rel.ends_with("/tests.rs")
        || rel.ends_with("_tests.rs")
    {
        return None;
    }

    let mut exports = Vec::new();
    for item in &ast.items {
        let syn::Item::Fn(item_fn) = item else {
            continue;
        };
        if checks::has_cfg_test(&item_fn.attrs)
            || !matches!(item_fn.vis, syn::Visibility::Public(_))
        {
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
        exports.push(CAbiExport {
            name,
            line: item_fn.sig.ident.span().start().line,
        });
    }
    Some(exports)
}

/// Verifies bidirectional C-ABI symbol parity between `crates/bistre-ffi/src/c_abi/`
/// and `apps/bistre_app/lib/bridge/api*.dart`: flags unreferenced Rust exports
/// (`dead-c-abi-export`) and Dart/native C-ABI references targeting nonexistent exports
/// (`missing-c-abi-export`).
pub fn check_dead_c_abi_exports(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let dart_bridge_prefix = format!("{DART_BRIDGE_DIR_REL}/");
    let dart_sources: Vec<(&str, &str)> = idx
        .files
        .iter()
        .filter(|(rel, _)| {
            if let Some(name) = rel.strip_prefix(&dart_bridge_prefix) {
                !name.contains('/')
                    && Path::new(name)
                        .extension()
                        .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
                    && (name == "api.dart" || name.starts_with("api_"))
            } else {
                false
            }
        })
        .map(|(rel, src)| (rel.as_str(), src.as_str()))
        .collect();
    if idx.c_abi_exports.is_empty() || dart_sources.is_empty() {
        return;
    }
    check_c_abi_parity(idx, &dart_sources, findings);
}

fn check_c_abi_parity(
    idx: &WorkspaceIndex,
    dart_sources: &[(&str, &str)],
    findings: &mut Vec<Finding>,
) {
    let dart_refs: Vec<(String, Vec<(usize, String)>)> = dart_sources
        .iter()
        .map(|&(rel, src)| (rel.to_owned(), extract_dart_c_abi_refs(src, findings)))
        .collect();
    let native_refs = collect_native_runner_refs(idx, findings);
    let referenced_symbols: BTreeSet<&str> = dart_refs
        .iter()
        .chain(native_refs.iter())
        .flat_map(|(_, refs)| refs.iter().map(|(_, sym)| sym.as_str()))
        .collect();

    let mut exported_symbols = BTreeSet::new();
    for (rel, exports) in &idx.c_abi_exports {
        for export in exports {
            if !referenced_symbols.contains(export.name.as_str()) {
                findings.push(Finding::error(
                    rel,
                    export.line,
                    "dead-c-abi-export",
                    format!(
                        "Dead C-ABI export: `{}` is not referenced in `{DART_BRIDGE_API_GLOB}` or desktop runners.",
                        export.name
                    ),
                    format!(
                        "Delete the unused C-ABI export and its Rust wrapper, or bind `{}` in `{DART_BRIDGE_API_GLOB}` (see `docs/ARCHITECTURE.md`).",
                        export.name
                    ),
                ));
            }
            exported_symbols.insert(export.name.as_str());
        }
    }

    for (ref_rel, refs) in dart_refs.iter().chain(native_refs.iter()) {
        for (line, symbol) in refs {
            if !exported_symbols.contains(symbol.as_str()) {
                findings.push(Finding::error(
                    ref_rel,
                    *line,
                    "missing-c-abi-export",
                    format!(
                        "Missing C-ABI export: FFI lookup references `{symbol}`, which is not exported as `pub [unsafe] extern \"C\" fn` in `{C_ABI_DIR_REL}/`."
                    ),
                    format!(
                        "Export `pub [unsafe] extern \"C\" fn {symbol}` in `{C_ABI_DIR_REL}/`, or remove the stale lookup in `{ref_rel}` (see `docs/ARCHITECTURE.md`)."
                    ),
                ));
            }
        }
    }
}
