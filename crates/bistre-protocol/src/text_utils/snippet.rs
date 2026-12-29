//! Unicode case-fold-safe search snippet extraction with exact UTF-16 highlight ranges.

use crate::search_filter::SearchHighlightRange;
use crate::snippet_markdown::strip_markdown_snippet;

/// Plain-text search excerpt and UTF-16 code-unit highlight ranges for every matched query term.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchSnippet {
    pub text: String,
    pub highlight_ranges: Vec<SearchHighlightRange>,
}

/// Extracts ~80 characters of clean prose centered around the earliest case-insensitive match
/// among `terms_lower`, adding `...` only when trimmed, and returns non-overlapping UTF-16
/// code-unit highlight ranges for every matched term inside the excerpt.
#[must_use]
pub fn build_search_snippet<S: AsRef<str>>(content: &str, terms_lower: &[S]) -> SearchSnippet {
    let cleaned = strip_markdown_snippet(content);
    if cleaned.is_empty() {
        return SearchSnippet {
            text: String::new(),
            highlight_ranges: Vec::new(),
        };
    }
    let folded_terms: Vec<String> = terms_lower
        .iter()
        .map(|t| fold_search_str(t.as_ref()))
        .filter(|t| !t.is_empty())
        .collect();
    let (match_start, match_end) = find_earliest_char_range(&cleaned, &folded_terms);
    let start_char = match_start.saturating_sub(40);
    let end_char = match_end
        .saturating_add(40)
        .max(start_char.saturating_add(80));
    let mut window = String::with_capacity(96);
    let mut has_more = false;
    for (idx, ch) in cleaned.chars().enumerate() {
        if idx < start_char {
            continue;
        }
        if idx >= end_char {
            has_more = true;
            break;
        }
        window.push(ch);
    }
    let prefix_utf16 = if start_char > 0 { 3_usize } else { 0_usize };
    let highlight_ranges = find_utf16_highlight_ranges(&window, &folded_terms, prefix_utf16);
    let mut text = String::with_capacity(window.len() + 6);
    if start_char > 0 {
        text.push_str("...");
    }
    text.push_str(&window);
    if has_more {
        text.push_str("...");
    }
    SearchSnippet {
        text,
        highlight_ranges,
    }
}

fn fold_search_str(input: &str) -> String {
    if input.is_ascii() {
        return input.to_ascii_lowercase();
    }
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        push_folded_char(ch, &mut out);
    }
    out
}

fn push_folded_char(ch: char, out: &mut String) {
    match ch {
        '\u{00DF}' | '\u{1E9E}' => out.push_str("ss"),
        '\u{03C2}' => out.push('\u{03C3}'),
        _ => {
            for low in ch.to_lowercase() {
                out.push(low);
            }
        }
    }
}

fn find_earliest_char_range(content: &str, terms: &[String]) -> (usize, usize) {
    if terms.is_empty() {
        return (0, 0);
    }
    if content.is_ascii() && terms.iter().all(|t| t.is_ascii()) {
        let lowered = content.to_ascii_lowercase();
        let mut best: Option<(usize, usize)> = None;
        for term in terms {
            if let Some(at) = lowered.find(term.as_str()) {
                let cand = (at, at.saturating_add(term.len()));
                if is_better_earliest(cand, best) {
                    best = Some(cand);
                }
            }
        }
        return best.unwrap_or((0, 0));
    }
    let mut lowered = String::with_capacity(content.len());
    let mut orig_char_for_lower_byte: Vec<usize> = Vec::with_capacity(content.len());
    for (orig_char_idx, ch) in content.chars().enumerate() {
        push_folded_char(ch, &mut lowered);
        orig_char_for_lower_byte.resize(lowered.len(), orig_char_idx);
    }
    let mut best: Option<(usize, usize)> = None;
    for term in terms {
        if let Some(at_byte) = lowered.find(term.as_str()) {
            let start = orig_char_for_lower_byte.get(at_byte).copied().unwrap_or(0);
            let end_byte = at_byte.saturating_add(term.len());
            let end = end_byte
                .checked_sub(1)
                .and_then(|last| orig_char_for_lower_byte.get(last).copied())
                .map_or(start, |idx| idx.saturating_add(1));
            if is_better_earliest((start, end), best) {
                best = Some((start, end));
            }
        }
    }
    best.unwrap_or((0, 0))
}

fn is_better_earliest(cand: (usize, usize), best: Option<(usize, usize)>) -> bool {
    match best {
        None => true,
        Some(prev) => {
            cand.0 < prev.0
                || (cand.0 == prev.0
                    && cand.1.saturating_sub(cand.0) > prev.1.saturating_sub(prev.0))
        }
    }
}

fn find_utf16_highlight_ranges(
    window: &str,
    terms: &[String],
    offset_utf16: usize,
) -> Vec<SearchHighlightRange> {
    if window.is_empty() || terms.is_empty() {
        return Vec::new();
    }
    let mut lowered = String::with_capacity(window.len());
    let mut orig_start_cu: Vec<usize> = Vec::with_capacity(window.len());
    let mut orig_end_cu: Vec<usize> = Vec::with_capacity(window.len());
    let mut cu_pos = 0_usize;
    for ch in window.chars() {
        let cu_next = cu_pos.saturating_add(ch.len_utf16());
        push_folded_char(ch, &mut lowered);
        orig_start_cu.resize(lowered.len(), cu_pos);
        orig_end_cu.resize(lowered.len(), cu_next);
        cu_pos = cu_next;
    }
    let mut ranges = Vec::new();
    let mut cursor = 0_usize;
    let mut last_orig_end = 0_usize;
    while let Some(tail) = lowered.get(cursor..) {
        if tail.is_empty() {
            break;
        }
        let Some((rel, best_len)) = find_next_term(tail, terms) else {
            break;
        };
        let f_start = cursor.saturating_add(rel);
        let f_end = f_start.saturating_add(best_len);
        let o_start = orig_start_cu.get(f_start).copied().unwrap_or(0);
        let o_end = f_end
            .checked_sub(1)
            .and_then(|last| orig_end_cu.get(last).copied())
            .unwrap_or(o_start);
        if o_end > o_start && o_start >= last_orig_end {
            ranges.push(SearchHighlightRange {
                start: u32::try_from(offset_utf16.saturating_add(o_start)).unwrap_or(u32::MAX),
                end: u32::try_from(offset_utf16.saturating_add(o_end)).unwrap_or(u32::MAX),
            });
            last_orig_end = o_end;
        }
        cursor = f_end;
        while orig_start_cu
            .get(cursor)
            .is_some_and(|&start| start < last_orig_end)
        {
            cursor += 1;
        }
        while cursor < lowered.len() && !lowered.is_char_boundary(cursor) {
            cursor += 1;
        }
    }
    ranges
}

fn find_next_term(tail: &str, terms: &[String]) -> Option<(usize, usize)> {
    let mut best: Option<(usize, usize)> = None;
    for term in terms {
        if let Some(rel) = tail.find(term.as_str()) {
            let len = term.len();
            let better = match best {
                None => true,
                Some((prev_rel, prev_len)) => rel < prev_rel || (rel == prev_rel && len > prev_len),
            };
            if better {
                best = Some((rel, len));
            }
        }
    }
    best
}
