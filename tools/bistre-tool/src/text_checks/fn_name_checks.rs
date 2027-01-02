//! Concise function-name length guards across Rust, Python, Kotlin, and C++ files.

use std::path::Path;

use proc_macro2::TokenTree;

use crate::Finding;

/// Maximum permitted function/method identifier length across all languages.
pub(crate) const MAX_FN_NAME_CHARS: usize = 32;

/// Checks one function or method identifier against `MAX_FN_NAME_CHARS` and standalone `and` bundling.
///
/// Exempts JVM JNI ABI exports (`Java_*`), whose exact mangled names are required by JNI.
pub(crate) fn check_fn_ident(rel: &str, line: usize, name: &str, findings: &mut Vec<Finding>) {
    if name.starts_with("Java_") {
        return;
    }
    if super::filename_checks::has_bundled_conjunction(name) {
        findings.push(Finding::error(
            rel,
            line.max(1),
            "fn-name-no-bundling",
            format!("Forbidden `and` bundling in function name `{name}`."),
            "Split unrelated duties or rename to one concise domain verb without `and` (see `AGENTS.md` and `SOUL.md`).",
        ));
    }
    if name.len() <= MAX_FN_NAME_CHARS {
        return;
    }
    findings.push(Finding::error(
        rel,
        line.max(1),
        "fn-name-concise",
        format!(
            "Overly long function name `{name}` ({} chars, max {MAX_FN_NAME_CHARS}).",
            name.len()
        ),
        "Shorten to a concise, recognizable domain name without redundant clauses (see `AGENTS.md` and `SOUL.md`).",
    ));
}

/// Scans `proptest! { ... }` and `macro_rules! with_engine_rpc_table` bodies for
/// `fn <ident>(` declarations violating `MAX_FN_NAME_CHARS` or standalone `and` bundling.
pub(crate) fn check_macro_fn_names(rel: &str, node: &syn::ItemMacro, findings: &mut Vec<Finding>) {
    let is_proptest = node
        .mac
        .path
        .segments
        .last()
        .is_some_and(|seg| seg.ident == "proptest");
    let is_rpc_table = node
        .ident
        .as_ref()
        .is_some_and(|id| id == "with_engine_rpc_table");
    if !is_proptest && !is_rpc_table {
        return;
    }
    scan_token_stream_fns(rel, node.mac.tokens.clone(), findings);
}

fn scan_token_stream_fns(rel: &str, stream: proc_macro2::TokenStream, findings: &mut Vec<Finding>) {
    let mut expect_fn_ident = false;
    for tt in stream {
        match tt {
            TokenTree::Ident(ident) => {
                let s = ident.to_string();
                if expect_fn_ident {
                    check_fn_ident(rel, ident.span().start().line, &s, findings);
                    expect_fn_ident = false;
                } else if s == "fn" {
                    expect_fn_ident = true;
                }
            }
            TokenTree::Group(group) => {
                expect_fn_ident = false;
                scan_token_stream_fns(rel, group.stream(), findings);
            }
            TokenTree::Punct(_) | TokenTree::Literal(_) => {
                expect_fn_ident = false;
            }
        }
    }
}

/// Scans Python, Kotlin, and C++ source/test files for function declarations exceeding `MAX_FN_NAME_CHARS`.
pub(crate) fn check_script_fn_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(ext) = Path::new(rel).extension().and_then(|e| e.to_str()) else {
        return;
    };
    if ext.eq_ignore_ascii_case("py") {
        scan_python_fns(rel, text, findings);
    } else if ext.eq_ignore_ascii_case("kt") {
        scan_kotlin_fns(rel, text, findings);
    } else if ext.eq_ignore_ascii_case("cpp")
        || ext.eq_ignore_ascii_case("cc")
        || ext.eq_ignore_ascii_case("h")
        || ext.eq_ignore_ascii_case("hpp")
    {
        scan_cpp_fns(rel, text, findings);
    }
}

fn scan_python_fns(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim_start();
        let rest = trimmed
            .strip_prefix("async def ")
            .or_else(|| trimmed.strip_prefix("def "));
        if let Some(after_def) = rest
            && let Some((name, _)) = after_def.split_once('(')
        {
            let name = name.trim();
            if is_ident(name) {
                check_fn_ident(rel, idx + 1, name, findings);
            }
        }
    }
}

fn scan_kotlin_fns(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    for (idx, line) in text.lines().enumerate() {
        let code = line.split("//").next().unwrap_or_default().trim();
        if code.is_empty() || code.starts_with('*') || code.starts_with("/*") {
            continue;
        }
        let Some(pos) = find_keyword_token(code, "fun") else {
            continue;
        };
        let prefix = code.get(..pos).unwrap_or_default();
        if find_keyword_token(prefix, "override").is_some() {
            continue;
        }
        let mut rest = code.get(pos + 3..).unwrap_or_default().trim_start();
        if rest.starts_with('<')
            && let Some(close) = rest.find('>')
        {
            rest = rest.get(close + 1..).unwrap_or_default().trim_start();
        }
        if let Some((before_paren, _)) = rest.split_once('(') {
            let name = before_paren
                .rsplit('.')
                .next()
                .unwrap_or(before_paren)
                .trim();
            if is_ident(name) {
                check_fn_ident(rel, idx + 1, name, findings);
            }
        }
    }
}

fn scan_cpp_fns(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    const KEYWORDS: &[&str] = &[
        "if",
        "for",
        "while",
        "switch",
        "catch",
        "return",
        "sizeof",
        "alignof",
        "decltype",
        "static_assert",
    ];
    let lines: Vec<&str> = text.lines().collect();
    let mut i = 0_usize;
    while let Some(raw_line) = lines.get(i) {
        let first_code = raw_line.split("//").next().unwrap_or_default().trim();
        if first_code.is_empty()
            || first_code.starts_with('#')
            || first_code.starts_with('*')
            || first_code.starts_with("/*")
            || !first_code.contains('(')
        {
            i += 1;
            continue;
        }
        let sig_line = i + 1;
        let mut combined = first_code.to_owned();
        let mut j = i;
        while !combined.ends_with('{') && !combined.ends_with(';') && j - i < 8 {
            let Some(next_raw) = lines.get(j + 1) else {
                break;
            };
            j += 1;
            let next_code = next_raw.split("//").next().unwrap_or_default().trim();
            if next_code.is_empty() || next_code.starts_with('#') {
                break;
            }
            combined.push(' ');
            combined.push_str(next_code);
        }
        i = j + 1;
        if !combined.ends_with('{') {
            continue;
        }
        let Some((before_paren, _)) = combined.split_once('(') else {
            continue;
        };
        let raw_ident = before_paren
            .split_whitespace()
            .last()
            .unwrap_or_default()
            .trim_start_matches(['*', '&', '~']);
        let name = raw_ident.rsplit("::").next().unwrap_or(raw_ident);
        if is_ident(name) && !KEYWORDS.contains(&name) {
            check_fn_ident(rel, sig_line, name, findings);
        }
    }
}

fn find_keyword_token(line: &str, kw: &str) -> Option<usize> {
    let bytes = line.as_bytes();
    let kw_len = kw.len();
    let mut start = 0;
    while let Some(rel_pos) = line.get(start..)?.find(kw) {
        let pos = start + rel_pos;
        let left_ok = pos == 0
            || bytes
                .get(pos - 1)
                .is_some_and(|b| !b.is_ascii_alphanumeric() && *b != b'_');
        let right_ok = bytes.get(pos + kw_len).is_some_and(u8::is_ascii_whitespace);
        if left_ok && right_ok {
            return Some(pos);
        }
        start = pos + kw_len;
    }
    None
}

fn is_ident(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}
