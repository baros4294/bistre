//! Production Rust static anti-perf-slop gates (`Regex::new`, `WITHOUT ROWID`, blocking in async,
//! unpooled `reqwest::Client`, untracked `#[allow(clippy::...)]`).

use std::collections::BTreeMap;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, line_number_at};
use crate::guard::source_scanner::{
    blank_preserving_newlines, find_annotated_rust_item_end, find_next_rust_top_level_char,
    is_inside_line_comment, match_balanced_rust,
};
use crate::workspace_scan::EXACT_GENERATED_FILES;

lazy_re!(RE_REGEX_CTOR, r"\b(?:regex::)?Regex(?:Builder)?::new\s*\(");
lazy_re!(
    RE_REQWEST_CTOR,
    r"\breqwest::(?:Client::(?:new|builder)|ClientBuilder::new)\s*\("
);
lazy_re!(RE_ASYNC_FN, r"\basync\s+(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)");
lazy_re!(
    RE_BLOCKING_IN_ASYNC,
    r"\bstd::fs::[A-Za-z0-9_]+|\b(?:rusqlite::)?Connection::open(?:_with_flags|_in_memory)?\s*\(|\b(?:std::process::)?Command::new\s*\([^;\n]*\)\s*\.\s*(?:output|status)\s*\("
);
lazy_re!(
    RE_ALLOW_CLIPPY,
    r"#!?\[\s*allow\s*\([^\]\n]*clippy::[a-z0-9_]+[^\]\n]*\)"
);
lazy_re!(
    RE_TRACKING_TAG,
    r"(?:#\d+|tracking:|issue[:\s#]|ADR-\d{4}|A-\d{3})"
);
lazy_re!(
    RE_CREATE_WITHOUT_ROWID,
    r"(?s)CREATE\s+TABLE.{0,1200}?WITHOUT\s+ROWID"
);
lazy_re!(RE_TEXT_OR_BLOB, r"\b(?:TEXT|BLOB)\b");
lazy_re!(
    RE_LAZY_STATIC,
    r"\bstatic\s+[A-Za-z0-9_]+\s*:\s*[^=]*\b(?:LazyLock|OnceLock)\b"
);
lazy_re!(
    RE_COMPILE_STATIC_REGEX,
    r"\bmacro_rules!\s+compile_static_regex\b"
);
lazy_re!(RE_GET_OR_INIT, r"\.(?:get_or_init|get_or_try_init)\s*\(");
lazy_re!(
    RE_SPAWN_BLOCKING,
    r"\b(?:spawn_blocking|run_blocking|off_worker)\s*\("
);
lazy_re!(
    RE_FRB_MOD_ALLOW,
    r"#\[allow\([^\]]*\)\]\s*pub\s+mod\s+frb_generated;"
);

/// Runs all 5 production Rust static anti-perf-slop checks, appending keyed raw hits for allowlist filtering.
pub(crate) fn check_rust_static_perf_slop_file(
    rel: &str,
    raw: &str,
    prod: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if !rel.starts_with("crates/")
        || !has_ext_ci(rel, "rs")
        || EXACT_GENERATED_FILES.contains(&rel)
        || rel.contains("/tests/")
        || rel.ends_with("_tests.rs")
        || rel.ends_with("/tests.rs")
    {
        return;
    }
    let has_regex = raw.contains("Regex");
    let has_rowid = raw.contains("ROWID") || raw.contains("rowid");
    let has_async = raw.contains("async ");
    let has_reqwest = raw.contains("reqwest::");
    let has_allow = raw.contains("clippy::");
    if !has_regex && !has_rowid && !has_async && !has_reqwest && !has_allow {
        return;
    }
    if has_regex {
        check_regex_outside_lazy(rel, prod, raw_hits);
    }
    if has_rowid && prod.to_ascii_uppercase().contains("WITHOUT ROWID") {
        check_without_rowid(rel, prod, raw_hits);
    }
    if has_async {
        check_blocking_in_async(rel, prod, raw_hits);
    }
    if has_reqwest && rel != "crates/bistre-core/src/platform/http_clients.rs" {
        check_reqwest_ctors(rel, prod, raw_hits);
    }
    if has_allow {
        check_untracked_allows(rel, prod, raw_hits);
    }
}

fn check_regex_outside_lazy(rel: &str, prod: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    let prod_no_lazy = mask_lazy_and_macro_blocks(prod);
    if let Some(re) = RE_REGEX_CTOR.as_ref() {
        for m in re.find_iter(&prod_no_lazy) {
            if !is_inside_line_comment(&prod_no_lazy, m.start()) {
                record_hit(
                    raw_hits,
                    rel,
                    "rust-regex-outside-lazylock",
                    line_number_at(&prod_no_lazy, m.start()),
                    format!("calls `{}` outside LazyLock/OnceLock.", m.as_str()),
                    "Hoist regex compilation into `static RE: LazyLock<...>`.",
                );
            }
        }
    }
}

fn check_without_rowid(rel: &str, prod: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    let upper = prod.to_ascii_uppercase();
    if let Some(re) = RE_CREATE_WITHOUT_ROWID.as_ref() {
        for m in re.find_iter(&upper) {
            if RE_TEXT_OR_BLOB
                .as_ref()
                .is_some_and(|tb| tb.is_match(m.as_str()))
            {
                record_hit(
                    raw_hits,
                    rel,
                    "rust-sqlite-without-rowid",
                    line_number_at(prod, m.start()),
                    "defines a WITHOUT ROWID table with TEXT/BLOB columns.".to_owned(),
                    "Remove WITHOUT ROWID from tables storing TEXT/BLOB payloads.",
                );
            }
        }
    }
}

fn check_blocking_in_async(rel: &str, prod: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    if !prod.contains("std::fs::")
        && !prod.contains("Connection::open")
        && !prod.contains("Command::new")
    {
        return;
    }
    let (Some(af_re), Some(blk_re)) = (RE_ASYNC_FN.as_ref(), RE_BLOCKING_IN_ASYNC.as_ref()) else {
        return;
    };
    let prod_bytes = prod.as_bytes();
    for caps in af_re.captures_iter(prod) {
        let Some(full) = caps.get(0) else { continue };
        if is_inside_line_comment(prod, full.start()) {
            continue;
        }
        let fn_name = caps.get(1).map_or("", |m| m.as_str());
        let Some(open_brace) =
            find_next_rust_top_level_char(prod_bytes, full.end(), b'{', Some(b';'))
        else {
            continue;
        };
        let close_end = match_balanced_rust(prod_bytes, open_brace, b'{', b'}');
        let body = mask_spawn_blocking_calls(prod.get(open_brace..close_end).unwrap_or(""));
        for bm in blk_re.find_iter(&body) {
            if !is_inside_line_comment(&body, bm.start()) {
                record_hit(
                    raw_hits,
                    rel,
                    "rust-async-blocking",
                    line_number_at(prod, open_brace + bm.start()),
                    format!(
                        "calls blocking `{}` inside `async fn {fn_name}`.",
                        bm.as_str()
                    ),
                    "Move blocking I/O into `spawn_blocking` or use async APIs.",
                );
            }
        }
    }
}

fn check_reqwest_ctors(rel: &str, prod: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    if let Some(re) = RE_REQWEST_CTOR.as_ref() {
        for m in re.find_iter(prod) {
            if !is_inside_line_comment(prod, m.start()) {
                record_hit(
                    raw_hits,
                    rel,
                    "rust-reqwest-client",
                    line_number_at(prod, m.start()),
                    "constructs a reqwest client outside `http_clients.rs`.".to_owned(),
                    "Build shared HTTP clients via `bistre_core::platform::http_clients`.",
                );
            }
        }
    }
}

fn check_untracked_allows(rel: &str, prod: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    let allow_scan = if rel == "crates/bistre-ffi/src/lib.rs" {
        match RE_FRB_MOD_ALLOW.as_ref() {
            Some(re) => re.replace(prod, "pub mod frb_generated;").into_owned(),
            None => prod.to_owned(),
        }
    } else {
        prod.to_owned()
    };
    if let Some(re) = RE_ALLOW_CLIPPY.as_ref() {
        for m in re.find_iter(&allow_scan) {
            if !is_inside_line_comment(&allow_scan, m.start())
                && !RE_TRACKING_TAG
                    .as_ref()
                    .is_some_and(|tag| tag.is_match(m.as_str()))
            {
                record_hit(
                    raw_hits,
                    rel,
                    "rust-lint-bypass",
                    line_number_at(&allow_scan, m.start()),
                    format!(
                        "adds `{}` without an explicit tracking issue tag.",
                        m.as_str()
                    ),
                    "Fix the clippy warning or use `#[expect(..., reason = \"...\")]`.",
                );
            }
        }
    }
}

fn record_hit(
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
    rel: &str,
    rule: &str,
    line: usize,
    message: String,
    fix_hint: &str,
) {
    raw_hits
        .entry(format!("{rel}::{rule}"))
        .or_default()
        .push(Finding::error(rel, line, rule, message, fix_hint));
}

fn mask_lazy_and_macro_blocks(src: &str) -> String {
    let mut out = src.as_bytes().to_vec();
    let bytes = src.as_bytes();
    for re in [RE_LAZY_STATIC.as_ref(), RE_COMPILE_STATIC_REGEX.as_ref()]
        .into_iter()
        .flatten()
    {
        for m in re.find_iter(src) {
            let end = find_annotated_rust_item_end(bytes, m.start());
            blank_preserving_newlines(&mut out, m.start(), end);
        }
    }
    if let Some(re) = RE_GET_OR_INIT.as_ref() {
        for m in re.find_iter(src) {
            if let Some(rel_open) = src.get(m.start()..).and_then(|s| s.find('(')) {
                let open = m.start() + rel_open;
                let end = match_balanced_rust(bytes, open, b'(', b')');
                blank_preserving_newlines(&mut out, m.start(), end);
            }
        }
    }
    match String::from_utf8(out) {
        Ok(s) => s,
        Err(_) => src.to_owned(),
    }
}

fn mask_spawn_blocking_calls(body: &str) -> String {
    let mut out = body.as_bytes().to_vec();
    let bytes = body.as_bytes();
    if let Some(re) = RE_SPAWN_BLOCKING.as_ref() {
        for m in re.find_iter(body) {
            if let Some(rel_open) = body.get(m.start()..).and_then(|s| s.find('(')) {
                let open = m.start() + rel_open;
                let end = match_balanced_rust(bytes, open, b'(', b')');
                blank_preserving_newlines(&mut out, m.start(), end);
            }
        }
    }
    match String::from_utf8(out) {
        Ok(s) => s,
        Err(_) => body.to_owned(),
    }
}
