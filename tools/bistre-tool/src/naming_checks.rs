//! Repository file-name, test-name, and history-noise (`Wave <N>`, PR/#) guards.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::scan_util::{
    StaticRegex, extract_hash_comment_segment, extract_slash_comment_segment, line_number_at,
    resolve_re,
};

const MAX_FILE_STEM_LEN: usize = 55;

pub(crate) static WAVE_LABEL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)(?:^|[^a-z0-9])wave[\s_-]+\d+[a-z]*(?:$|[^a-z0-9])"));

pub(crate) static WAVE_IDENT_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)(?:^|[_-])wave[_-]?\d+[a-z]*(?:[_-]|$)"));

pub(crate) static PR_REF_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(
        r"(?i)\bPR\s*#\d+\b|\(\s*#\d+\s*\)|[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#\d+\b|(?:^|[\s(,])#[1-9]\d{1,4}\b|(?i)\b(?:issue|pull|mr|fix(?:es|ed)?|close[sd]?|ref(?:s)?|see)\s+#\d+\b",
    )
});

pub(crate) static FILE_PR_REF_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)(?:^|[_-])pr[_-]?\d+(?:[_-]|$)|#\d+"));

pub(crate) static DART_AND_RE: StaticRegex = LazyLock::new(|| Regex::new(r"(?i)\band\b"));

pub(crate) static PY_TEST_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"^\s*(?:async\s+)?def\s+(test_[A-Za-z0-9_]+)\s*\("));

pub(crate) static DART_TEST_CALL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"\b(?:test|testWidgets|group)\s*\("));

const SKIPPED_HISTORY_FILES: &[&str] = &[
    "CHANGELOG.md",
    "THIRD_PARTY_NOTICES.md",
    "Cargo.lock",
    "pubspec.lock",
    "docs/UI_STYLE_SHOWCASE.md",
    "tools/bistre-tool/src/naming_checks.rs",
    "tools/bistre-tool/src/doc_checks/hygiene.rs",
    "tools/bistre-tool/src/tests/naming.rs",
];

const NAMED_FILE_EXTS: &[&str] = &[
    "rs", "dart", "py", "sh", "ps1", "yml", "yaml", "md", "kt", "kts", "h", "hpp", "c", "cc",
    "cpp", "cmake",
];

fn is_exempt_showcase_path(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/test/style_showcase/") || rel == "docs/UI_STYLE_SHOWCASE.md"
}

fn is_history_scannable_file(rel: &str) -> bool {
    if SKIPPED_HISTORY_FILES.contains(&rel)
        || is_exempt_showcase_path(rel)
        || rel.contains("/fixtures/")
        || rel.ends_with("verification-metadata.xml")
    {
        return false;
    }
    Path::new(rel)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| NAMED_FILE_EXTS.iter().any(|e| e.eq_ignore_ascii_case(ext)))
}

fn has_and_join_token(ident: &str) -> bool {
    ident
        .split(['_', '-'])
        .any(|tok| tok.eq_ignore_ascii_case("and"))
}

/// Validates repository file names across source, test, script, workflow, and doc files.
pub fn check_repo_file_names(rel_paths: &[String], findings: &mut Vec<Finding>) {
    let wave_re = resolve_re(&WAVE_IDENT_RE, "WAVE_IDENT_RE", findings);
    let pr_re = resolve_re(&FILE_PR_REF_RE, "FILE_PR_REF_RE", findings);
    for rel in rel_paths {
        if is_exempt_showcase_path(rel)
            || rel.contains("/assets/")
            || rel.contains("/goldens/")
            || rel.starts_with("packaging/")
        {
            continue;
        }
        let path = Path::new(rel);
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            continue;
        };
        if !NAMED_FILE_EXTS.iter().any(|e| e.eq_ignore_ascii_case(ext)) {
            continue;
        }
        let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(file_name);
        validate_file_name(rel, file_name, stem, wave_re, pr_re, findings);
    }
}

fn validate_file_name(
    rel: &str,
    file_name: &str,
    stem: &str,
    wave_re: Option<&Regex>,
    pr_re: Option<&Regex>,
    findings: &mut Vec<Finding>,
) {
    if file_name.contains('&') {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!("File name `{file_name}` contains `&`."),
            "Rename the file to a concise single-concern name without `&`.",
        ));
    }
    if has_and_join_token(stem) {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!("File name `{file_name}` uses an `and` join."),
            "Rename the file to a concise single-concern name without `_and_` or `-and-`.",
        ));
    }
    if wave_re.is_some_and(|re| re.is_match(stem)) {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!("File name `{file_name}` contains a `Wave <N>` label."),
            "Rename the file to describe the component or behavior without a Wave label.",
        ));
    }
    if pr_re.is_some_and(|re| re.is_match(file_name)) {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!("File name `{file_name}` contains an external PR reference."),
            "Rename the file without PR numbers.",
        ));
    }
    if stem.len() > MAX_FILE_STEM_LEN {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!(
                "File name `{file_name}` is too long ({} chars > {MAX_FILE_STEM_LEN}).",
                stem.len()
            ),
            "Shorten the file name to a concise, single-concern identifier.",
        ));
    }
}

/// Scans comments, docstrings, docs, and test names for `Wave <N>` labels,
/// external PR/# references, and non-compliant test names.
pub fn scan_history_noise_and_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    scan_history_noise_with_ast(rel, text, None, findings);
}

/// Scans history noise and test names, reusing a pre-parsed `syn::File` AST for Rust files.
pub(crate) fn scan_history_noise_with_ast(
    rel: &str,
    text: &str,
    rust_ast: Option<&syn::File>,
    findings: &mut Vec<Finding>,
) {
    if !is_history_scannable_file(rel) {
        return;
    }
    let ext = Path::new(rel)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    scan_history_noise_lines(rel, text, &ext, findings);
    match ext.as_str() {
        "rs" => {
            if let Some(ast) = rust_ast {
                scan_rust_items(rel, &ast.items, findings);
            } else if let Ok(ast) = syn::parse_file(text) {
                scan_rust_items(rel, &ast.items, findings);
            }
        }
        "py" => scan_python_test_names(rel, text, findings),
        "dart" if is_dart_test_path(rel) => scan_dart_test_names(rel, text, findings),
        _ => {}
    }
}

fn scan_history_noise_lines(rel: &str, text: &str, ext: &str, findings: &mut Vec<Finding>) {
    let is_md = ext == "md";
    let is_slash_lang = matches!(
        ext,
        "rs" | "dart" | "kt" | "kts" | "h" | "hpp" | "c" | "cc" | "cpp"
    );
    let is_hash_lang = matches!(ext, "py" | "sh" | "ps1" | "yml" | "yaml" | "cmake");

    let wave_re = resolve_re(&WAVE_LABEL_RE, "WAVE_LABEL_RE", findings);
    let pr_re = resolve_re(&PR_REF_RE, "PR_REF_RE", findings);

    let mut in_block_comment = false;
    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        let segment = if is_md {
            Some(line)
        } else if is_slash_lang {
            extract_slash_comment_segment(line, &mut in_block_comment)
        } else if is_hash_lang {
            extract_hash_comment_segment(line)
        } else {
            None
        };

        let Some(seg) = segment else {
            continue;
        };
        if let Some(re) = wave_re
            && let Some(m) = re.find(seg)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-wave-label",
                format!(
                    "Forbidden Wave history label `{}` found.",
                    m.as_str().trim()
                ),
                "Describe the current behavior directly without `Wave <N>` labels.",
            ));
        }
        if let Some(re) = pr_re
            && let Some(m) = re.find(seg)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-pr-reference",
                format!("Forbidden external PR reference `{}` found.", m.as_str()),
                "State the invariant or rationale directly without external PR/# references.",
            ));
        }
    }
}

fn is_dart_test_path(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/test/")
        || rel.starts_with("apps/bistre_app/integration_test/")
        || rel.starts_with("tools/bistre_lints/test/")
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
    let Some(re) = resolve_re(&PY_TEST_RE, "PY_TEST_RE", findings) else {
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
    if resolve_re(&WAVE_IDENT_RE, "WAVE_IDENT_RE", findings).is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("{lang} test `{name}` contains a `Wave <N>` label."),
            "Remove the Wave label and name the tested behavior directly.",
        ));
    }
}

fn scan_dart_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(call_re) = resolve_re(&DART_TEST_CALL_RE, "DART_TEST_CALL_RE", findings) else {
        return;
    };
    let and_re = resolve_re(&DART_AND_RE, "DART_AND_RE", findings);
    let wave_re = resolve_re(&WAVE_LABEL_RE, "WAVE_LABEL_RE", findings);
    let pr_re = resolve_re(&PR_REF_RE, "PR_REF_RE", findings);

    for m in call_re.find_iter(text) {
        let Some((name, line)) = extract_dart_first_string_arg(text, m.end()) else {
            continue;
        };
        validate_dart_test_name(rel, line, &name, and_re, wave_re, pr_re, findings);
    }
}

fn extract_dart_first_string_arg(text: &str, start: usize) -> Option<(String, usize)> {
    let bytes = text.as_bytes();
    let mut i = start;
    let mut result = String::new();
    let mut first_pos: Option<usize> = None;

    loop {
        while bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
            i += 1;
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
    Some((result, line_number_at(text, pos)))
}

fn validate_dart_test_name(
    rel: &str,
    line: usize,
    name: &str,
    and_re: Option<&Regex>,
    wave_re: Option<&Regex>,
    pr_re: Option<&Regex>,
    findings: &mut Vec<Finding>,
) {
    if name.contains('&') {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains `&`."),
            "Use a concise single-behavior test name without `&`.",
        ));
    }
    if and_re.is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` uses an `and` join."),
            "Use a concise single-behavior test name without `and`.",
        ));
    }
    if wave_re.is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains a `Wave <N>` label."),
            "Remove the Wave label and name the tested behavior directly.",
        ));
    }
    if pr_re.is_some_and(|re| re.is_match(name)) {
        findings.push(Finding::error(
            rel,
            line,
            "test-name-hygiene",
            format!("Dart test `{name}` contains an external PR reference."),
            "Remove the external PR/# reference from the test name.",
        ));
    }
}
