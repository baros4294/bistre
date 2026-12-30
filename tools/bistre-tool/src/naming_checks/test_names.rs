//! Test-name hygiene guards for Rust (`#[test]`), Dart (`test`/`testWidgets`/`group`),
//! and Python (`def test_*`).

use std::sync::LazyLock;

use regex_lite::Regex;

use super::{compile_re, has_and_join_token};
use crate::Finding;

const MAX_IDENT_TEST_LEN: usize = 64;
const MAX_DART_TEST_LEN: usize = 72;

static DART_AND_RE: LazyLock<Option<Regex>> = LazyLock::new(|| compile_re(r"(?i)\band\b"));
static WAVE_TEST_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)(?:^|[^a-z0-9])wave[\s_-]*\d+[a-z]*(?:$|[^a-z0-9])"));
static TEST_PR_REF_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)\bPR\s*#\d+\b|\(\s*#\d+\s*\)|#[1-9]\d{1,5}\b"));
static PY_TEST_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"^\s*(?:async\s+)?def\s+(test_[A-Za-z0-9_]+)\s*\("));
static DART_TEST_CALL_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"\b(?:test|testWidgets|group)\s*\("));

/// Scans test names in Rust, Dart, and Python files for concise, clean naming.
pub fn scan_test_names(rel: &str, text: &str, ext: &str, findings: &mut Vec<Finding>) {
    match ext {
        "rs" => scan_rust_test_names(rel, text, findings),
        "py" => scan_python_test_names(rel, text, findings),
        "dart" if is_dart_test_path(rel) => scan_dart_test_names(rel, text, findings),
        _ => {}
    }
}

fn is_dart_test_path(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/test/")
        || rel.starts_with("apps/bistre_app/integration_test/")
        || rel.starts_with("tools/bistre_lints/test/")
}

fn scan_rust_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Ok(ast) = syn::parse_file(text) else {
        return;
    };
    scan_rust_items(rel, &ast.items, findings);
}

fn scan_rust_items(rel: &str, items: &[syn::Item], findings: &mut Vec<Finding>) {
    for item in items {
        match item {
            syn::Item::Fn(item_fn) if has_test_attr(&item_fn.attrs) => {
                let name = item_fn.sig.ident.to_string();
                let line = item_fn.sig.ident.span().start().line;
                validate_ident_test_name(rel, line, &name, "Rust", findings);
            }
            syn::Item::Mod(item_mod) => {
                if let Some((_, inner)) = &item_mod.content {
                    scan_rust_items(rel, inner, findings);
                }
            }
            _ => {}
        }
    }
}

fn has_test_attr(attrs: &[syn::Attribute]) -> bool {
    attrs.iter().any(|attr| {
        attr.path()
            .segments
            .last()
            .is_some_and(|seg| seg.ident == "test")
    })
}

fn scan_python_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(re) = PY_TEST_RE.as_ref() else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        if let Some(caps) = re.captures(line)
            && let Some(m) = caps.get(1)
        {
            validate_ident_test_name(rel, idx + 1, m.as_str(), "Python", findings);
        }
    }
}

fn validate_ident_test_name(
    rel: &str,
    line: usize,
    name: &str,
    lang: &str,
    findings: &mut Vec<Finding>,
) {
    if has_and_join_token(name) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("{lang} test `{name}` uses an `and` join."),
            "Use a concise single-behavior test name without `_and_`.",
        ));
    }
    if WAVE_TEST_RE.as_ref().is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("{lang} test `{name}` contains a `Wave <N>` label."),
            "Remove the Wave label and name the tested behavior directly.",
        ));
    }
    if name.len() > MAX_IDENT_TEST_LEN {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!(
                "{lang} test `{name}` is too long ({} chars > {MAX_IDENT_TEST_LEN}).",
                name.len()
            ),
            "Shorten the test name to a concise identifier.",
        ));
    }
}

fn scan_dart_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(call_re) = DART_TEST_CALL_RE.as_ref() else {
        return;
    };
    for m in call_re.find_iter(text) {
        let Some((name, line)) = extract_dart_first_string_arg(text, m.end()) else {
            continue;
        };
        validate_dart_test_name(rel, line, &name, findings);
    }
}

fn extract_dart_first_string_arg(text: &str, start: usize) -> Option<(String, usize)> {
    let bytes = text.as_bytes();
    let mut i = start;
    let mut result = String::new();
    let mut first_pos: Option<usize> = None;

    loop {
        while let Some(&b) = bytes.get(i) {
            if b.is_ascii_whitespace() {
                i += 1;
            } else {
                break;
            }
        }
        let &quote = bytes.get(i)?;
        if quote != b'\'' && quote != b'"' {
            break;
        }
        if first_pos.is_none() {
            first_pos = Some(i);
        }
        i += 1;
        let seg_start = i;
        while let Some(&b) = bytes.get(i) {
            if b == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if b == quote {
                if let Some(seg) = text.get(seg_start..i) {
                    result.push_str(seg);
                }
                i += 1;
                break;
            }
            i += 1;
        }
    }

    let pos = first_pos?;
    let line = text.get(..pos).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    });
    Some((result, line))
}

fn validate_dart_test_name(rel: &str, line: usize, name: &str, findings: &mut Vec<Finding>) {
    if name.contains('&') {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains `&`."),
            "Use a concise single-behavior test name without `&`.",
        ));
    }
    if DART_AND_RE.as_ref().is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` uses an `and` join."),
            "Use a concise single-behavior test name without `and`.",
        ));
    }
    if WAVE_TEST_RE.as_ref().is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains a `Wave <N>` label."),
            "Remove the Wave label and name the tested behavior directly.",
        ));
    }
    if TEST_PR_REF_RE.as_ref().is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains an external PR reference."),
            "Remove the external PR/# reference from the test name.",
        ));
    }
    if name.len() > MAX_DART_TEST_LEN {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!(
                "Dart test `{name}` is too long ({} chars > {MAX_DART_TEST_LEN}).",
                name.len()
            ),
            "Shorten the test name to a concise phrase (<= 72 chars).",
        ));
    }
}
