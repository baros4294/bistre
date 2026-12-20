//! Executable SLOC counter, barrel/entrypoint detector, and static test assertion counter.
//!
//! Rust port of `sloc_and_splinter_gates.dart`.

use std::collections::BTreeSet;

use crate::guard::fs_util::{has_ext_ci, lazy_re};
use crate::guard::source_scanner::{
    extract_rust_test_blocks, find_next_rust_top_level_char, is_ident_byte, match_balanced_rust,
};

lazy_re!(RE_DART_DIRECTIVE, r"^(?:import|export)\s+");
lazy_re!(RE_RUST_USE, r"^(?:pub(?:\s*\([^)]*\))?\s+)?use\s+");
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
const FLAG_IN_BLOCK_COMMENT: u8 = 1 << 2;
const FLAG_IN_DART_DIRECTIVE: u8 = 1 << 3;
const FLAG_IN_RUST_USE: u8 = 1 << 4;

pub(crate) fn is_test_source_path(rel: &str) -> bool {
    if rel.strip_suffix("_test.dart").is_some() {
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

    fn strip_block_comments<'a>(&mut self, raw: &'a str) -> &'a str {
        let mut line = raw.trim();
        if line.is_empty() {
            return "";
        }
        if self.has(FLAG_IN_BLOCK_COMMENT) {
            let Some(end_idx) = line.find("*/") else {
                return "";
            };
            self.set(FLAG_IN_BLOCK_COMMENT, false);
            line = line.get(end_idx + 2..).unwrap_or("").trim();
        }
        while line.starts_with("/*") {
            let rest = line.get(2..).unwrap_or("");
            let Some(rel_end) = rest.find("*/") else {
                self.set(FLAG_IN_BLOCK_COMMENT, true);
                return "";
            };
            line = rest.get(rel_end + 2..).unwrap_or("").trim();
        }
        if line.starts_with("//") { "" } else { line }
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
        let code_part = match line.find("//") {
            Some(idx) => line.get(..idx).unwrap_or(line).trim(),
            None => line,
        };
        if self.has(FLAG_IN_RUST_USE) {
            self.rust_use_brace_depth = advance_brace_depth(self.rust_use_brace_depth, code_part);
            if self.rust_use_brace_depth == 0 && code_part.contains(';') {
                self.set(FLAG_IN_RUST_USE, false);
            }
            return true;
        }
        if RE_RUST_USE
            .as_ref()
            .is_some_and(|re| re.is_match(code_part))
        {
            self.rust_use_brace_depth = advance_brace_depth(0, code_part);
            if !(self.rust_use_brace_depth == 0 && code_part.contains(';')) {
                self.set(FLAG_IN_RUST_USE, true);
            }
            return true;
        }
        self.has(FLAG_CRATE_ROOT_BARREL)
            && RE_RUST_MOD_DECL
                .as_ref()
                .is_some_and(|re| re.is_match(code_part))
    }
}

/// Counts executable SLOC excluding blank lines, comments, Dart import/export,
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
    let mut sloc = 0;
    for raw_line in content.split('\n') {
        let line = state.strip_block_comments(raw_line);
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

/// Counts static test assertion calls (`expect*`, `verify`, `assert*!`, `prop_assert*!`).
pub(crate) fn count_assertions_in_test_source(content: &str, is_rust: bool) -> usize {
    let re = if is_rust {
        RE_RUST_ASSERT.as_ref()
    } else {
        RE_DART_ASSERT.as_ref()
    };
    re.map_or(0, |r| r.find_iter(content).count())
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

pub(crate) fn count_assertion_helper_calls(body: &str, helpers: &BTreeSet<String>) -> usize {
    if helpers.is_empty() {
        return 0;
    }
    let bytes = body.as_bytes();
    let mut count = 0;
    let mut i = 0;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if is_ident_byte(b) {
            let start = i;
            while bytes.get(i).is_some_and(|&c| is_ident_byte(c)) {
                i += 1;
            }
            if let Some(ident) = body.get(start..i)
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
