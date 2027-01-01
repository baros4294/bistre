//! Fast, zero-dependency script- and syntax-aware fallback LLM token estimator.
//!
//! Supported cloud providers (Anthropic, Google Gemini, `OpenAI` Responses) use exact
//! pre-send provider token-counting endpoints (`token_count_wire`); this deterministic
//! single-pass lexical scanner serves as the neutral offline/local fallback with zero
//! hardcoded commercial model IDs or per-vendor multipliers.

mod scanner;
#[cfg(test)]
mod tests;

use scanner::{
    TokenAccumulator, is_latin_extended, non_ascii_char_milli, scan_ascii_punct, scan_digits,
    scan_latin_word, scan_latin_word_non_ascii_start, scan_newlines, scan_spaces_run, scan_tabs,
    try_scan_hex_run,
};

/// Always returns `true` (estimator requires zero vocabulary initialization).
#[must_use]
pub const fn is_initialized() -> bool {
    true
}

/// Estimates LLM token count for `text` using the neutral lexical fallback scanner.
#[must_use]
pub fn count_tokens(text: &str) -> u64 {
    if text.is_empty() {
        return 0;
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut acc = TokenAccumulator::default();
    let mut i = 0_usize;
    while let Some(&b) = bytes.get(i) {
        if b == b' ' {
            i += 1;
            if bytes.get(i) == Some(&b' ') {
                i = scan_spaces_run(bytes, i, &mut acc);
            }
        } else if b.is_ascii_lowercase() {
            if b <= b'f'
                && i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_latin_word(text, bytes, i, true, 0, &mut acc);
            }
        } else if b.is_ascii_uppercase() {
            if b <= b'F'
                && i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_latin_word(text, bytes, i, false, 0, &mut acc);
            }
        } else if b.is_ascii_digit() {
            if i.saturating_add(4) <= len
                && let Some(next_i) = try_scan_hex_run(bytes, i, b, &mut acc)
            {
                i = next_i;
            } else {
                i = scan_digits(bytes, i, &mut acc);
            }
        } else if b < 0x80 {
            if b == b'\n' || b == b'\r' {
                i = scan_newlines(bytes, i, b, &mut acc);
            } else if b == b'_' {
                acc.add_ascii(100);
                i += 1;
            } else if b == b'\t' {
                i = scan_tabs(bytes, i, &mut acc);
            } else {
                i = scan_ascii_punct(bytes, i, &mut acc);
            }
        } else {
            let Some(ch) = text.get(i..).and_then(|s| s.chars().next()) else {
                break;
            };
            i += ch.len_utf8();
            if is_latin_extended(ch) {
                i = scan_latin_word_non_ascii_start(text, bytes, i, &mut acc);
            } else {
                acc.add_non_ascii(non_ascii_char_milli(ch));
            }
        }
    }
    acc.finish()
}

/// Fallback token estimator entry point matching model-scoped call sites without
/// hardcoded commercial model-ID prefixes; exact counts come from provider endpoints.
#[must_use]
pub fn count_tokens_for_model(text: &str, _model_id: Option<&str>) -> u64 {
    count_tokens(text)
}
