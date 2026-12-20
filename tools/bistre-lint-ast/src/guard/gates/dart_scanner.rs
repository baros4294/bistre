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

fn skip_dart_non_code(bytes: &[u8], i: usize) -> usize {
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
