//! Shared scanning, regex, binary-read, YAML scalar, and comment-extraction helpers for `bistre-tool`.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

/// Static compiled regex stored fail-closed so invalid patterns never vanish silently.
pub(crate) type StaticRegex = LazyLock<Result<Regex, regex_lite::Error>>;

/// File extensions skipped by text readers and scanners.
pub(crate) const BINARY_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".zip", ".apk", ".so", ".dll", ".exe", ".bin", ".pdf", ".wav", ".mp3", ".mp4", ".ogg", ".flac",
    ".vec", ".gz", ".jar", ".class",
];

/// Returns true when `rel` has a known binary file extension.
#[must_use]
pub(crate) fn is_binary_ext(rel: &str) -> bool {
    let lower = rel.to_ascii_lowercase();
    BINARY_EXTS.iter().any(|ext| lower.ends_with(ext))
}

#[must_use]
pub(crate) fn read_u16_le(bytes: &[u8], off: usize) -> Option<u16> {
    let slice = bytes.get(off..off.checked_add(2)?)?;
    match <[u8; 2]>::try_from(slice) {
        Ok(arr) => Some(u16::from_le_bytes(arr)),
        Err(_) => None,
    }
}

#[must_use]
pub(crate) fn read_u32_le(bytes: &[u8], off: usize) -> Option<u32> {
    let slice = bytes.get(off..off.checked_add(4)?)?;
    match <[u8; 4]>::try_from(slice) {
        Ok(arr) => Some(u32::from_le_bytes(arr)),
        Err(_) => None,
    }
}

#[must_use]
pub(crate) fn read_u64_le(bytes: &[u8], off: usize) -> Option<u64> {
    let slice = bytes.get(off..off.checked_add(8)?)?;
    match <[u8; 8]>::try_from(slice) {
        Ok(arr) => Some(u64::from_le_bytes(arr)),
        Err(_) => None,
    }
}

/// Converts a delimited identifier (e.g. `snake_case` or `dot.key-name`) to `lowerCamelCase`.
#[must_use]
pub(crate) fn to_lower_camel(raw: &str, seps: &[char]) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut first = true;
    for part in raw.split(seps).filter(|p| !p.is_empty()) {
        if first {
            out.push_str(&part.to_ascii_lowercase());
            first = false;
        } else {
            let mut chars = part.chars();
            if let Some(c) = chars.next() {
                out.push(c.to_ascii_uppercase());
                out.push_str(&chars.as_str().to_ascii_lowercase());
            }
        }
    }
    out
}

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
    text.get(..byte_offset)
        .map_or(1, |prefix| count_newlines(prefix.as_bytes()) + 1)
}

/// Counts ASCII `'\n'` bytes in `bytes`.
#[must_use]
pub(crate) fn count_newlines(bytes: &[u8]) -> usize {
    bytes
        .iter()
        .fold(0, |acc, &b| acc + usize::from(b == b'\n'))
}

/// Appends formatted output directly to `out` without an intermediate `String` allocation.
/// `String`'s `fmt::Write` implementation is infallible.
pub(crate) fn push_fmt(out: &mut String, args: std::fmt::Arguments<'_>) {
    if std::fmt::Write::write_fmt(out, args).is_err() {
        // String::write_fmt is infallible.
    }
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

/// Skips a `//` line comment or `/* ... */` block comment starting at `i`.
/// Returns the index after the comment, or `i` if no comment starts at `i`.
#[must_use]
pub(crate) fn skip_c_comment(bytes: &[u8], i: usize) -> usize {
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'/') {
        let mut j = i + 2;
        while bytes.get(j).is_some_and(|&b| b != b'\n') {
            j += 1;
        }
        return j;
    }
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'*') {
        let mut j = i + 2;
        while j + 1 < bytes.len() {
            if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
                return j + 2;
            }
            j += 1;
        }
        return bytes.len();
    }
    i
}

/// Skips a single-, double-, or triple-quoted Dart string (optionally raw `r'...'`/`r"..."`)
/// starting at `i`. Returns the index after the string, or `i` if no string starts at `i`.
#[must_use]
pub(crate) fn skip_dart_string(bytes: &[u8], i: usize, allow_raw: bool) -> usize {
    let (raw, q_pos) = if allow_raw
        && bytes.get(i) == Some(&b'r')
        && matches!(bytes.get(i + 1), Some(b'\'' | b'"'))
    {
        (true, i + 1)
    } else if matches!(bytes.get(i), Some(b'\'' | b'"')) {
        (false, i)
    } else {
        return i;
    };
    let Some(&quote) = bytes.get(q_pos) else {
        return i;
    };
    let triple = bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote);
    let mut j = if triple { q_pos + 3 } else { q_pos + 1 };
    while let Some(&b) = bytes.get(j) {
        if !raw && b == b'\\' {
            j += 2;
            continue;
        }
        if triple {
            if b == quote && bytes.get(j + 1) == Some(&quote) && bytes.get(j + 2) == Some(&quote) {
                return j + 3;
            }
        } else if b == quote {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

/// Strips `//...` line comments from every line while preserving line count.
#[must_use]
pub(crate) fn strip_slash_line_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.lines() {
        let code = line.split("//").next().unwrap_or("");
        out.push_str(code);
        out.push('\n');
    }
    out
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
