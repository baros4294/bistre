//! FTS5 query sanitization, CJK unigram/bigram tokenization, mixed-script splitting,
//! and `LIKE` pattern escaping.

use std::collections::HashSet;

const MAX_SEARCH_TERMS: usize = 16;

pub fn prepare_query(query: &str, limit: u32, max: u32) -> Option<(String, Vec<String>, i64)> {
    let trimmed = strip_nul_bytes(query).trim().to_owned();
    let terms = split_mixed_terms(&trimmed);
    (!terms.is_empty()).then(|| (trimmed, terms, i64::from(limit.clamp(1, max))))
}

pub(crate) fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{1100}'..='\u{11FF}' | '\u{3000}'..='\u{30FF}' | '\u{3130}'..='\u{318F}'
            | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}' | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}' | '\u{FF65}'..='\u{FF9F}' | '\u{20000}'..='\u{2FA1F}'
    )
}

#[inline]
pub(crate) fn is_cjk_indexable_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{3041}'..='\u{3096}'
            | '\u{30A1}'..='\u{30FA}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{20000}'..='\u{2FA1F}'
    ) || (is_cjk_char(ch) && ch.is_alphanumeric())
}

/// Extracts deduplicated CJK unigrams and adjacent bigrams from `text`, separated by spaces.
pub(crate) fn extract_cjk_tokens(text: &str) -> String {
    let Some(first_non_ascii) = text.bytes().position(|b| b >= 0x80) else {
        return String::new();
    };
    let Some(tail) = text.get(first_non_ascii..) else {
        return String::new();
    };
    let mut small_seen = [0_u64; 64];
    let mut small_len = 0_usize;
    let mut large_seen: Option<HashSet<u64>> = None;
    let mut out = String::new();
    let mut prev: Option<char> = None;
    let mut mark_seen = |key: u64| -> bool {
        if let Some(ref mut set) = large_seen {
            return set.insert(key);
        }
        if small_seen
            .get(..small_len)
            .is_some_and(|slice| slice.contains(&key))
        {
            return false;
        }
        if let Some(slot) = small_seen.get_mut(small_len) {
            *slot = key;
            small_len += 1;
            true
        } else {
            let mut set: HashSet<u64> = HashSet::with_capacity(128);
            set.extend(small_seen);
            let inserted = set.insert(key);
            large_seen = Some(set);
            inserted
        }
    };
    for ch in tail.chars() {
        if ch.is_ascii() || !is_cjk_indexable_char(ch) {
            prev = None;
            continue;
        }
        let uni_key = u64::from(u32::from(ch)) << 32;
        if mark_seen(uni_key) {
            if !out.is_empty() {
                out.push(' ');
            }
            out.push(ch);
        }
        if let Some(p) = prev {
            let bi_key = (u64::from(u32::from(p)) << 32) | u64::from(u32::from(ch));
            if mark_seen(bi_key) {
                out.extend([' ', p, ch]);
            }
        }
        prev = Some(ch);
    }
    out
}

/// Extracts deduplicated CJK unigrams and adjacent bigrams across both memory `key` and `content`,
/// keeping a non-CJK boundary between them so no cross-field bigrams are synthesized.
pub(crate) fn extract_memory_cjk_tokens(key: &str, content: &str) -> String {
    let key_has_non_ascii = key.bytes().any(|b| b >= 0x80);
    let content_has_non_ascii = content.bytes().any(|b| b >= 0x80);
    match (key_has_non_ascii, content_has_non_ascii) {
        (false, false) => String::new(),
        (true, false) => extract_cjk_tokens(key),
        (false, true) => extract_cjk_tokens(content),
        (true, true) => {
            let mut combined = String::with_capacity(key.len().saturating_add(content.len()) + 1);
            combined.push_str(key);
            combined.push('\n');
            combined.push_str(content);
            extract_cjk_tokens(&combined)
        }
    }
}

/// Builds a quoted FTS5 `nodes_fts_cjk` / `memory_entries_fts_cjk` query and residual exact-substring `LIKE` verification
/// terms for CJK / mixed queries. Returns `None` when no indexable CJK tokens exist.
pub(crate) fn build_cjk_fts_query(terms: &[String]) -> Option<(String, Vec<&str>)> {
    let (mut tokens, mut verify) = (Vec::new(), Vec::new());
    for term in terms {
        let mut run = Vec::new();
        let before = tokens.len();
        for ch in term.chars().chain(std::iter::once(' ')) {
            if is_cjk_indexable_char(ch) {
                run.push(ch);
                continue;
            }
            if let [single] = run.as_slice() {
                tokens.push(format!("\"{single}\""));
            } else {
                tokens.extend(run.windows(2).filter_map(|p| match p {
                    [a, b] => Some(format!("\"{a}{b}\"")),
                    _ => None,
                }));
            }
            run.clear();
        }
        if tokens.len() == before
            || term.chars().count() > 2
            || !term.chars().all(is_cjk_indexable_char)
        {
            verify.push(term.as_str());
        }
    }
    (!tokens.is_empty()).then(|| (tokens.join(" "), verify))
}

/// Splits queries on whitespace and Latin/CJK script boundaries (`"API設計"` -> `["API", "設計"]`).
pub(crate) fn split_mixed_terms(raw: &str) -> Vec<String> {
    let mut terms = Vec::new();
    for word in raw.split_whitespace() {
        let (mut cur, mut cur_cjk) = (String::new(), None);
        for ch in word.chars() {
            let cjk = is_cjk_char(ch);
            if cur_cjk.is_some_and(|p| p != cjk) && !cur.is_empty() {
                terms.push(std::mem::take(&mut cur));
                if terms.len() >= MAX_SEARCH_TERMS {
                    return terms;
                }
            }
            cur_cjk = Some(cjk);
            cur.push(ch);
        }
        if !cur.is_empty() {
            terms.push(cur);
        }
        if terms.len() >= MAX_SEARCH_TERMS {
            break;
        }
    }
    terms
}

pub fn escape_like_pattern(term: &str) -> String {
    let mut escaped = String::with_capacity(term.len().saturating_add(4));
    escaped.push('%');
    for c in term.chars() {
        if matches!(c, '%' | '_' | '\\') {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped.push('%');
    escaped
}

pub fn strip_nul_bytes(raw: &str) -> std::borrow::Cow<'_, str> {
    if raw.contains('\0') {
        raw.replace('\0', " ").into()
    } else {
        raw.into()
    }
}

fn join_fts_tokens(raw: &str, sep: &str) -> String {
    let cleaned = strip_nul_bytes(raw);
    let mut out = Vec::new();
    for word in cleaned.split_whitespace() {
        let mut parts = word
            .split(|c: char| !c.is_alphanumeric() && c != '_')
            .filter(|t| !t.is_empty())
            .peekable();
        while let Some(part) = parts.next() {
            if parts.peek().is_none() {
                out.push(format!("\"{part}\"*"));
            } else {
                out.push(format!("\"{part}\""));
            }
            if out.len() >= MAX_SEARCH_TERMS {
                return out.join(sep);
            }
        }
    }
    out.join(sep)
}

/// Quotes user terms safely for FTS5 MATCH so punctuation/operators never cause SQL errors.
pub fn sanitize_fts_query(raw: &str) -> String {
    join_fts_tokens(raw, " ")
}

/// Quotes user terms as a ranked BM25 `OR` FTS5 query for fallback recall.
pub fn sanitize_fts_or_query(raw: &str) -> String {
    join_fts_tokens(raw, " OR ")
}
