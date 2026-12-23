//! Process-spawn, mmap, error-silencing, FFI safety, and SQLite error-code cast gates.

use std::collections::BTreeSet;

use crate::guard::fs_util::{has_ext_ci, lazy_re, line_number_at};
use crate::guard::source_scanner::{is_inside_line_comment, match_balanced_rust};
use crate::workspace_scan::EXACT_GENERATED_FILES;
use crate::{AUDITED_UNSAFE_FILES, Finding};

const PROCESS_SPAWN_ALLOWLIST: &[&str] = &[
    "crates/bistre-core/src/platform/process_util.rs",
    "crates/bistre-daemon/src/power_linux.rs",
];

lazy_re!(
    RE_MMAP,
    r"\bmemmap2?\b|\bMmap(?:Mut|Options|Choice)?::|\.memory_map\("
);
lazy_re!(RE_MEMMAP_DEP, r"(?m)^\s*memmap2?\s*=");
lazy_re!(RE_DART_SPAWN, r"\bProcess\.(run|runSync|start)\(");
lazy_re!(RE_DART_HTTP, r"\bHttpClient\s*\(");
lazy_re!(
    RE_RAW_CMD,
    r"\b(?:(?:std|tokio)::process::)?Command\s*::\s*new\s*\(|\buse\s+(?:std|tokio)::process::Command\s+as\s+[A-Za-z0-9_]+"
);
lazy_re!(RE_RUST_DISCARD, r"\blet _\s*=");
lazy_re!(RE_RUST_ASSIGN_DISCARD, r"^_\s*=[^>]");
lazy_re!(
    RE_SILENCED_STORE,
    r"(?s)((storage|vault)\s*\.\s*\w+\([^;]*?\)\s*\.ok\(\))|(if let Ok\([^)]*\)\s*=\s*(self\.)?(storage|vault)\s*\.)|((?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\([^;]*?\)\s*\.ok\(\))|(if let Ok\([^)]*\)\s*=\s*(?:[a-z_]+::)?(?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\s*\()"
);
lazy_re!(
    RE_SILENCED_UNWRAP_OR,
    r"(?s)(?:storage|vault)\s*\.\s*\w+\([^();{}?]*\)\s*\.unwrap_or(?:_else)?\s*\(|(?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\([^();{}?]*\)\s*\.unwrap_or(?:_else)?\s*\("
);
lazy_re!(
    RE_FFI_FN,
    r#"extern\s+"(?:C|system)"\s+fn\s+([A-Za-z0-9_]+)"#
);
lazy_re!(RE_CATCH_UNWIND, r"\bcatch_unwind\s*\(");
lazy_re!(RE_LINE_COMMENT, r"//[^\n]*");
lazy_re!(
    RE_RAW_PTR_SUPPRESS,
    r"#!?\[\s*(?:expect|allow)\s*\([^)]*\bclippy::not_unsafe_ptr_arg_deref\b"
);
lazy_re!(
    RE_SQLITE_CAST,
    r"\bErrorCode::[A-Za-z0-9_]+\s+as\s+(?:i32|c_int|std::os::raw::c_int|core::ffi::c_int)\b"
);
lazy_re!(
    RE_SQLITE_FFI_NEW,
    r"(?s)\bffi::Error::new\s*\([^)]{0,200}\bErrorCode::"
);
lazy_re!(RE_AUDIT_ID, r"\b(?:A-\d{3}|R2-[A-Z]\d+|EVO-\d+)\b");

/// Flags disallowed unsafe lint suppressions in Rust text.
pub(crate) fn check_rust_unsafe_text(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let mut reported_allow = false;
    let mut reported_expect = false;
    let lines: Vec<&str> = text.lines().collect();
    for (idx, line) in lines.iter().enumerate() {
        let t = line.trim();
        if !(t.starts_with("#[") || t.starts_with("#![")) {
            continue;
        }
        if rel == "crates/bistre-ffi/src/lib.rs"
            && lines
                .get(idx + 1)
                .is_some_and(|n| n.trim() == "pub mod frb_generated;")
        {
            continue;
        }
        if !reported_allow && t.contains("allow(") && t.contains("unsafe_code") {
            reported_allow = true;
            let attr = ["#[allow(", "unsafe_code)]"].concat();
            findings.push(Finding::error(
                rel,
                1,
                "lint-bypass",
                format!("[lint-bypass] {rel} uses {attr}; only audited shims may use expect with reason."),
                "Use audited expect(unsafe_code, reason = ...) in allowlisted shims only.",
            ));
        }
        if !reported_expect
            && !AUDITED_UNSAFE_FILES.contains(&rel)
            && t.contains("expect(")
            && t.contains("unsafe_code")
        {
            reported_expect = true;
            let attr = ["#[expect(", "unsafe_code)]"].concat();
            findings.push(Finding::error(
                rel,
                1,
                "lint-bypass",
                format!(
                    "[lint-bypass] {rel} uses {attr} outside the audited unsafe shim allowlist."
                ),
                "Move audited unsafe FFI code into an allowlisted shim crate.",
            ));
        }
    }
}

/// Checks process-spawn, Dart `HttpClient` layer boundary, and mmap bans on one file.
pub(crate) fn check_process_spawn_and_mmap_file(
    rel: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    if rel.starts_with("apps/bistre_app/lib/") && has_ext_ci(rel, "dart") {
        check_dart_process_and_http(rel, text, findings);
        return;
    }
    if !rel.starts_with("crates/") {
        return;
    }
    if rel.ends_with("Cargo.toml") {
        if text.contains("memmap") && RE_MEMMAP_DEP.as_ref().is_some_and(|re| re.is_match(text)) {
            findings.push(Finding::error(
                rel,
                1,
                "mmap-ban",
                "declares a memmap dependency (stream with std::io::Read instead).",
                "Remove memmap dependencies and use bounded streaming std::io::Read.",
            ));
        }
        return;
    }
    if !has_ext_ci(rel, "rs") || EXACT_GENERATED_FILES.contains(&rel) {
        return;
    }
    let check_cmd = !PROCESS_SPAWN_ALLOWLIST.contains(&rel) && text.contains("Command");
    let check_mmap =
        text.contains("memmap") || text.contains("Mmap") || text.contains("memory_map");
    if !check_cmd && !check_mmap {
        return;
    }
    for (i, line) in text.split('\n').enumerate() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        if check_cmd && RE_RAW_CMD.as_ref().is_some_and(|re| re.is_match(line)) {
            findings.push(Finding::error(
                rel,
                i + 1,
                "process-spawn",
                "uses raw Command::new (or qualified/aliased process::Command); spawn via `bistre_core::process_util::no_window_command` and `spawn_contained` (or `run_bounded`).",
                "Use `bistre_core::process_util::no_window_command` + `spawn_contained` or `run_bounded`.",
            ));
        }
        if check_mmap && RE_MMAP.as_ref().is_some_and(|re| re.is_match(line)) {
            findings.push(Finding::error(
                rel,
                i + 1,
                "mmap-ban",
                "uses memory-mapped I/O (SIGBUS on concurrently modified files).",
                "Stream files with bounded std::io::Read instead of mmap.",
            ));
        }
    }
}

fn check_dart_process_and_http(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !text.contains("Process.") && !text.contains("HttpClient") {
        return;
    }
    for (i, line) in text.split('\n').enumerate() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        if RE_DART_SPAWN.as_ref().is_some_and(|re| re.is_match(line)) {
            findings.push(Finding::error(
                rel,
                i + 1,
                "process-spawn",
                "starts a process from Dart; add a typed core helper that uses run_bounded.",
                "Move process execution into bistre-core via `run_bounded`.",
            ));
        }
        if RE_DART_HTTP.as_ref().is_some_and(|re| re.is_match(line)) {
            findings.push(Finding::error(
                rel,
                i + 1,
                "layer-boundary",
                "constructs dart:io HttpClient in Flutter UI; delegate HTTP to bistre-core.",
                "Delegate HTTP transport to bistre-core instead of dart:io HttpClient.",
            ));
        }
    }
}

/// Checks error silencing (`let _ =`, `_ =` unconditionally; storage/vault/policy drops gated on prod).
pub(crate) fn check_error_silencing_file(
    rel: &str,
    content: &str,
    prod: &str,
    unconditional_findings: &mut Vec<Finding>,
    prod_silencing: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") || !has_ext_ci(rel, "rs") || EXACT_GENERATED_FILES.contains(&rel)
    {
        return;
    }
    if !rel.ends_with("/tests.rs") {
        if (content.contains(".ok()") || content.contains("if let Ok"))
            && let Some(re) = RE_SILENCED_STORE.as_ref()
        {
            for m in re.find_iter(prod) {
                prod_silencing.push(Finding::error(
                    rel,
                    line_number_at(prod, m.start()),
                    "error-silencing",
                    "drops a storage/vault/policy error (`.ok()` or `if let Ok`); propagate it or log it with its key.",
                    "Propagate the error with `?` or log a typed DiagnosticKey.",
                ));
            }
        }
        if content.contains(".unwrap_or")
            && let Some(re) = RE_SILENCED_UNWRAP_OR.as_ref()
        {
            for m in re.find_iter(prod) {
                prod_silencing.push(Finding::error(
                    rel,
                    line_number_at(prod, m.start()),
                    "error-silencing",
                    "masks a storage/vault/policy error with unwrap_or; propagate or log a DiagnosticKey.",
                    "Propagate the error with `?` or log a typed DiagnosticKey.",
                ));
            }
        }
    }
    if !content.contains("let _") && !content.contains("_ =") {
        return;
    }
    for (i, raw) in content.split('\n').enumerate() {
        let line = raw.trim_start();
        if line.starts_with("//") {
            continue;
        }
        if RE_RUST_DISCARD.as_ref().is_some_and(|re| re.is_match(line))
            || (RE_RUST_ASSIGN_DISCARD
                .as_ref()
                .is_some_and(|re| re.is_match(line))
                && !line.contains("=>"))
        {
            unconditional_findings.push(Finding::error(
                rel,
                i + 1,
                "error-silencing",
                "discards a value with `let _ =` or `_ =`; handle, propagate, or log it.",
                "Propagate the Result with `?` or handle/log the error explicitly.",
            ));
        }
    }
}

/// Checks FFI `catch_unwind` + `not_unsafe_ptr_arg_deref` and SQLite `ErrorCode` integer casts.
pub(crate) fn check_rust_ffi_and_sqlite_file(
    rel: &str,
    raw: &str,
    prod: &str,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") || !has_ext_ci(rel, "rs") || EXACT_GENERATED_FILES.contains(&rel)
    {
        return;
    }
    if (raw.contains("extern ") || raw.contains("not_unsafe_ptr_arg_deref"))
        && let Some(ffi_re) = RE_FFI_FN.as_ref()
    {
        let prod_bytes = prod.as_bytes();
        for caps in ffi_re.captures_iter(prod) {
            let Some(full) = caps.get(0) else { continue };
            let name = caps.get(1).map_or("", |m| m.as_str());
            let Some(rel_open) = prod.get(full.end()..).and_then(|s| s.find('{')) else {
                continue;
            };
            let open_brace = full.end() + rel_open;
            let body_end = match_balanced_rust(prod_bytes, open_brace, b'{', b'}');
            let body_raw = prod.get(open_brace..body_end).unwrap_or("");
            let stripped = match RE_LINE_COMMENT.as_ref() {
                Some(re) => re.replace_all(body_raw, ""),
                None => std::borrow::Cow::Borrowed(body_raw),
            };
            if !RE_CATCH_UNWIND
                .as_ref()
                .is_some_and(|re| re.is_match(&stripped))
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(prod, full.start()),
                    "ffi-safety",
                    format!("FFI function `{name}` must guard its body with `std::panic::catch_unwind(...)`."),
                    "Wrap the FFI body in `std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| ...))`.",
                ));
            }
        }
        if RE_RAW_PTR_SUPPRESS
            .as_ref()
            .is_some_and(|re| re.is_match(prod))
        {
            findings.push(Finding::error(
                rel,
                1,
                "ffi-safety",
                "suppressions of `clippy::not_unsafe_ptr_arg_deref` are forbidden.",
                "Validate raw pointers in an explicit unsafe block or take safe references.",
            ));
        }
    }
    if raw.contains("ErrorCode::") {
        let mut hit_lines = BTreeSet::new();
        for pat in [RE_SQLITE_CAST.as_ref(), RE_SQLITE_FFI_NEW.as_ref()]
            .into_iter()
            .flatten()
        {
            for m in pat.find_iter(raw) {
                if is_inside_line_comment(raw, m.start()) {
                    continue;
                }
                let line = line_number_at(raw, m.start());
                if hit_lines.insert(line) {
                    findings.push(Finding::error(
                        rel,
                        line,
                        "rust-sqlite-errorcode-cast",
                        "casts `rusqlite::ErrorCode` to an integer or passes it to `ffi::Error::new(...)`; use `rusqlite::ffi::SQLITE_*` constants instead.",
                        "Use `rusqlite::ffi::SQLITE_*` constants rather than casting `ErrorCode` discriminants.",
                    ));
                }
            }
        }
    }
}

/// Bans internal tracking/audit IDs inside source comments under `crates/`, `apps/`, and `tools/`.
pub(crate) fn check_audit_id_comments(
    rel: &str,
    ext: &str,
    name: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    if !(rel.starts_with("crates/") || rel.starts_with("apps/") || rel.starts_with("tools/")) {
        return;
    }
    let Some(re) = RE_AUDIT_ID.as_ref() else {
        return;
    };
    if !re.is_match(text) {
        return;
    }
    let hash_comments = matches!(ext, ".sh" | ".ps1" | ".py" | ".yml" | ".yaml" | ".cmake")
        || name == "CMakeLists.txt";
    let semicolon_comments = ext == ".iss";
    let single_quote_strings = ext == ".dart";
    let mut in_block = false;
    for (idx, line) in text.lines().enumerate() {
        let matched = if hash_comments {
            extract_hash_comment(line).and_then(|c| re.find(c).map(|m| m.as_str()))
        } else if semicolon_comments {
            let trimmed = line.trim_start();
            trimmed
                .starts_with(';')
                .then(|| re.find(trimmed).map(|m| m.as_str()))
                .flatten()
        } else {
            find_audit_id_in_c_style_comments(line, single_quote_strings, &mut in_block, re)
        };
        if let Some(id) = matched {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "audit-id-comment",
                format!(
                    "[audit-id-comment] {rel}:{} cites internal tracking/audit ID `{id}` in a comment; state the invariant directly instead.",
                    idx + 1
                ),
                "Remove the internal tracking ID and state the invariant directly.",
            ));
        }
    }
}

fn extract_hash_comment(line: &str) -> Option<&str> {
    let bytes = line.as_bytes();
    let mut quote: Option<u8> = None;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if let Some(q) = quote {
            if b == b'\\' && q == b'"' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
        } else if b == b'"' || b == b'\'' {
            quote = Some(b);
        } else if b == b'#' {
            return line.get(i..);
        }
        i += 1;
    }
    None
}

fn find_audit_id_in_c_style_comments<'a>(
    line: &'a str,
    single_quote_strings: bool,
    in_block: &mut bool,
    re: &regex::Regex,
) -> Option<&'a str> {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut quote: Option<u8> = None;
    while i < bytes.len() {
        if *in_block {
            let start = i;
            if let Some(end_rel) = line.get(start..).and_then(|s| s.find("*/")) {
                let seg = line.get(start..start + end_rel).unwrap_or("");
                *in_block = false;
                if let Some(m) = re.find(seg) {
                    return Some(m.as_str());
                }
                i = start + end_rel + 2;
                continue;
            }
            let seg = line.get(start..).unwrap_or("");
            return re.find(seg).map(|m| m.as_str());
        }
        let Some(&b) = bytes.get(i) else { break };
        if let Some(q) = quote {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
            i += 1;
            continue;
        }
        if b == b'"' || (single_quote_strings && b == b'\'') {
            quote = Some(b);
            i += 1;
            continue;
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            return line.get(i..).and_then(|s| re.find(s)).map(|m| m.as_str());
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            *in_block = true;
            i += 2;
            continue;
        }
        i += 1;
    }
    None
}
