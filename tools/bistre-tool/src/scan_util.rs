//! Shared scanning, regex, YAML scalar, and comment-extraction helpers for `bistre-tool`.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

/// Static compiled regex stored fail-closed so invalid patterns never vanish silently.
pub(crate) type StaticRegex = LazyLock<Result<Regex, regex_lite::Error>>;

/// Resolves a `StaticRegex` for finding-emitting guards, emitting an `internal-regex`
/// error finding if pattern compilation failed.
pub(crate) fn resolve_re<'a>(
    re: &'a StaticRegex,
    name: &str,
    findings: &mut Vec<Finding>,
) -> Option<&'a Regex> {
    match re.as_ref() {
        Ok(compiled) => Some(compiled),
        Err(err) => {
            findings.push(Finding::error(
                "tools/bistre-tool",
                1,
                "internal-regex",
                format!("Static regex `{name}` failed to compile: {err}"),
                "Fix the invalid static regex pattern in `tools/bistre-tool`.",
            ));
            None
        }
    }
}

/// Resolves a `StaticRegex` for `Result`-returning operations.
pub(crate) fn require_re<'a>(re: &'a StaticRegex, name: &str) -> Result<&'a Regex, String> {
    re.as_ref()
        .map_err(|err| format!("static regex `{name}` failed to compile: {err}"))
}

/// Returns the 1-based line number of `byte_offset` in `text`.
#[must_use]
pub(crate) fn line_number_at(text: &str, byte_offset: usize) -> usize {
    text.get(..byte_offset).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    })
}

/// Returns true when `haystack` contains `ident` at ASCII identifier boundaries.
#[must_use]
pub(crate) fn contains_ident(haystack: &str, ident: &str) -> bool {
    let bytes = haystack.as_bytes();
    let needle = ident.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return false;
    }
    let mut start = 0;
    while let Some(pos) = haystack.get(start..).and_then(|s| s.find(ident)) {
        let abs = start + pos;
        let before_ok = abs == 0
            || bytes
                .get(abs - 1)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        let after_idx = abs + needle.len();
        let after_ok = after_idx >= bytes.len()
            || bytes
                .get(after_idx)
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        if before_ok && after_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

/// Unquotes a single-line YAML scalar and strips any trailing unquoted `#` comment.
#[must_use]
pub(crate) fn clean_yaml_scalar(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(inner) = trimmed.strip_prefix('\'')
        && let Some((val, _)) = inner.split_once('\'')
    {
        return val.trim().to_owned();
    }
    if let Some(inner) = trimmed.strip_prefix('"')
        && let Some((val, _)) = inner.split_once('"')
    {
        return val.trim().to_owned();
    }
    trimmed.split('#').next().unwrap_or("").trim().to_owned()
}

/// Strips a trailing `# ...` comment outside single- or double-quoted strings.
#[must_use]
pub(crate) fn strip_unquoted_hash(line: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    let bytes = line.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        match b {
            b'\'' if !in_double => in_single = !in_single,
            b'"' if !in_single => in_double = !in_double,
            b'#' if !in_single
                && !in_double
                && (i == 0 || bytes.get(i - 1).is_some_and(u8::is_ascii_whitespace)) =>
            {
                return line.get(..i).unwrap_or(line);
            }
            _ => {}
        }
    }
    line
}

/// Returns the comment slice on a C/Rust/Dart/Kotlin line while updating `in_block_comment`.
pub(crate) fn extract_slash_comment_segment<'a>(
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

/// Returns the `# ...` comment slice on a shell/Python/YAML/CMake line outside quotes.
#[must_use]
pub(crate) fn extract_hash_comment_segment(line: &str) -> Option<&str> {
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

/// Returns true for production Rust crate source files under `crates/*/src/` (excluding tests).
#[must_use]
pub(crate) fn is_prod_rust_crate_file(rel: &str) -> bool {
    rel.starts_with("crates/")
        && rel.contains("/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs")
        && !rel.ends_with("/tests.rs")
}

/// Returns true for non-generated production Dart files under `apps/bistre_app/lib/`.
#[must_use]
pub(crate) fn is_prod_dart_file(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/lib/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
        && !rel.ends_with(".g.dart")
}
