//! Executable SLOC counter, barrel/entrypoint detector, and static test assertion counter.
//!
//! Rust port of `sloc_and_splinter_gates.dart`.

use std::collections::BTreeSet;

use crate::guard::fs_util::{has_ext_ci, lazy_re};
use crate::guard::source_scanner::{
    extract_rust_test_blocks, find_next_rust_top_level_char, is_ident_byte, match_balanced_rust,
};

lazy_re!(RE_DART_DIRECTIVE, r"^(?:import|export|part|library)\s+");
lazy_re!(RE_RUST_USE, r"^(?:pub(?:\s*\([^)]*\))?\s+)?use\s+");
lazy_re!(RE_RUST_DOC_ATTR, r"^#!?\[\s*doc\s*=");
lazy_re!(
    RE_RUST_MOD_DECL,
    r"^(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+[A-Za-z_][A-Za-z0-9_]*\s*;$"
);
lazy_re!(
    RE_RUST_BARREL_LINE,
    r"^(?:pub(?:\([^)]*\))?\s+)?(?:mod|use|extern)\b"
);
lazy_re!(RE_DART_BARREL_LINE, r"^(?:export|part|import)\b");
lazy_re!(
    RE_RUST_ASSERT,
    r"\b(?:prop_)?assert(?:_eq|_ne|_matches)?\s*!"
);
lazy_re!(
    RE_DART_ASSERT,
    r"\b(?:expect|expectLater|verify|expectMatchesGoldenFile)\s*\("
);
lazy_re!(
    RE_RUST_FN_DECL,
    r"(?m)^[ \t]*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\b"
);
lazy_re!(
    RE_DART_FN_DECL,
    r"(?m)^[ \t]*(?:(?:Future<[^>]+>|void|bool|int|double|String|dynamic|[A-Z][A-Za-z0-9_<>,? ]*)\s+)?([a-zA-Z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*(?:async\s*)?\{"
);

const FLAG_RUST: u8 = 1 << 0;
const FLAG_CRATE_ROOT_BARREL: u8 = 1 << 1;
const FLAG_IN_DART_DIRECTIVE: u8 = 1 << 3;
const FLAG_IN_RUST_USE: u8 = 1 << 4;

pub(crate) fn is_test_source_path(rel: &str) -> bool {
    if rel.strip_suffix("_test.dart").is_some() {
        return true;
    }
    if has_ext_ci(rel, "dart")
        && (rel.starts_with("apps/bistre_app/test/")
            || (rel.starts_with("tools/") && rel.contains("/test/")))
    {
        return true;
    }
    has_ext_ci(rel, "rs")
        && (rel.contains("/tests/")
            || rel.strip_suffix("_tests.rs").is_some()
            || rel.strip_suffix("/tests.rs").is_some())
}

pub(crate) fn is_rust_crate_root_barrel_path(rel: &str) -> bool {
    rel.starts_with("crates/") && rel.strip_suffix("/src/lib.rs").is_some()
}

struct SlocState {
    flags: u8,
    rust_use_brace_depth: usize,
}

impl SlocState {
    fn has(&self, mask: u8) -> bool {
        (self.flags & mask) != 0
    }

    fn set(&mut self, mask: u8, value: bool) {
        if value {
            self.flags |= mask;
        } else {
            self.flags &= !mask;
        }
    }

    fn is_skipped_directive(&mut self, line: &str) -> bool {
        if !self.has(FLAG_RUST) {
            if self.has(FLAG_IN_DART_DIRECTIVE) {
                if line.contains(';') {
                    self.set(FLAG_IN_DART_DIRECTIVE, false);
                }
                return true;
            }
            if RE_DART_DIRECTIVE
                .as_ref()
                .is_some_and(|re| re.is_match(line))
            {
                if !line.contains(';') {
                    self.set(FLAG_IN_DART_DIRECTIVE, true);
                }
                return true;
            }
            return false;
        }
        if RE_RUST_DOC_ATTR
            .as_ref()
            .is_some_and(|re| re.is_match(line))
        {
            return true;
        }
        if self.has(FLAG_IN_RUST_USE) {
            self.rust_use_brace_depth = advance_brace_depth(self.rust_use_brace_depth, line);
            if self.rust_use_brace_depth == 0 && line.contains(';') {
                self.set(FLAG_IN_RUST_USE, false);
            }
            return true;
        }
        if RE_RUST_USE.as_ref().is_some_and(|re| re.is_match(line)) {
            self.rust_use_brace_depth = advance_brace_depth(0, line);
            if !(self.rust_use_brace_depth == 0 && line.contains(';')) {
                self.set(FLAG_IN_RUST_USE, true);
            }
            return true;
        }
        self.has(FLAG_CRATE_ROOT_BARREL)
            && RE_RUST_MOD_DECL
                .as_ref()
                .is_some_and(|re| re.is_match(line))
    }
}

/// Strips comments (and optionally string/char literal bodies) while preserving newlines.
pub(crate) fn strip_source_comments(content: &str, is_rust: bool, blank_strings: bool) -> String {
    let bytes = content.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            i += 2;
            while bytes.get(i).is_some_and(|&c| c != b'\n') {
                i += 1;
            }
            continue;
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            let end = if is_rust {
                crate::guard::source_scanner::skip_rust_non_code(bytes, i)
            } else {
                skip_dart_block_comment(bytes, i + 2)
            };
            push_newlines_only(&mut out, bytes.get(i..end).unwrap_or(&[]));
            i = end;
            continue;
        }
        let lit_end = if is_rust {
            crate::guard::source_scanner::skip_rust_non_code(bytes, i)
        } else {
            skip_dart_string_literal(bytes, i)
        };
        if lit_end > i {
            let slice = bytes.get(i..lit_end).unwrap_or(&[]);
            if blank_strings {
                push_blanked_preserving_newlines(&mut out, slice);
            } else {
                out.extend_from_slice(slice);
            }
            i = lit_end;
            continue;
        }
        out.push(b);
        i += 1;
    }
    match String::from_utf8(out) {
        Ok(s) => s,
        Err(_) => content.to_owned(),
    }
}

fn skip_dart_block_comment(bytes: &[u8], mut j: usize) -> usize {
    while j + 1 < bytes.len() {
        if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
            return j + 2;
        }
        j += 1;
    }
    bytes.len()
}

fn skip_dart_string_literal(bytes: &[u8], i: usize) -> usize {
    let Some(&b) = bytes.get(i) else { return i };
    let (raw, q_idx) = if b == b'r'
        && matches!(bytes.get(i + 1), Some(b'\'' | b'"'))
        && !(i > 0 && bytes.get(i - 1).is_some_and(|&c| is_ident_byte(c)))
    {
        (true, i + 1)
    } else if matches!(b, b'\'' | b'"') {
        (false, i)
    } else {
        return i;
    };
    let Some(&quote) = bytes.get(q_idx) else {
        return i;
    };
    let triple = bytes.get(q_idx + 1) == Some(&quote) && bytes.get(q_idx + 2) == Some(&quote);
    let mut j = if triple { q_idx + 3 } else { q_idx + 1 };
    while j < bytes.len() {
        if !raw && bytes.get(j) == Some(&b'\\') {
            j += 2;
            continue;
        }
        if triple {
            if bytes.get(j) == Some(&quote)
                && bytes.get(j + 1) == Some(&quote)
                && bytes.get(j + 2) == Some(&quote)
            {
                return j + 3;
            }
        } else if bytes.get(j) == Some(&quote) {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

fn push_newlines_only(out: &mut Vec<u8>, slice: &[u8]) {
    for &b in slice {
        if b == b'\n' {
            out.push(b'\n');
        }
    }
}

fn push_blanked_preserving_newlines(out: &mut Vec<u8>, slice: &[u8]) {
    for &b in slice {
        out.push(if b == b'\n' { b'\n' } else { b' ' });
    }
}

/// Counts executable SLOC excluding blank lines, comments, doc attributes, Dart directives,
/// Rust use directives, and crate-root `mod <ident>;` declarations.
pub(crate) fn count_executable_sloc(
    content: &str,
    is_rust: bool,
    is_crate_root_barrel: bool,
) -> usize {
    let mut flags = 0_u8;
    if is_rust {
        flags |= FLAG_RUST;
    }
    if is_crate_root_barrel {
        flags |= FLAG_CRATE_ROOT_BARREL;
    }
    let mut state = SlocState {
        flags,
        rust_use_brace_depth: 0,
    };
    let stripped = strip_source_comments(content, is_rust, false);
    let mut sloc = 0;
    for raw_line in stripped.split('\n') {
        let line = raw_line.trim();
        if !line.is_empty() && !state.is_skipped_directive(line) {
            sloc += 1;
        }
    }
    sloc
}

fn advance_brace_depth(mut depth: usize, text: &str) -> usize {
    for b in text.bytes() {
        if b == b'{' {
            depth = depth.saturating_add(1);
        } else if b == b'}' && depth > 0 {
            depth -= 1;
        }
    }
    depth
}

/// Returns true for legitimate thin barrel/re-export entrypoints exempt from splinter checks.
pub(crate) fn is_barrel_or_entrypoint_file(rel: &str, content: &str) -> bool {
    let base = rel.rsplit('/').next().unwrap_or(rel);
    if has_ext_ci(rel, "rs") {
        if base == "mod.rs" || rel.contains("/src/bin/") {
            return true;
        }
        if base == "lib.rs" {
            let has_non_barrel = content.split('\n').any(|raw| {
                let s = raw.trim();
                if s.is_empty() || s.starts_with("//") || s.starts_with('#') {
                    return false;
                }
                !RE_RUST_BARREL_LINE
                    .as_ref()
                    .is_some_and(|re| re.is_match(s))
            });
            return !has_non_barrel;
        }
        return false;
    }
    if rel == "tools/bistre_lints/lib/main.dart"
        || (rel.starts_with("tools/") && rel.contains("/bin/"))
    {
        return true;
    }
    !content.split('\n').any(|raw| {
        let s = raw.trim();
        if s.is_empty() || s.starts_with("//") || s.starts_with("library") {
            return false;
        }
        !RE_DART_BARREL_LINE
            .as_ref()
            .is_some_and(|re| re.is_match(s))
    })
}

/// Counts static test assertion calls (`expect*`, `verify`, `assert*!`, `prop_assert*!`),
/// ignoring commented-out code and string literals.
pub(crate) fn count_assertions_in_test_source(content: &str, is_rust: bool) -> usize {
    let code = strip_source_comments(content, is_rust, true);
    let re = if is_rust {
        RE_RUST_ASSERT.as_ref()
    } else {
        RE_DART_ASSERT.as_ref()
    };
    re.map_or(0, |r| r.find_iter(&code).count())
}

pub(crate) fn collect_rust_assertion_helper_names(content: &str) -> BTreeSet<String> {
    let test_names: BTreeSet<String> = extract_rust_test_blocks(content)
        .into_iter()
        .map(|b| b.name)
        .collect();
    let mut helpers = BTreeSet::new();
    let bytes = content.as_bytes();
    let Some(re) = RE_RUST_FN_DECL.as_ref() else {
        return helpers;
    };
    for caps in re.captures_iter(content) {
        let (Some(name_m), Some(full_m)) = (caps.get(1), caps.get(0)) else {
            continue;
        };
        let name = name_m.as_str();
        if name == "main" || test_names.contains(name) {
            continue;
        }
        let Some(open_brace) = find_next_rust_top_level_char(bytes, full_m.end(), b'{', Some(b';'))
        else {
            continue;
        };
        let close_end = match_balanced_rust(bytes, open_brace, b'{', b'}');
        let body = content.get(open_brace..close_end).unwrap_or("");
        if count_assertions_in_test_source(body, true) > 0 {
            helpers.insert(name.to_owned());
        }
    }
    helpers
}

pub(crate) fn collect_dart_assertion_helper_names(content: &str) -> BTreeSet<String> {
    const SKIP: &[&str] = &[
        "main",
        "if",
        "for",
        "while",
        "switch",
        "catch",
        "test",
        "testWidgets",
        "group",
        "setUp",
        "tearDown",
    ];
    let mut helpers = BTreeSet::new();
    let bytes = content.as_bytes();
    let Some(re) = RE_DART_FN_DECL.as_ref() else {
        return helpers;
    };
    for caps in re.captures_iter(content) {
        let (Some(name_m), Some(full_m)) = (caps.get(1), caps.get(0)) else {
            continue;
        };
        let name = name_m.as_str();
        if SKIP.contains(&name) || full_m.end() == 0 {
            continue;
        }
        let open_brace = full_m.end() - 1;
        let close_end = match_balanced_rust(bytes, open_brace, b'{', b'}');
        let body = content.get(open_brace..close_end).unwrap_or("");
        if count_assertions_in_test_source(body, false) > 0 {
            helpers.insert(name.to_owned());
        }
    }
    helpers
}

pub(crate) fn count_assertion_helper_calls(
    body: &str,
    helpers: &BTreeSet<String>,
    is_rust: bool,
) -> usize {
    if helpers.is_empty() {
        return 0;
    }
    let code = strip_source_comments(body, is_rust, true);
    let bytes = code.as_bytes();
    let mut count = 0;
    let mut i = 0;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if is_ident_byte(b) {
            let start = i;
            while bytes.get(i).is_some_and(|&c| is_ident_byte(c)) {
                i += 1;
            }
            if let Some(ident) = code.get(start..i)
                && helpers.contains(ident)
            {
                let mut j = i;
                while bytes.get(j).is_some_and(u8::is_ascii_whitespace) {
                    j += 1;
                }
                if bytes.get(j) == Some(&b'(') {
                    count += 1;
                }
            }
        } else {
            i += 1;
        }
    }
    count
}
