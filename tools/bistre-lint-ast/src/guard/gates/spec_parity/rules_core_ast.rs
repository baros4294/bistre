//! Specs 00–01 Rust AST parity rules (`syn`-based) and removed-symbol checks.

use crate::Finding;
use crate::guard::fs_util::lazy_re;

use super::extractors::{
    extract_backtick_spans_normalized, extract_const_str, extract_core_modules,
    extract_doc_pragmas, extract_ffi_sync_helpers, extract_writer_pragmas, find_line_containing,
    parse_rust_source, parse_usize_opt, parse_v9_index_clauses,
};
use super::{DocCache, push_err};

pub(super) const SPEC_00_PATH: &str = "docs/specs/00-architecture.md";
const SPEC_01_PATH: &str = "docs/specs/01-canonical-history-and-storage.md";
pub(super) const SPEC_04_PATH: &str = "docs/specs/04-agent-harness-tools-and-mcp.md";

const CORE_LIB_SRC: &str = "crates/bistre-core/src/lib.rs";
const FFI_API_SRC: &str = "crates/bistre-ffi/src/api/mod.rs";
const STORAGE_LIB_SRC: &str = "crates/bistre-storage/src/lib.rs";
const STORAGE_DURABILITY_SRC: &str = "crates/bistre-storage/src/durability.rs";
const STORAGE_SCHEMA_SRC: &str = "crates/bistre-storage/src/schema.rs";

struct RemovedSymbolRule {
    docs: &'static [&'static str],
    symbol: &'static str,
    hint: &'static str,
}

const REMOVED_SYMBOL_RULES: &[RemovedSymbolRule] = &[
    RemovedSymbolRule {
        docs: &[SPEC_00_PATH, SPEC_01_PATH],
        symbol: "ResilientDesktopEngine",
        hint: "Use `DesktopEngine` (`daemon_launch.rs`) or `IpcRawClient::open_desktop` (`bistre-ffi/src/state.rs`).",
    },
    RemovedSymbolRule {
        docs: &[SPEC_00_PATH, SPEC_01_PATH],
        symbol: "run_tx_migration",
        hint: "Use live `run_migrations` (`crates/bistre-storage/src/schema.rs`).",
    },
    RemovedSymbolRule {
        docs: &[SPEC_00_PATH, SPEC_01_PATH],
        symbol: "SCHEMA_V8_EXPAND_SQL",
        hint: "Use live `apply_v8_expand_tx` (`crates/bistre-storage/src/schema.rs`).",
    },
    RemovedSymbolRule {
        docs: &[SPEC_00_PATH, SPEC_01_PATH],
        symbol: "apply_v13_wallet_purpose_repair",
        hint: "Use live `apply_v13_wallet_repair_tx` (`crates/bistre-storage/src/schema.rs`).",
    },
    RemovedSymbolRule {
        docs: &[SPEC_04_PATH],
        symbol: "MAX_RUN_STEPS",
        hint: "Remove the stale identifier and cite live `UNLIMITED_RUN_STEPS`.",
    },
    RemovedSymbolRule {
        docs: &[SPEC_04_PATH],
        symbol: "grep-searcher",
        hint: "Remove the stale identifier and cite the live `regex::Regex` + `ignore::WalkBuilder` implementation.",
    },
];

lazy_re!(RE_CORE_MOD_COUNT, r"\b(\d+)\s+domain modules\b");
lazy_re!(
    RE_FFI_SYNC_COUNT,
    r"\b(\d+)\s+sync(?:\s+metadata)?\s+helpers?\b"
);

pub(super) fn run_core_ast_rules(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    check_removed_symbols(docs, findings);
    check_spec00_core_modules(docs, findings);
    check_spec00_ffi_sync_helpers(docs, findings);
    check_spec01_storage(docs, findings);
}

fn check_removed_symbols(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    for rule in REMOVED_SYMBOL_RULES {
        for &doc_path in rule.docs {
            let Some(text) = docs.get_owned(doc_path) else {
                continue;
            };
            for (idx, line) in text.lines().enumerate() {
                if line.contains(rule.symbol) {
                    push_err(
                        doc_path,
                        idx + 1,
                        format!("{doc_path} references removed symbol `{}`.", rule.symbol),
                        rule.hint,
                        findings,
                    );
                }
            }
        }
    }
}

fn check_spec00_core_modules(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec00)) = (docs.get_owned(CORE_LIB_SRC), docs.get_owned(SPEC_00_PATH))
    else {
        return;
    };
    let Some(parsed) = parse_rust_source(&src) else {
        return;
    };
    let (all_mods, pub_mods) = extract_core_modules(&parsed);
    if all_mods.is_empty() {
        return;
    }
    let line = find_line_containing(&spec00, "- `bistre-core`:").unwrap_or(1);
    let declared = RE_CORE_MOD_COUNT
        .as_ref()
        .and_then(|re| re.captures(&spec00))
        .and_then(|c| c.get(1))
        .and_then(|m| parse_usize_opt(m.as_str()));
    if declared != Some(all_mods.len()) {
        push_err(
            SPEC_00_PATH,
            line,
            format!(
                "{SPEC_00_PATH} declares {declared:?} `bistre-core` domain modules, but `{CORE_LIB_SRC}` defines {}.",
                all_mods.len()
            ),
            format!(
                "Update `{SPEC_00_PATH}` to list all {} domain modules from `{CORE_LIB_SRC}`.",
                all_mods.len()
            ),
            findings,
        );
    }
    for module in &all_mods {
        if !spec00.contains(&format!("`{module}/`")) {
            push_err(
                SPEC_00_PATH,
                line,
                format!(
                    "{SPEC_00_PATH} omits `bistre-core` module `{module}/` declared in `{CORE_LIB_SRC}`."
                ),
                format!("Add `{module}/` to the `bistre-core` layout bullet in `{SPEC_00_PATH}`."),
                findings,
            );
        }
    }
    for pub_mod in &pub_mods {
        let vis = format!("`pub mod {pub_mod}`");
        if !spec00.contains(&vis) {
            push_err(
                SPEC_00_PATH,
                line,
                format!(
                    "{SPEC_00_PATH} does not document public module visibility `{vis}` from `{CORE_LIB_SRC}`."
                ),
                format!("Document `{vis}` in the `bistre-core` layout bullet in `{SPEC_00_PATH}`."),
                findings,
            );
        }
    }
}

fn check_spec00_ffi_sync_helpers(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let (Some(src), Some(spec00)) = (docs.get_owned(FFI_API_SRC), docs.get_owned(SPEC_00_PATH))
    else {
        return;
    };
    let Some(parsed) = parse_rust_source(&src) else {
        return;
    };
    let helpers = extract_ffi_sync_helpers(&parsed);
    if helpers.is_empty() {
        return;
    }
    let line = find_line_containing(&spec00, "- `bistre-ffi`:").unwrap_or(1);
    let declared = RE_FFI_SYNC_COUNT
        .as_ref()
        .and_then(|re| re.captures(&spec00))
        .and_then(|c| c.get(1))
        .and_then(|m| parse_usize_opt(m.as_str()));
    if declared != Some(helpers.len()) {
        push_err(
            SPEC_00_PATH,
            line,
            format!(
                "{SPEC_00_PATH} declares {declared:?} FFI sync helper(s), but `{FFI_API_SRC}` exports {} `#[frb(sync)]` function(s).",
                helpers.len()
            ),
            format!(
                "Update `{SPEC_00_PATH}` to list all {} `#[frb(sync)]` helpers from `{FFI_API_SRC}`.",
                helpers.len()
            ),
            findings,
        );
    }
    for helper in &helpers {
        if !spec00.contains(&format!("`{helper}`")) {
            push_err(
                SPEC_00_PATH,
                line,
                format!(
                    "{SPEC_00_PATH} omits `#[frb(sync)]` helper `{helper}` exported in `{FFI_API_SRC}`."
                ),
                format!("Add `{helper}` to the `bistre-ffi` sync helper list in `{SPEC_00_PATH}`."),
                findings,
            );
        }
    }
}

fn check_spec01_storage(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(spec01) = docs.get_owned(SPEC_01_PATH) else {
        return;
    };
    if let Some(src) = docs.get_owned(STORAGE_LIB_SRC)
        && let Some(parsed) = parse_rust_source(&src)
        && let Some(expected) = extract_const_str(&parsed, "KV_APP_SETTINGS_KEY")
        && !spec01.contains(&format!("`{expected}`"))
    {
        let line = find_line_containing(&spec01, "`kv_meta(").unwrap_or(1);
        push_err(
            SPEC_01_PATH,
            line,
            format!(
                "{SPEC_01_PATH} does not match `KV_APP_SETTINGS_KEY` (`{expected}`) in `{STORAGE_LIB_SRC}`."
            ),
            format!("Update the `kv_meta` settings key in `{SPEC_01_PATH}` to `{expected}`."),
            findings,
        );
    }
    if let Some(src) = docs.get_owned(STORAGE_DURABILITY_SRC)
        && let Some(parsed) = parse_rust_source(&src)
    {
        let pragmas = extract_writer_pragmas(&parsed);
        if !pragmas.is_empty() {
            let doc_pragmas = extract_doc_pragmas(&spec01);
            let line = find_line_containing(&spec01, "Required PRAGMAs").unwrap_or(1);
            for (name, value) in &pragmas {
                let key = (name.to_ascii_lowercase(), value.to_ascii_uppercase());
                if !doc_pragmas.contains(&key) {
                    push_err(
                        SPEC_01_PATH,
                        line,
                        format!(
                            "{SPEC_01_PATH} is missing writer PRAGMA `PRAGMA {name} = {value};` configured in `{STORAGE_DURABILITY_SRC}`."
                        ),
                        format!(
                            "Add `PRAGMA {name} = {value};` to the Required PRAGMAs list in `{SPEC_01_PATH}`."
                        ),
                        findings,
                    );
                }
            }
        }
    }
    if let Some(src) = docs.get_owned(STORAGE_SCHEMA_SRC)
        && let Some(parsed) = parse_rust_source(&src)
        && let Some(v9_sql) = extract_const_str(&parsed, "SCHEMA_V9_PERF_INDEXES_SQL")
    {
        let expected_indexes = parse_v9_index_clauses(&v9_sql);
        if !expected_indexes.is_empty() {
            let doc_spans = extract_backtick_spans_normalized(&spec01);
            let line = find_line_containing(&spec01, "SCHEMA_V9_PERF_INDEXES_SQL").unwrap_or(1);
            for expected in &expected_indexes {
                if !doc_spans.iter().any(|span| span == expected) {
                    push_err(
                        SPEC_01_PATH,
                        line,
                        format!(
                            "{SPEC_01_PATH} v9 index DDL drifts from `{STORAGE_SCHEMA_SRC}`: missing `{expected}`."
                        ),
                        format!(
                            "Update the Schema v9 index bullet in `{SPEC_01_PATH}` to `{expected}`."
                        ),
                        findings,
                    );
                }
            }
        }
    }
}
