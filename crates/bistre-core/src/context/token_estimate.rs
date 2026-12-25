//! Fast, zero-dependency byte/char heuristic token estimator.
//!
//! Replaces embedded BPE vocabularies (`tiktoken`) with a deterministic single-pass
//! estimator: ASCII text averages ~4 bytes per token and multibyte UTF-8 text
//! averages ~2 bytes per token (conservative for CJK and emoji).

use bistre_protocol::NodeRecord;

/// Always returns `true` (heuristic requires zero vocabulary initialization).
#[must_use]
pub const fn is_initialized() -> bool {
    true
}

/// Estimates LLM token count for `text` using a fast byte/UTF-8 heuristic.
#[must_use]
pub fn count_tokens(text: &str) -> u64 {
    if text.is_empty() {
        return 0;
    }
    let mut ascii_bytes = 0_u64;
    let mut non_ascii_chars = 0_u64;
    for ch in text.chars() {
        if ch.is_ascii() {
            ascii_bytes = ascii_bytes.saturating_add(1);
        } else {
            non_ascii_chars = non_ascii_chars.saturating_add(1);
        }
    }
    // ~4 ASCII bytes/token, ~1.5 non-ASCII chars/token (rounded up).
    let ascii_tokens = ascii_bytes.saturating_add(3) / 4;
    let non_ascii_tokens = non_ascii_chars.saturating_mul(2).saturating_add(2) / 3;
    ascii_tokens.saturating_add(non_ascii_tokens).max(1)
}

/// Estimates LLM token count for a persisted conversation [`NodeRecord`].
#[must_use]
pub(crate) fn count_node_tokens(node: &NodeRecord) -> u64 {
    let base = count_tokens(&node.content);
    let meta = node
        .provider_meta_json
        .as_deref()
        .map_or(0, |raw| count_tokens(raw) / 2);
    // Include small per-message framing overhead (~4 tokens).
    base.saturating_add(meta).saturating_add(4)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heuristic_counts_empty_ascii_and_multibyte_deterministically() {
        assert_eq!(count_tokens(""), 0);
        assert!(count_tokens("hello world") >= 2);
        assert!(count_tokens("hello world") <= 6);
        assert!(count_tokens("你好世界测试") >= 4);
        assert!(is_initialized());
    }
}
