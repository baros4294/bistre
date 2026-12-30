//! Repository file-name, test-name, and history-noise (`Wave <N>`, PR/#) guards.

mod test_names;

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

pub use test_names::scan_test_names;

const MAX_FILE_STEM_LEN: usize = 55;

static WAVE_LABEL_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)\bwave\s+\d+[a-z]*\b"));

static WAVE_IDENT_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)(?:^|[_-])wave[_-]?\d+[a-z]*(?:[_-]|$)"));

static PR_REF_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(
        r"(?i)\bPR\s*#\d+\b|\(\s*#\d+\s*\)|[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#\d+\b|(?:^|[\s(,])#[1-9]\d{1,4}\b|(?i)\b(?:issue|pull|mr|fix(?:es|ed)?|close[sd]?|ref(?:s)?|see)\s+#\d+\b",
    )
});

static FILE_PR_REF_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)(?:^|[_-])pr[_-]?\d+(?:[_-]|$)|#\d+"));

const SKIPPED_HISTORY_FILES: &[&str] = &[
    "CHANGELOG.md",
    "THIRD_PARTY_NOTICES.md",
    "Cargo.lock",
    "pubspec.lock",
    "docs/UI_STYLE_SHOWCASE.md",
    "tools/bistre-tool/src/naming_checks/mod.rs",
    "tools/bistre-tool/src/naming_checks/test_names.rs",
    "tools/bistre-tool/src/doc_checks/hygiene.rs",
    "tools/bistre-tool/src/tests/doc_parity_writing.rs",
    "tools/bistre-tool/src/tests/naming.rs",
];

const NAMED_FILE_EXTS: &[&str] = &[
    "rs", "dart", "py", "sh", "ps1", "yml", "yaml", "md", "kt", "kts", "h", "hpp", "c", "cc",
    "cpp", "cmake",
];

pub(super) fn compile_re(pat: &str) -> Option<Regex> {
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

pub(super) fn is_exempt_showcase_path(rel: &str) -> bool {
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

/// Validates repository file names across source, test, script, workflow, and doc files.
pub fn check_repo_file_names(rel_paths: &[String], findings: &mut Vec<Finding>) {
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
        validate_file_name(rel, file_name, stem, findings);
    }
}

fn validate_file_name(rel: &str, file_name: &str, stem: &str, findings: &mut Vec<Finding>) {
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
    if WAVE_IDENT_RE.as_ref().is_some_and(|re| re.is_match(stem)) {
        findings.push(Finding::error(
            rel,
            1,
            "file-name-hygiene",
            format!("File name `{file_name}` contains a `Wave <N>` label."),
            "Rename the file to describe the component or behavior without a Wave label.",
        ));
    }
    if FILE_PR_REF_RE
        .as_ref()
        .is_some_and(|re| re.is_match(file_name))
    {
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

pub(super) fn has_and_join_token(ident: &str) -> bool {
    ident
        .split(['_', '-'])
        .any(|tok| tok.eq_ignore_ascii_case("and"))
}

/// Scans comments, docstrings, docs, and test names for `Wave <N>` labels,
/// external PR/# references, and non-compliant test names.
pub fn scan_history_noise_and_test_names(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_history_scannable_file(rel) {
        return;
    }
    let ext = Path::new(rel)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    scan_history_noise_lines(rel, text, &ext, findings);
    scan_test_names(rel, text, &ext, findings);
}

fn scan_history_noise_lines(rel: &str, text: &str, ext: &str, findings: &mut Vec<Finding>) {
    let is_md = ext == "md";
    let is_slash_lang = matches!(
        ext,
        "rs" | "dart" | "kt" | "kts" | "h" | "hpp" | "c" | "cc" | "cpp"
    );
    let is_hash_lang = matches!(ext, "py" | "sh" | "ps1" | "yml" | "yaml" | "cmake");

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
        if let Some(re) = WAVE_LABEL_RE.as_ref()
            && let Some(m) = re.find(seg)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-wave-label",
                format!("Forbidden Wave history label `{}` found.", m.as_str()),
                "Describe the current behavior directly without `Wave <N>` labels.",
            ));
        }
        if let Some(re) = PR_REF_RE.as_ref()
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

fn extract_slash_comment_segment<'a>(
    line: &'a str,
    in_block_comment: &mut bool,
) -> Option<&'a str> {
    if *in_block_comment {
        if let Some(end) = line.find("*/") {
            *in_block_comment = false;
            return line.get(..end);
        }
        return Some(line);
    }
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut in_str: Option<u8> = None;
    while let Some(&b) = bytes.get(i) {
        if let Some(q) = in_str {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                in_str = None;
            }
            i += 1;
            continue;
        }
        if b == b'"' || b == b'\'' {
            in_str = Some(b);
            i += 1;
            continue;
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            return line.get(i + 2..);
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            let after = i + 2;
            if let Some(rel_end) = line.get(after..).and_then(|s| s.find("*/")) {
                return line.get(after..after + rel_end);
            }
            *in_block_comment = true;
            return line.get(after..);
        }
        i += 1;
    }
    None
}

fn extract_hash_comment_segment(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    if let Some(rest) = trimmed.strip_prefix('#') {
        return Some(rest);
    }
    let bytes = line.as_bytes();
    let mut in_str: Option<u8> = None;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if let Some(q) = in_str {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                in_str = None;
            }
            i += 1;
            continue;
        }
        if b == b'"' || b == b'\'' {
            in_str = Some(b);
        } else if b == b'#' {
            return line.get(i + 1..);
        }
        i += 1;
    }
    None
}
