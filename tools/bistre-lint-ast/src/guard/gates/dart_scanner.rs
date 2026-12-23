//! Balanced Dart parenthesis/string/comment scanner and Dart Record-Matcher detector.

use crate::guard::fs_util::{lazy_re, line_number_at};

lazy_re!(RE_DART_EXPECT_CALL, r"\bexpect\s*\(");
lazy_re!(RE_DART_EQUALS_WRAP, r"(?s)^equals\s*\((.*)\)$");
lazy_re!(
    RE_DART_MATCHER_TOK,
    r"\b(?:isTrue|isFalse|isNull|isNotNull|isEmpty|isNotEmpty|isZero|isNonZero|isPositive|isNegative|isNaN|isNotNaN|isList|isMap|isA\s*<|contains|hasLength|greaterThan|greaterThanOrEqualTo|lessThan|lessThanOrEqualTo|closeTo|startsWith|endsWith|equals|anyOf|allOf|isNot|matches|inInclusiveRange|inExclusiveRange|same|throwsA|predicate|everyElement|anyElement|unorderedEquals|findsOneWidget|findsNothing|findsWidgets|findsNWidgets|findsAtLeast)\b"
);

/// Finds 1-based line numbers of `expect((...), (...matcher...))` calls in Dart test source.
pub(crate) fn find_dart_record_matcher_lines(content: &str) -> Vec<usize> {
    let mut hits = Vec::new();
    let Some(re) = RE_DART_EXPECT_CALL.as_ref() else {
        return hits;
    };
    let bytes = content.as_bytes();
    for m in re.find_iter(content) {
        let Some(rel_open) = content.get(m.start()..).and_then(|s| s.find('(')) else {
            continue;
        };
        let open_paren = m.start() + rel_open;
        let close_end = match_dart_balanced_paren(bytes, open_paren);
        if close_end <= open_paren + 1 {
            continue;
        }
        let inner = content.get(open_paren + 1..close_end - 1).unwrap_or("");
        let args = split_dart_top_level_args(inner);
        let Some(raw_expected) = args.get(1).map(|s| s.trim()) else {
            continue;
        };
        let expected_arg = RE_DART_EQUALS_WRAP
            .as_ref()
            .and_then(|eq| eq.captures(raw_expected))
            .and_then(|c| c.get(1))
            .map_or(raw_expected, |g| g.as_str().trim());
        if expected_arg.starts_with('(')
            && expected_arg.ends_with(')')
            && expected_arg.len() >= 2
            && has_dart_top_level_comma(expected_arg.get(1..expected_arg.len() - 1).unwrap_or(""))
            && RE_DART_MATCHER_TOK
                .as_ref()
                .is_some_and(|tok| tok.is_match(expected_arg))
        {
            hits.push(line_number_at(content, m.start()));
        }
    }
    hits
}

pub(crate) fn match_dart_balanced_paren(bytes: &[u8], open_idx: usize) -> usize {
    let mut depth = 0usize;
    let mut i = open_idx;
    while i < bytes.len() {
        let skip = skip_dart_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        if bytes.get(i) == Some(&b'(') {
            depth += 1;
        } else if bytes.get(i) == Some(&b')') {
            depth = depth.saturating_sub(1);
            if depth == 0 {
                return i + 1;
            }
        }
        i += 1;
    }
    bytes.len()
}

fn has_dart_top_level_comma(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut depth = 0usize;
    let mut i = 0;
    while i < bytes.len() {
        let skip = skip_dart_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') if depth > 0 => depth -= 1,
            Some(b',') if depth == 0 => return true,
            _ => {}
        }
        i += 1;
    }
    false
}

fn split_dart_top_level_args(inner: &str) -> Vec<&str> {
    let bytes = inner.as_bytes();
    let mut args = Vec::new();
    let mut depth = 0usize;
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        let skip = skip_dart_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') if depth > 0 => depth -= 1,
            Some(b',') if depth == 0 => {
                args.push(inner.get(start..i).unwrap_or(""));
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    if start <= inner.len() {
        args.push(inner.get(start..).unwrap_or(""));
    }
    args
}

pub(crate) fn skip_dart_non_code(bytes: &[u8], i: usize) -> usize {
    let Some(&b) = bytes.get(i) else { return i };
    if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
        let mut j = i + 2;
        while bytes.get(j).is_some_and(|&c| c != b'\n') {
            j += 1;
        }
        return j;
    }
    if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
        let mut j = i + 2;
        while j + 1 < bytes.len() {
            if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
                return j + 2;
            }
            j += 1;
        }
        return bytes.len();
    }
    if b == b'\'' || b == b'"' {
        let triple = bytes.get(i + 1) == Some(&b) && bytes.get(i + 2) == Some(&b);
        let mut j = if triple { i + 3 } else { i + 1 };
        while j < bytes.len() {
            if bytes.get(j) == Some(&b'\\') {
                j += 2;
                continue;
            }
            if triple {
                if bytes.get(j) == Some(&b)
                    && bytes.get(j + 1) == Some(&b)
                    && bytes.get(j + 2) == Some(&b)
                {
                    return j + 3;
                }
            } else if bytes.get(j) == Some(&b) {
                return j + 1;
            }
            j += 1;
        }
        return bytes.len();
    }
    i
}

const DART_KEYWORDS: &[&str] = &[
    "abstract",
    "as",
    "assert",
    "async",
    "await",
    "base",
    "break",
    "case",
    "catch",
    "class",
    "const",
    "continue",
    "covariant",
    "default",
    "deferred",
    "do",
    "else",
    "enum",
    "export",
    "extends",
    "extension",
    "external",
    "factory",
    "false",
    "final",
    "finally",
    "for",
    "get",
    "hide",
    "if",
    "implements",
    "import",
    "in",
    "interface",
    "is",
    "late",
    "library",
    "mixin",
    "new",
    "null",
    "on",
    "operator",
    "part",
    "required",
    "rethrow",
    "return",
    "sealed",
    "set",
    "show",
    "static",
    "super",
    "switch",
    "sync",
    "this",
    "throw",
    "true",
    "try",
    "typedef",
    "var",
    "void",
    "when",
    "while",
    "with",
    "yield",
];

/// Extracted Dart type or function/method declaration `(line, kind, name)`.
pub(crate) fn extract_dart_decls(text: &str) -> Vec<(usize, &'static str, &str)> {
    let mut decls = Vec::new();
    let bytes = text.as_bytes();
    let mut brace_depth = 0usize;
    let mut paren_depth = 0usize;
    let mut i = 0usize;
    let mut prev_word: Option<&str> = None;

    while i < bytes.len() {
        let skip = skip_dart_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        let Some(&b) = bytes.get(i) else { break };
        match b {
            b'{' => {
                brace_depth += 1;
                prev_word = None;
                i += 1;
            }
            b'}' => {
                brace_depth = brace_depth.saturating_sub(1);
                prev_word = None;
                i += 1;
            }
            b'(' => {
                paren_depth += 1;
                prev_word = None;
                i += 1;
            }
            b')' => {
                paren_depth = paren_depth.saturating_sub(1);
                prev_word = None;
                i += 1;
            }
            b';' | b',' => {
                prev_word = None;
                i += 1;
            }
            c if is_dart_ident_start(c) => {
                let start = i;
                i += 1;
                while bytes.get(i).is_some_and(|&ch| is_dart_ident_continue(ch)) {
                    i += 1;
                }
                let word = text.get(start..i).unwrap_or("");
                if paren_depth == 0
                    && brace_depth <= 1
                    && let Some(kind) = classify_dart_decl(text, i, word, prev_word, brace_depth)
                {
                    decls.push((line_number_at(text, start), kind, word));
                }
                prev_word = Some(word);
            }
            _ => {
                i += 1;
            }
        }
    }
    decls
}

fn classify_dart_decl(
    text: &str,
    end: usize,
    word: &str,
    prev_word: Option<&str>,
    brace_depth: usize,
) -> Option<&'static str> {
    if matches!(
        prev_word,
        Some("class" | "enum" | "mixin" | "typedef" | "extension")
    ) {
        if (word == "type" && prev_word == Some("extension")) || DART_KEYWORDS.contains(&word) {
            return None;
        }
        return Some("type");
    }
    if prev_word == Some("type") && !DART_KEYWORDS.contains(&word) && brace_depth == 0 {
        return Some("type");
    }
    if DART_KEYWORDS.contains(&word) {
        return None;
    }
    is_dart_fn_decl_tail(text.as_bytes(), end).then_some("fn")
}

fn is_dart_fn_decl_tail(bytes: &[u8], mut i: usize) -> bool {
    i = skip_ws(bytes, i);
    if bytes.get(i) == Some(&b'<') {
        i = skip_balanced_angles(bytes, i);
        i = skip_ws(bytes, i);
    }
    if bytes.get(i) != Some(&b'(') {
        return false;
    }
    let after_paren = match_dart_balanced_paren(bytes, i);
    let next = skip_ws(bytes, after_paren);
    match bytes.get(next) {
        Some(b'{') => true,
        Some(b'=') => bytes.get(next + 1) == Some(&b'>'),
        Some(b'a') => bytes.get(next..next + 5) == Some(b"async"),
        Some(b's') => bytes.get(next..next + 4) == Some(b"sync"),
        _ => false,
    }
}

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
        i += 1;
    }
    i
}

fn skip_balanced_angles(bytes: &[u8], open_idx: usize) -> usize {
    let mut depth = 0usize;
    let mut i = open_idx;
    while i < bytes.len() {
        match bytes.get(i) {
            Some(b'<') => depth += 1,
            Some(b'>') => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return i + 1;
                }
            }
            Some(b';' | b'{' | b'}') => return i,
            _ => {}
        }
        i += 1;
    }
    i
}

const fn is_dart_ident_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

const fn is_dart_ident_continue(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}
