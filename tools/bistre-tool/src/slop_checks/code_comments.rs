//! Code-comment, compatibility-shim, and buzzword anti-slop scanners.

use std::sync::LazyLock;

use regex_lite::Regex;

use super::{buzzwords, compile_re};
use crate::Finding;

static LLM_NARRATION_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)^(?:",
        "here\\s+we\\s+|",
        "now\\s+we\\s+|",
        "step\\s+\\d+:|",
        "in\\s+a\\s+real\\s+implementation|",
        "placeholder\\s+for\\b|",
        "for\\s+now,\\s+we\\b|",
        "feel\\s+free\\s+to\\b|",
        "helper\\s+function\\s+to\\b",
        ")"
    ))
});

static DEAD_COMPAT_COMMENT_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
        "(?i)\\b(?:",
        "backwards?[\\s-]+compat(?:ible|ibility)?|",
        "legacy\\s+alias|",
        "kept\\s+for\\s+compatibility",
        ")\\b"
    ))
});

fn extract_line_comment(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    if let Some(rest) = trimmed.strip_prefix("///") {
        return Some(rest.trim());
    }
    if let Some(rest) = trimmed.strip_prefix("//!") {
        return Some(rest.trim());
    }
    if let Some(rest) = trimmed.strip_prefix("//") {
        return Some(rest.trim());
    }
    None
}

pub(super) fn scan_code_comment_and_compat_slop(
    rel: &str,
    text: &str,
    prod_rust: bool,
    findings: &mut Vec<Finding>,
) {
    let scan_text = if prod_rust {
        crate::checks::strip_inline_cfg_test(text)
    } else {
        text
    };
    for (idx, line) in scan_text.lines().enumerate() {
        let trimmed = line.trim();
        let line_no = idx + 1;

        if (prod_rust && trimmed.starts_with("#[deprecated"))
            || (!prod_rust
                && (trimmed.starts_with("@Deprecated") || trimmed.starts_with("@deprecated")))
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-dead-compat-shim",
                "Deprecated compatibility shim found in sole-user fresh-install repository.",
                "Delete dead aliases and update callers directly instead of keeping deprecated shims (see `SOUL.md`).",
            ));
        }

        if let Some(comment) = extract_line_comment(line) {
            if let Some(re) = LLM_NARRATION_RE.as_ref()
                && re.is_match(comment)
            {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-llm-narration-comment",
                    format!("LLM narration comment detected: `// {comment}`."),
                    "Delete narration filler or explain the non-obvious invariant/why directly.",
                ));
            }
            if let Some(re) = DEAD_COMPAT_COMMENT_RE.as_ref()
                && let Some(m) = re.find(comment)
            {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "no-dead-compat-shim",
                    format!(
                        "Backward-compatibility shim phrasing `{}` found in sole-user fresh-install codebase.",
                        m.as_str()
                    ),
                    "Delete legacy compatibility shims or describe the canonical wire/data format directly (see `SOUL.md`).",
                ));
            }
        }
    }
}

fn find_quoted_end(bytes: &[u8], start: usize, quote: u8) -> usize {
    let mut i = start;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i = (i + 2).min(bytes.len());
            continue;
        }
        if b == quote {
            return i;
        }
        i += 1;
    }
    bytes.len()
}

fn find_line_buzzword<'a>(
    line: &'a str,
    is_rust: bool,
    scan_strings: bool,
    in_block_comment: &mut bool,
    re: &Regex,
) -> Option<&'a str> {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if *in_block_comment {
            let start = i;
            let end =
                line.get(start..)
                    .and_then(|rest| rest.find("*/"))
                    .map_or(bytes.len(), |off| {
                        *in_block_comment = false;
                        start + off
                    });
            if let Some(m) = line.get(start..end).and_then(|s| re.find(s)) {
                return Some(m.as_str());
            }
            i = if *in_block_comment {
                bytes.len()
            } else {
                end + 2
            };
            continue;
        }
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            return line
                .get(i + 2..)
                .and_then(|s| re.find(s))
                .map(|m| m.as_str());
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            *in_block_comment = true;
            i += 2;
            continue;
        }
        if is_rust && b == b'\'' {
            if bytes.get(i + 1) == Some(&b'\\') && bytes.get(i + 3) == Some(&b'\'') {
                i += 4;
                continue;
            }
            if bytes.get(i + 2) == Some(&b'\'') {
                i += 3;
                continue;
            }
        }
        if b == b'"' || (!is_rust && b == b'\'') {
            let str_start = i + 1;
            let str_end = find_quoted_end(bytes, str_start, b);
            if scan_strings && let Some(m) = line.get(str_start..str_end).and_then(|s| re.find(s)) {
                return Some(m.as_str());
            }
            i = (str_end + 1).min(bytes.len());
            continue;
        }
        i += 1;
    }
    None
}

fn find_hash_comment_buzzword<'a>(line: &'a str, re: &Regex) -> Option<&'a str> {
    let bytes = line.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'#' {
            return line
                .get(i + 1..)
                .and_then(|s| re.find(s))
                .map(|m| m.as_str());
        }
        if b == b'"' || b == b'\'' {
            let str_end = find_quoted_end(bytes, i + 1, b);
            i = (str_end + 1).min(bytes.len());
            continue;
        }
        i += 1;
    }
    None
}

pub(super) fn scan_code_buzzwords(
    rel: &str,
    text: &str,
    is_rust: bool,
    scan_strings: bool,
    findings: &mut Vec<Finding>,
) {
    if rel == buzzwords::BUZZWORDS_SOURCE_REL {
        return;
    }
    let Some(re) = buzzwords::code_buzzword_re() else {
        return;
    };
    let scan_text = if is_rust {
        crate::checks::strip_inline_cfg_test(text)
    } else {
        text
    };
    let mut in_block_comment = false;
    for (idx, line) in scan_text.lines().enumerate() {
        if let Some(matched) =
            find_line_buzzword(line, is_rust, scan_strings, &mut in_block_comment, re)
        {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-buzzword-comment",
                format!(
                    "Forbidden technical-writing buzzword `{matched}` in code comment or UI string."
                ),
                "Replace buzzwords with plain, concrete technical descriptions (see `SOUL.md`).",
            ));
        }
    }
}

pub(super) fn scan_script_buzzwords(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(re) = buzzwords::code_buzzword_re() else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        if let Some(matched) = find_hash_comment_buzzword(line, re) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-buzzword-comment",
                format!("Forbidden technical-writing buzzword `{matched}` in script comment."),
                "Replace buzzwords with plain, concrete technical descriptions (see `SOUL.md`).",
            ));
        }
    }
}
