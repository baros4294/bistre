//! Fast, zero-dependency script- and syntax-aware token estimator facade.
//!
//! Delegates pure text and model-family estimation to [`bistre_protocol::token_estimate`]
//! and adds conversation [`NodeRecord`] accounting.

use bistre_protocol::NodeRecord;
pub use bistre_protocol::token_estimate::{count_tokens, count_tokens_for_model, is_initialized};

/// Estimates LLM token count for a persisted conversation [`NodeRecord`] calibrated for `model_id`.
#[must_use]
pub(crate) fn count_node_tokens_for_model(node: &NodeRecord, model_id: Option<&str>) -> u64 {
    let base = count_tokens_for_model(&node.content, model_id);
    let meta = node
        .provider_meta_json
        .as_deref()
        .map_or(0, |raw| count_tokens_for_model(raw, model_id) / 2);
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

    #[test]
    fn node_tokens_apply_model_family_multiplier() {
        let node = NodeRecord {
            id: "n1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: bistre_protocol::NodeRole::User,
            content: "Local-first software keeps user data on the device. 你好世界测试".to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        };
        let o200k_id = ["openai/gpt-", "4o"].concat();
        let claude_id = ["anthropic/claude-", "sonnet"].concat();
        let o200k = count_node_tokens_for_model(&node, Some(&o200k_id));
        let default = count_node_tokens_for_model(&node, None);
        let claude = count_node_tokens_for_model(&node, Some(&claude_id));
        assert!(o200k < default);
        assert!(claude > default);

        let branch_o200k = crate::compaction::estimate_branch_tokens_for_model(
            "System instructions for coding tasks.",
            std::slice::from_ref(&node),
            Some(&o200k_id),
        );
        let branch_claude = crate::compaction::estimate_branch_tokens_for_model(
            "System instructions for coding tasks.",
            std::slice::from_ref(&node),
            Some(&claude_id),
        );
        assert!(branch_o200k < branch_claude);
    }
}
