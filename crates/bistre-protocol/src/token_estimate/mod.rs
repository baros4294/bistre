//! Fast, zero-dependency script- and syntax-aware LLM token estimator.
//!
//! Replaces coarse 2-bucket byte heuristics and embedded BPE vocabularies with a
//! deterministic single-pass lexical scanner that weights ASCII prose, camelCase
//! and `snake_case` identifiers, code/JSON punctuation, digit runs/UUIDs,
//! indentation/whitespace runs, Latin-extended/Vietnamese diacritics, CJK scripts,
//! Arabic/Hebrew/Cyrillic/Indic/Thai scripts, and emoji/ZWJ clusters, scaled by
//! model-family tokenization density multipliers.

mod scanner;
#[cfg(test)]
mod tests;

use scanner::{
    TokenAccumulator, is_latin_extended, non_ascii_char_milli, scan_ascii_punct, scan_digits,
    scan_latin_word, scan_latin_word_non_ascii_start, scan_newlines, scan_spaces_run, scan_tabs,
    try_scan_hex_run,
};

/// Tokenizer family used to scale estimated token density from a model ID.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ModelTokenizerFamily {
    /// High-compression 200k-vocab BPE family (e.g. o200k).
    OpenAiO200k,
    /// Legacy 100k-vocab BPE family (e.g. cl100k).
    OpenAiCl100k,
    /// Anthropic Claude BPE family.
    AnthropicClaude,
    /// Google Gemini 256k `SentencePiece` family.
    GoogleGemini,
    /// Neutral baseline for unknown, custom, or local model identifiers.
    Default,
}

impl ModelTokenizerFamily {
    /// Classifies a model identifier (with optional `provider/` prefix) into a tokenizer family.
    #[must_use]
    pub fn from_model_id(model_id: Option<&str>) -> Self {
        let Some(raw) = model_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::Default;
        };
        let lower = raw.to_ascii_lowercase();
        let (provider, name) = match lower.rsplit_once('/') {
            Some((p, n)) => (Some(p), n),
            None => (None, lower.as_str()),
        };

        if is_claude_id(provider, name) {
            return Self::AnthropicClaude;
        }
        if is_gemini_id(provider, name) {
            return Self::GoogleGemini;
        }
        if is_o200k_id(name) {
            return Self::OpenAiO200k;
        }
        if is_cl100k_id(name) {
            return Self::OpenAiCl100k;
        }
        Self::Default
    }

    /// Returns `(ascii_permille, non_ascii_permille)` density multipliers relative to baseline 1000.
    #[must_use]
    pub const fn density_permille(self) -> (u64, u64) {
        match self {
            Self::OpenAiO200k => (950, 880),
            Self::OpenAiCl100k => (1_000, 1_050),
            Self::AnthropicClaude => (1_080, 1_140),
            Self::GoogleGemini => (970, 920),
            Self::Default => (1_000, 1_000),
        }
    }
}

fn is_claude_id(provider: Option<&str>, name: &str) -> bool {
    name.starts_with("claude") || provider.is_some_and(|p| p.contains("anthropic"))
}

fn is_gemini_id(provider: Option<&str>, name: &str) -> bool {
    name.starts_with("gemini") || provider.is_some_and(|p| p == "google" || p.ends_with("/google"))
}

fn is_o200k_id(name: &str) -> bool {
    if name.contains("o200k") || name.starts_with("chatgpt") {
        return true;
    }
    if let Some(rest) = name.strip_prefix("gpt-") {
        return rest.starts_with("4o")
            || rest.starts_with("4.1")
            || rest.starts_with("4.5")
            || rest.starts_with('5');
    }
    if let Some(rest) = name.strip_prefix('o')
        && matches!(rest.as_bytes().first(), Some(b'1' | b'3' | b'4'))
    {
        return matches!(rest.as_bytes().get(1), None | Some(b'-' | b'.'));
    }
    false
}

fn is_cl100k_id(name: &str) -> bool {
    name.contains("cl100k")
        || name.starts_with("gpt-")
        || name.starts_with("text-embedding")
        || name.starts_with("davinci")
}

/// Always returns `true` (estimator requires zero vocabulary initialization).
#[must_use]
pub const fn is_initialized() -> bool {
    true
}

/// Estimates LLM token count for `text` using the neutral baseline model family.
#[must_use]
pub fn count_tokens(text: &str) -> u64 {
    count_tokens_for_model(text, None)
}

/// Estimates LLM token count for `text` calibrated for `model_id`.
#[must_use]
pub fn count_tokens_for_model(text: &str, model_id: Option<&str>) -> u64 {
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
    let family = ModelTokenizerFamily::from_model_id(model_id);
    acc.finish(family)
}
