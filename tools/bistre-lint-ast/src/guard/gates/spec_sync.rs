//! Spec-to-code synchronization checks for `docs/specs/00-architecture.md` and
//! `docs/specs/01-canonical-history-and-storage.md`.
//!
//! Extracts structured facts directly from Rust sources via `syn` and validates them
//! against backticked identifiers and counts in Specs 00 and 01.

use std::collections::BTreeSet;
use std::path::Path;

use syn::{Attribute, Expr, ExprLit, ExprUnary, Item, Lit, Meta, Stmt, UnOp, Visibility};

use crate::Finding;
use crate::guard::fs_util::{lazy_re, read_string_opt};

const SPEC00_REL: &str = "docs/specs/00-architecture.md";
const SPEC01_REL: &str = "docs/specs/01-canonical-history-and-storage.md";
const CORE_LIB_REL: &str = "crates/bistre-core/src/lib.rs";
const FFI_API_REL: &str = "crates/bistre-ffi/src/api/mod.rs";
const STORAGE_LIB_REL: &str = "crates/bistre-storage/src/lib.rs";
const STORAGE_DURABILITY_REL: &str = "crates/bistre-storage/src/durability.rs";
const STORAGE_SCHEMA_REL: &str = "crates/bistre-storage/src/schema.rs";

const REMOVED_SYMBOLS: &[(&str, &str)] = &[
    (
        "ResilientDesktopEngine",
        "Use `DesktopEngine` (`daemon_launch.rs`) or `IpcRawClient::open_desktop` (`bistre-ffi/src/state.rs`).",
    ),
    (
        "run_tx_migration",
        "Use live `run_migrations` (`crates/bistre-storage/src/schema.rs`).",
    ),
    (
        "SCHEMA_V8_EXPAND_SQL",
        "Use live `apply_v8_expand_tx` (`crates/bistre-storage/src/schema.rs`).",
    ),
    (
        "apply_v13_wallet_purpose_repair",
        "Use live `apply_v13_wallet_repair_tx` (`crates/bistre-storage/src/schema.rs`).",
    ),
];

lazy_re!(RE_CORE_MOD_COUNT, r"\b(\d+)\s+domain modules\b");
lazy_re!(
    RE_FFI_SYNC_COUNT,
    r"\b(\d+)\s+sync(?:\s+metadata)?\s+helpers?\b"
);
lazy_re!(
    RE_PRAGMA_ASSIGN,
    r"(?i)\bPRAGMA\s+([a-z_][a-z0-9_]*)\s*=\s*([A-Za-z0-9_\-]+)"
);
lazy_re!(RE_BACKTICK_SPAN, r"`([^`]+)`");

pub(crate) fn check_spec_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(spec00) = read_string_opt(&repo_root.join(SPEC00_REL)) {
        check_removed_symbols(SPEC00_REL, &spec00, findings);
        check_spec00_core_modules(repo_root, &spec00, findings);
        check_spec00_ffi_sync_helpers(repo_root, &spec00, findings);
    }
    if let Some(spec01) = read_string_opt(&repo_root.join(SPEC01_REL)) {
        check_removed_symbols(SPEC01_REL, &spec01, findings);
        check_spec01_kv_settings_key(repo_root, &spec01, findings);
        check_spec01_writer_pragmas(repo_root, &spec01, findings);
        check_spec01_v9_indexes(repo_root, &spec01, findings);
    }
}

fn push_finding(
    findings: &mut Vec<Finding>,
    rel: &str,
    line: usize,
    msg: String,
    hint: impl Into<String>,
) {
    findings.push(Finding::error(rel, line, "spec-sync", msg, hint));
}

fn parse_rust_file(repo_root: &Path, rel: &str) -> Option<syn::File> {
    let src = read_string_opt(&repo_root.join(rel))?;
    match syn::parse_file(&src) {
        Ok(parsed) => Some(parsed),
        Err(_) => None,
    }
}

fn check_removed_symbols(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    for (idx, line) in text.lines().enumerate() {
        for &(symbol, hint) in REMOVED_SYMBOLS {
            if line.contains(symbol) {
                push_finding(
                    findings,
                    rel,
                    idx + 1,
                    format!("{rel} references removed symbol `{symbol}`."),
                    hint,
                );
            }
        }
    }
}

fn check_spec00_core_modules(repo_root: &Path, spec00: &str, findings: &mut Vec<Finding>) {
    let Some(parsed) = parse_rust_file(repo_root, CORE_LIB_REL) else {
        return;
    };
    let (all_mods, pub_mods) = extract_core_modules(&parsed);
    if all_mods.is_empty() {
        return;
    }

    let line = find_line_containing(spec00, "- `bistre-core`:").unwrap_or(1);
    let declared = RE_CORE_MOD_COUNT
        .as_ref()
        .and_then(|re| re.captures(spec00))
        .and_then(|c| c.get(1))
        .and_then(|m| parse_usize_opt(m.as_str()));

    if declared != Some(all_mods.len()) {
        push_finding(
            findings,
            SPEC00_REL,
            line,
            format!(
                "{SPEC00_REL} declares {declared:?} `bistre-core` domain modules, but `{CORE_LIB_REL}` defines {}.",
                all_mods.len()
            ),
            format!(
                "Update `{SPEC00_REL}` to list all {} domain modules from `{CORE_LIB_REL}`.",
                all_mods.len()
            ),
        );
    }

    for module in &all_mods {
        if !spec00.contains(&format!("`{module}/`")) {
            push_finding(
                findings,
                SPEC00_REL,
                line,
                format!(
                    "{SPEC00_REL} omits `bistre-core` module `{module}/` declared in `{CORE_LIB_REL}`."
                ),
                format!("Add `{module}/` to the `bistre-core` layout bullet in `{SPEC00_REL}`."),
            );
        }
    }

    for pub_mod in &pub_mods {
        let vis = format!("`pub mod {pub_mod}`");
        if !spec00.contains(&vis) {
            push_finding(
                findings,
                SPEC00_REL,
                line,
                format!(
                    "{SPEC00_REL} does not document public module visibility `{vis}` from `{CORE_LIB_REL}`."
                ),
                format!("Document `{vis}` in the `bistre-core` layout bullet in `{SPEC00_REL}`."),
            );
        }
    }
}

fn check_spec00_ffi_sync_helpers(repo_root: &Path, spec00: &str, findings: &mut Vec<Finding>) {
    let Some(parsed) = parse_rust_file(repo_root, FFI_API_REL) else {
        return;
    };
    let helpers = extract_ffi_sync_helpers(&parsed);
    if helpers.is_empty() {
        return;
    }

    let line = find_line_containing(spec00, "- `bistre-ffi`:").unwrap_or(1);
    let declared = RE_FFI_SYNC_COUNT
        .as_ref()
        .and_then(|re| re.captures(spec00))
        .and_then(|c| c.get(1))
        .and_then(|m| parse_usize_opt(m.as_str()));

    if declared != Some(helpers.len()) {
        push_finding(
            findings,
            SPEC00_REL,
            line,
            format!(
                "{SPEC00_REL} declares {declared:?} FFI sync helper(s), but `{FFI_API_REL}` exports {} `#[frb(sync)]` function(s).",
                helpers.len()
            ),
            format!(
                "Update `{SPEC00_REL}` to list all {} `#[frb(sync)]` helpers from `{FFI_API_REL}`.",
                helpers.len()
            ),
        );
    }

    for helper in &helpers {
        if !spec00.contains(&format!("`{helper}`")) {
            push_finding(
                findings,
                SPEC00_REL,
                line,
                format!(
                    "{SPEC00_REL} omits `#[frb(sync)]` helper `{helper}` exported in `{FFI_API_REL}`."
                ),
                format!("Add `{helper}` to the `bistre-ffi` sync helper list in `{SPEC00_REL}`."),
            );
        }
    }
}

fn check_spec01_kv_settings_key(repo_root: &Path, spec01: &str, findings: &mut Vec<Finding>) {
    let Some(parsed) = parse_rust_file(repo_root, STORAGE_LIB_REL) else {
        return;
    };
    let Some(expected) = extract_const_str(&parsed, "KV_APP_SETTINGS_KEY") else {
        return;
    };
    let line = find_line_containing(spec01, "`kv_meta(").unwrap_or(1);
    if !spec01.contains(&format!("`{expected}`")) {
        push_finding(
            findings,
            SPEC01_REL,
            line,
            format!(
                "{SPEC01_REL} does not match `KV_APP_SETTINGS_KEY` (`{expected}`) in `{STORAGE_LIB_REL}`."
            ),
            format!("Update the `kv_meta` settings key in `{SPEC01_REL}` to `{expected}`."),
        );
    }
}

fn check_spec01_writer_pragmas(repo_root: &Path, spec01: &str, findings: &mut Vec<Finding>) {
    let Some(parsed) = parse_rust_file(repo_root, STORAGE_DURABILITY_REL) else {
        return;
    };
    let pragmas = extract_writer_pragmas(&parsed);
    if pragmas.is_empty() {
        return;
    }

    let doc_pragmas = extract_doc_pragmas(spec01);
    let line = find_line_containing(spec01, "Required PRAGMAs").unwrap_or(1);
    for (name, value) in &pragmas {
        let key = (name.to_ascii_lowercase(), value.to_ascii_uppercase());
        if !doc_pragmas.contains(&key) {
            push_finding(
                findings,
                SPEC01_REL,
                line,
                format!(
                    "{SPEC01_REL} is missing writer PRAGMA `PRAGMA {name} = {value};` configured in `{STORAGE_DURABILITY_REL}`."
                ),
                format!(
                    "Add `PRAGMA {name} = {value};` to the Required PRAGMAs list in `{SPEC01_REL}`."
                ),
            );
        }
    }
}

fn check_spec01_v9_indexes(repo_root: &Path, spec01: &str, findings: &mut Vec<Finding>) {
    let Some(parsed) = parse_rust_file(repo_root, STORAGE_SCHEMA_REL) else {
        return;
    };
    let Some(v9_sql) = extract_const_str(&parsed, "SCHEMA_V9_PERF_INDEXES_SQL") else {
        return;
    };
    let expected_indexes = parse_v9_index_clauses(&v9_sql);
    if expected_indexes.is_empty() {
        return;
    }

    let doc_spans: Vec<String> = RE_BACKTICK_SPAN.as_ref().map_or_default(|re| {
        re.captures_iter(spec01)
            .filter_map(|c| c.get(1).map(|m| normalize_ws(m.as_str())))
            .collect()
    });

    let line = find_line_containing(spec01, "SCHEMA_V9_PERF_INDEXES_SQL").unwrap_or(1);
    for expected in &expected_indexes {
        if !doc_spans.iter().any(|span| span == expected) {
            push_finding(
                findings,
                SPEC01_REL,
                line,
                format!(
                    "{SPEC01_REL} v9 index DDL drifts from `{STORAGE_SCHEMA_REL}`: missing `{expected}`."
                ),
                format!("Update the Schema v9 index bullet in `{SPEC01_REL}` to `{expected}`."),
            );
        }
    }
}

fn extract_core_modules(file: &syn::File) -> (Vec<String>, Vec<String>) {
    let mut all_mods = Vec::new();
    let mut pub_mods = Vec::new();
    for item in &file.items {
        let Item::Mod(item_mod) = item else {
            continue;
        };
        if has_attr_flag(&item_mod.attrs, "cfg", "test") {
            continue;
        }
        let name = item_mod.ident.to_string();
        if matches!(item_mod.vis, Visibility::Public(_)) {
            pub_mods.push(name.clone());
        }
        all_mods.push(name);
    }
    (all_mods, pub_mods)
}

fn extract_ffi_sync_helpers(file: &syn::File) -> Vec<String> {
    file.items
        .iter()
        .filter_map(|item| match item {
            Item::Fn(f) if has_attr_flag(&f.attrs, "frb", "sync") => Some(f.sig.ident.to_string()),
            _ => None,
        })
        .collect()
}

fn has_attr_flag(attrs: &[Attribute], outer: &str, inner: &str) -> bool {
    attrs.iter().any(|attr| {
        if !attr.path().is_ident(outer) || !matches!(attr.meta, Meta::List(_)) {
            return false;
        }
        let mut found = false;
        let parsed = attr.parse_nested_meta(|meta| {
            if meta.path.is_ident(inner) {
                found = true;
            }
            Ok(())
        });
        parsed.is_ok() && found
    })
}

fn extract_const_str(file: &syn::File, const_name: &str) -> Option<String> {
    file.items.iter().find_map(|item| match item {
        Item::Const(c) if c.ident == const_name => match c.expr.as_ref() {
            Expr::Lit(ExprLit {
                lit: Lit::Str(s), ..
            }) => Some(s.value()),
            _ => None,
        },
        _ => None,
    })
}

fn extract_writer_pragmas(file: &syn::File) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for item in &file.items {
        if let Item::Fn(f) = item
            && f.sig.ident == "configure_sqlite_connection"
        {
            collect_writer_pragmas_from_stmts(&f.block.stmts, &mut out);
        }
    }
    out
}

fn collect_writer_pragmas_from_stmts(stmts: &[Stmt], out: &mut Vec<(String, String)>) {
    for stmt in stmts {
        let Stmt::Expr(expr, _) = stmt else {
            continue;
        };
        if let Some(pair) = extract_set_pragma_call(expr) {
            out.push(pair);
        } else if let Expr::Match(expr_match) = expr {
            for arm in &expr_match.arms {
                if pat_mentions_ident(&arm.pat, "ReadWrite") {
                    collect_writer_pragmas_from_expr(&arm.body, out);
                }
            }
        }
    }
}

fn collect_writer_pragmas_from_expr(expr: &Expr, out: &mut Vec<(String, String)>) {
    match expr {
        Expr::Block(block) => collect_writer_pragmas_from_stmts(&block.block.stmts, out),
        _ => {
            if let Some(pair) = extract_set_pragma_call(expr) {
                out.push(pair);
            }
        }
    }
}

fn extract_set_pragma_call(expr: &Expr) -> Option<(String, String)> {
    let inner = match expr {
        Expr::Try(t) => t.expr.as_ref(),
        other => other,
    };
    let Expr::Call(call) = inner else {
        return None;
    };
    let Expr::Path(func_path) = call.func.as_ref() else {
        return None;
    };
    if !func_path.path.is_ident("set_pragma") {
        return None;
    }
    let name = expr_to_pragma_token(call.args.iter().nth(1)?)?;
    let val = expr_to_pragma_token(call.args.iter().nth(2)?)?;
    Some((name, val))
}

fn expr_to_pragma_token(expr: &Expr) -> Option<String> {
    match expr {
        Expr::Lit(ExprLit {
            lit: Lit::Str(s), ..
        }) => Some(s.value()),
        Expr::Lit(ExprLit {
            lit: Lit::Int(i), ..
        }) => Some(i.base10_digits().to_owned()),
        Expr::Unary(ExprUnary {
            op: UnOp::Neg(_),
            expr: inner,
            ..
        }) => Some(format!("-{}", expr_to_pragma_token(inner)?)),
        _ => None,
    }
}

fn pat_mentions_ident(pat: &syn::Pat, target: &str) -> bool {
    match pat {
        syn::Pat::Path(p) => p
            .path
            .segments
            .last()
            .is_some_and(|seg| seg.ident == target),
        syn::Pat::Ident(i) => i.ident == target,
        syn::Pat::Or(or) => or.cases.iter().any(|p| pat_mentions_ident(p, target)),
        _ => false,
    }
}

fn extract_doc_pragmas(spec01: &str) -> BTreeSet<(String, String)> {
    let mut set = BTreeSet::new();
    let (Some(span_re), Some(pragma_re)) = (RE_BACKTICK_SPAN.as_ref(), RE_PRAGMA_ASSIGN.as_ref())
    else {
        return set;
    };
    for span_caps in span_re.captures_iter(spec01) {
        let span = span_caps.get(1).map_or("", |m| m.as_str());
        for caps in pragma_re.captures_iter(span) {
            let name = caps.get(1).map_or("", |m| m.as_str()).to_ascii_lowercase();
            let val = caps.get(2).map_or("", |m| m.as_str()).to_ascii_uppercase();
            if !name.is_empty() && !val.is_empty() {
                set.insert((name, val));
            }
        }
    }
    set
}

fn parse_v9_index_clauses(sql: &str) -> Vec<String> {
    sql.split(';')
        .filter_map(|raw_stmt| {
            let norm = normalize_ws(raw_stmt);
            let rest = norm
                .strip_prefix("CREATE INDEX IF NOT EXISTS ")
                .or_else(|| norm.strip_prefix("CREATE INDEX "))?;
            (!rest.is_empty()).then(|| rest.to_owned())
        })
        .collect()
}

fn normalize_ws(input: &str) -> String {
    input.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn parse_usize_opt(raw: &str) -> Option<usize> {
    match raw.parse::<usize>() {
        Ok(value) => Some(value),
        Err(_) => None,
    }
}

fn find_line_containing(text: &str, needle: &str) -> Option<usize> {
    text.lines()
        .enumerate()
        .find_map(|(idx, line)| line.contains(needle).then_some(idx + 1))
}
