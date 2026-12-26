//! Bounded linear/polynomial-time glob matcher replacing `globset`.
//!
//! Supports `*`, `?`, `**`, character classes `[...]` (with `!`/`^` negation and ranges),
//! backslash escapes, and brace alternation `{a,b}` with strict caps so untrusted patterns
//! from `.gitignore` files or model tool calls cannot trigger exponential backtracking.

use std::fmt;

/// Maximum raw glob pattern length accepted (bytes).
pub(crate) const MAX_GLOB_PATTERN_BYTES: usize = 1024;
/// Maximum expanded brace alternatives allowed per pattern.
const MAX_BRACE_ALTERNATIVES: usize = 64;
/// Maximum nested brace depth allowed per pattern.
const MAX_BRACE_DEPTH: usize = 4;

/// Error returned when a glob pattern is malformed or exceeds safety bounds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct GlobError;

impl fmt::Display for GlobError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("invalid glob pattern")
    }
}

impl std::error::Error for GlobError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ClassItem {
    Single(char),
    Range(char, char),
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum GlobToken {
    Literal(char),
    AnyChar,
    CharClass {
        negated: bool,
        items: Vec<ClassItem>,
    },
    Star,
    GlobStar,
    GlobStarSlash,
}

/// Compiled glob matcher evaluated via `O(tokens * chars)` dynamic programming.
#[derive(Debug, Clone)]
pub(crate) struct GlobMatcher {
    literal_separator: bool,
    branches: Vec<Vec<GlobToken>>,
}

impl GlobMatcher {
    /// Compiles `pattern`. When `literal_separator` is `true`, `*`, `?`, and `[...]` do not match `/`.
    pub(crate) fn new(pattern: &str, literal_separator: bool) -> Result<Self, GlobError> {
        if pattern.len() > MAX_GLOB_PATTERN_BYTES {
            return Err(GlobError);
        }
        let raw_chars: Vec<char> = pattern.chars().collect();
        let expanded = expand_braces(&raw_chars, 0)?;
        let mut branches = Vec::with_capacity(expanded.len());
        for branch_chars in expanded {
            branches.push(parse_tokens(&branch_chars)?);
        }
        Ok(Self {
            literal_separator,
            branches,
        })
    }

    /// Returns `true` when `text` matches any compiled branch of this glob.
    #[must_use]
    pub(crate) fn is_match(&self, text: &str) -> bool {
        let chars: Vec<char> = text.chars().collect();
        self.branches
            .iter()
            .any(|tokens| match_branch(tokens, &chars, self.literal_separator))
    }
}

fn expand_braces(chars: &[char], depth: usize) -> Result<Vec<Vec<char>>, GlobError> {
    let Some((open_idx, close_idx, splits)) = find_top_level_brace(chars)? else {
        return Ok(vec![chars.to_vec()]);
    };
    if depth >= MAX_BRACE_DEPTH {
        return Err(GlobError);
    }
    let prefix = chars.get(..open_idx).unwrap_or(&[]);
    let suffix = chars.get(close_idx + 1..).unwrap_or(&[]);
    let expanded_suffixes = expand_braces(suffix, depth)?;

    let mut out = Vec::new();
    let mut part_start = open_idx + 1;
    let mut all_ends = splits;
    all_ends.push(close_idx);

    for part_end in all_ends {
        let part = chars.get(part_start..part_end).unwrap_or(&[]);
        let expanded_parts = expand_braces(part, depth + 1)?;
        for exp_part in &expanded_parts {
            for exp_suf in &expanded_suffixes {
                if out.len() >= MAX_BRACE_ALTERNATIVES {
                    return Err(GlobError);
                }
                let mut combined =
                    Vec::with_capacity(prefix.len() + exp_part.len() + exp_suf.len());
                combined.extend_from_slice(prefix);
                combined.extend_from_slice(exp_part);
                combined.extend_from_slice(exp_suf);
                out.push(combined);
            }
        }
        part_start = part_end + 1;
    }
    Ok(out)
}

fn find_top_level_brace(chars: &[char]) -> Result<Option<(usize, usize, Vec<usize>)>, GlobError> {
    let mut idx = 0_usize;
    let mut in_class = false;
    while let Some(&ch) = chars.get(idx) {
        if ch == '\\' {
            idx = idx.saturating_add(2);
            continue;
        }
        if in_class {
            if ch == ']' {
                in_class = false;
            }
            idx += 1;
            continue;
        }
        match ch {
            '[' => {
                in_class = true;
                if matches!(chars.get(idx + 1), Some('!' | '^')) {
                    idx += 1;
                }
                if chars.get(idx + 1) == Some(&']') {
                    idx += 1;
                }
            }
            '}' => return Err(GlobError),
            '{' => {
                let (close_idx, splits) = scan_matching_brace(chars, idx)?;
                return Ok(Some((idx, close_idx, splits)));
            }
            _ => {}
        }
        idx += 1;
    }
    Ok(None)
}

fn scan_matching_brace(chars: &[char], open_idx: usize) -> Result<(usize, Vec<usize>), GlobError> {
    let mut idx = open_idx + 1;
    let mut nest = 1_usize;
    let mut in_class = false;
    let mut splits = Vec::new();
    while let Some(&ch) = chars.get(idx) {
        if ch == '\\' {
            idx = idx.saturating_add(2);
            continue;
        }
        if in_class {
            if ch == ']' {
                in_class = false;
            }
            idx += 1;
            continue;
        }
        match ch {
            '[' => {
                in_class = true;
                if matches!(chars.get(idx + 1), Some('!' | '^')) {
                    idx += 1;
                }
                if chars.get(idx + 1) == Some(&']') {
                    idx += 1;
                }
            }
            '{' => nest += 1,
            '}' => {
                nest -= 1;
                if nest == 0 {
                    return Ok((idx, splits));
                }
            }
            ',' if nest == 1 => splits.push(idx),
            _ => {}
        }
        idx += 1;
    }
    Err(GlobError)
}

fn parse_tokens(chars: &[char]) -> Result<Vec<GlobToken>, GlobError> {
    let mut tokens = Vec::with_capacity(chars.len());
    let mut idx = 0_usize;
    while let Some(&ch) = chars.get(idx) {
        match ch {
            '\\' => {
                idx += 1;
                let escaped = chars.get(idx).copied().unwrap_or('\\');
                tokens.push(GlobToken::Literal(escaped));
                idx += 1;
            }
            '?' => {
                tokens.push(GlobToken::AnyChar);
                idx += 1;
            }
            '*' => {
                let at_seg_start = tokens.is_empty()
                    || matches!(
                        tokens.last(),
                        Some(GlobToken::Literal('/') | GlobToken::GlobStarSlash)
                    );
                let mut stars = 0_usize;
                while chars.get(idx) == Some(&'*') {
                    stars += 1;
                    idx += 1;
                }
                if stars >= 2 {
                    if at_seg_start && chars.get(idx) == Some(&'/') {
                        idx += 1;
                        if tokens.last() != Some(&GlobToken::GlobStarSlash) {
                            tokens.push(GlobToken::GlobStarSlash);
                        }
                    } else if tokens.last() != Some(&GlobToken::GlobStar) {
                        tokens.push(GlobToken::GlobStar);
                    }
                } else if !matches!(tokens.last(), Some(GlobToken::Star | GlobToken::GlobStar)) {
                    tokens.push(GlobToken::Star);
                }
            }
            '[' => {
                let class_tok = parse_char_class(chars, &mut idx)?;
                tokens.push(class_tok);
            }
            other => {
                tokens.push(GlobToken::Literal(other));
                idx += 1;
            }
        }
    }
    Ok(tokens)
}

fn parse_char_class(chars: &[char], idx: &mut usize) -> Result<GlobToken, GlobError> {
    *idx += 1; // skip '['
    let negated = if matches!(chars.get(*idx), Some('!' | '^')) {
        *idx += 1;
        true
    } else {
        false
    };
    let mut items = Vec::new();
    let mut first = true;
    while let Some(&ch) = chars.get(*idx) {
        if ch == ']' && !first {
            *idx += 1;
            return Ok(GlobToken::CharClass { negated, items });
        }
        first = false;
        let start = if ch == '\\' {
            *idx += 1;
            let Some(&escaped) = chars.get(*idx) else {
                return Err(GlobError);
            };
            *idx += 1;
            escaped
        } else {
            *idx += 1;
            ch
        };
        if chars.get(*idx) == Some(&'-')
            && let Some(&next_ch) = chars.get(*idx + 1)
            && next_ch != ']'
        {
            *idx += 1; // skip '-'
            let end = if next_ch == '\\' {
                *idx += 1;
                let Some(&escaped) = chars.get(*idx) else {
                    return Err(GlobError);
                };
                *idx += 1;
                escaped
            } else {
                *idx += 1;
                next_ch
            };
            if end < start {
                return Err(GlobError);
            }
            items.push(ClassItem::Range(start, end));
        } else {
            items.push(ClassItem::Single(start));
        }
    }
    Err(GlobError)
}

fn match_branch(tokens: &[GlobToken], chars: &[char], literal_separator: bool) -> bool {
    let n = chars.len();
    let mut prev = vec![false; n + 1];
    let mut curr = vec![false; n + 1];
    if let Some(first) = prev.first_mut() {
        *first = true;
    }

    for token in tokens {
        curr.fill(false);
        match token {
            GlobToken::GlobStar => {
                let mut seen = false;
                for (p, c) in prev.iter().zip(curr.iter_mut()) {
                    seen |= *p;
                    *c = seen;
                }
            }
            GlobToken::Star => {
                let mut active = false;
                for (j, (p, c)) in prev.iter().zip(curr.iter_mut()).enumerate() {
                    if literal_separator && j > 0 && chars.get(j - 1) == Some(&'/') {
                        active = false;
                    }
                    active |= *p;
                    *c = active;
                }
            }
            GlobToken::GlobStarSlash => {
                let mut seen_before = false;
                for (j, (p, c)) in prev.iter().zip(curr.iter_mut()).enumerate() {
                    *c = *p || (seen_before && j > 0 && chars.get(j - 1) == Some(&'/'));
                    seen_before |= *p;
                }
            }
            GlobToken::Literal(_) | GlobToken::AnyChar | GlobToken::CharClass { .. } => {
                for (j, (&ch, c)) in chars.iter().zip(curr.iter_mut().skip(1)).enumerate() {
                    if prev.get(j).copied().unwrap_or(false)
                        && token_matches_char(token, ch, literal_separator)
                    {
                        *c = true;
                    }
                }
            }
        }
        std::mem::swap(&mut prev, &mut curr);
    }

    prev.last().copied().unwrap_or(false)
}

fn token_matches_char(token: &GlobToken, ch: char, literal_separator: bool) -> bool {
    match token {
        GlobToken::Literal(expected) => ch == *expected,
        GlobToken::AnyChar => !literal_separator || ch != '/',
        GlobToken::CharClass { negated, items } => {
            if literal_separator && ch == '/' {
                return false;
            }
            let matched = items.iter().any(|item| match *item {
                ClassItem::Single(c) => ch == c,
                ClassItem::Range(lo, hi) => ch >= lo && ch <= hi,
            });
            if *negated { !matched } else { matched }
        }
        GlobToken::Star | GlobToken::GlobStar | GlobToken::GlobStarSlash => false,
    }
}
