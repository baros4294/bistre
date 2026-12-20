//! Threshold-gated tool-output compaction, structural superseded-read eviction, and
//! KV-cache break-even policy (`PM-P1-11`, `D4-2`, `D4-3`, `D4-4`).

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::estimate_branch_tokens_for_model;

/// Batch size for quantized tool-output compaction on low-cache-price cloud APIs (`c <= 0.25`).
pub(crate) const TOOL_COMPACTION_STEP_QUANTUM: usize = 16;
/// Faster batch quantum for uncached / local endpoints (`c > 0.25`) where prefix rewrites are cheap.
pub(crate) const TOOL_COMPACTION_LOCAL_QUANTUM: usize = 8;
/// Context fill percentage below which tool outputs remain completely verbatim (`PM-P1-11`).
pub(crate) const TOOL_COMPACTION_TRIGGER_PERCENT: u64 = 60;

/// Gate parameters for threshold-controlled turn-level tool-output compaction (`PM-P1-11`, `D4-2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TurnToolCompactionPolicy {
    pub(crate) max_tool_chars: usize,
    pub(crate) ctx_window: Option<u64>,
    pub(crate) base_tokens: u64,
    pub(crate) cache_ratio_permille: u64,
    pub(crate) is_continuing: bool,
    pub(crate) history_open_available: bool,
}

/// Closed-form prefix-cache break-even test (`arXiv:2611.22238`):
/// returns `true` only when `R * c * B > (1 - c) * S`, where `c = cache_ratio_permille / 1000`.
#[must_use]
pub(crate) fn cache_break_even_allows(
    removed_tokens: u64,
    suffix_tokens: u64,
    remaining_turns_est: u64,
    cache_ratio_permille: u64,
) -> bool {
    if removed_tokens == 0 {
        return false;
    }
    let c = cache_ratio_permille.min(1_000);
    let lhs = u128::from(remaining_turns_est)
        .saturating_mul(u128::from(c))
        .saturating_mul(u128::from(removed_tokens));
    let rhs = u128::from(1_000 - c).saturating_mul(u128::from(suffix_tokens));
    lhs > rhs
}

/// Compacts tool outputs ONLY when `!is_continuing`, context fill reaches `>= 60%` of
/// `ctx_window`, and [`cache_break_even_allows`] holds (`force_chunk = false`).
#[must_use]
pub(crate) fn compact_tool_outputs_for_turn(
    history: &[NodeRecord],
    policy: &TurnToolCompactionPolicy,
) -> Vec<NodeRecord> {
    if policy.is_continuing {
        return history.to_vec();
    }
    let Some(win) = policy.ctx_window.filter(|&w| w > 0) else {
        return history.to_vec();
    };
    let est_tokens = policy
        .base_tokens
        .saturating_add(estimate_branch_tokens_for_model("", history, None));
    if est_tokens.saturating_mul(100) < win.saturating_mul(TOOL_COMPACTION_TRIGGER_PERCENT) {
        return history.to_vec();
    }
    compact_tool_outputs_with_policy(
        history,
        policy.max_tool_chars,
        policy.cache_ratio_permille,
        false,
        policy.history_open_available,
    )
}

/// Compacts stale `NodeRole::Tool` outputs in discrete 16-step batches for unit tests.
#[cfg(test)]
pub(crate) fn compact_tool_outputs_quantized(
    history: &[NodeRecord],
    max_tool_chars: usize,
) -> Vec<NodeRecord> {
    compact_tool_outputs_with_policy(history, max_tool_chars, 100, true, false)
}

/// Tier-1 deterministic chunked deduplication + salience masking with explicit recall-hint gating.
pub(crate) fn compact_tool_outputs_with_policy(
    history: &[NodeRecord],
    max_tool_chars: usize,
    cache_ratio_permille: u64,
    force_chunk: bool,
    history_open_available: bool,
) -> Vec<NodeRecord> {
    let quantum = if cache_ratio_permille <= 250 {
        TOOL_COMPACTION_STEP_QUANTUM
    } else {
        TOOL_COMPACTION_LOCAL_QUANTUM
    };
    let tool_positions: Vec<usize> = history
        .iter()
        .enumerate()
        .filter_map(|(idx, node)| (node.role == NodeRole::Tool).then_some(idx))
        .collect();
    let compact_count = (tool_positions.len() / quantum) * quantum;
    let Some(&compact_upto_idx) = compact_count
        .checked_sub(1)
        .and_then(|i| tool_positions.get(i))
    else {
        return history.to_vec();
    };
    let cap = max_tool_chars.max(128);
    // Scan ONLY the already-frozen quantum prefix so live-tail reads never mutate cached prefix nodes.
    let prefix = history.get(..=compact_upto_idx).unwrap_or(history);
    let call_paths = collect_read_call_paths(prefix);
    let latest_read_idx = collect_latest_read_positions(prefix, &call_paths);

    if !force_chunk
        && !tool_compaction_breaks_even(
            history,
            compact_upto_idx,
            cap,
            cache_ratio_permille,
            &call_paths,
            &latest_read_idx,
        )
    {
        return history.to_vec();
    }

    history
        .iter()
        .enumerate()
        .map(|(idx, node)| {
            if idx <= compact_upto_idx && node.role == NodeRole::Tool {
                if let Some((path, newer_id)) =
                    is_superseded_read(node, idx, &call_paths, &latest_read_idx)
                {
                    let mut cloned = node.clone();
                    cloned.content = if history_open_available {
                        format!(
                            "[dedup: read `{path}` superseded by node {newer_id}; history_open(\"{}\") restores]",
                            node.id
                        )
                    } else {
                        format!("[dedup: read `{path}` superseded by node {newer_id}]")
                    };
                    return cloned;
                }
                if node.content.chars().count() > cap {
                    let mut cloned = node.clone();
                    cloned.content = crate::compaction_salience::compact_tool_salience_with_hint(
                        &node.content,
                        &node.id,
                        cap,
                        history_open_available,
                    );
                    return cloned;
                }
            }
            node.clone()
        })
        .collect()
}

fn tool_compaction_breaks_even(
    history: &[NodeRecord],
    compact_upto_idx: usize,
    cap: usize,
    cache_ratio_permille: u64,
    call_paths: &HashMap<String, String>,
    latest_read_idx: &HashMap<String, (usize, String)>,
) -> bool {
    let mut removed_chars = 0_usize;
    let mut suffix_chars = 0_usize;
    for (idx, node) in history.iter().enumerate() {
        if idx <= compact_upto_idx && node.role == NodeRole::Tool {
            let len = node.content.len();
            if is_superseded_read(node, idx, call_paths, latest_read_idx).is_some() {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(120));
            } else if len > cap {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(cap));
            }
        } else if idx > compact_upto_idx {
            suffix_chars = suffix_chars.saturating_add(node.content.len());
        }
    }
    let est_removed = u64::try_from(removed_chars / 4).unwrap_or(u64::MAX);
    let est_suffix = u64::try_from(suffix_chars / 4).unwrap_or(u64::MAX);
    cache_break_even_allows(est_removed, est_suffix, 12, cache_ratio_permille)
}

pub(super) fn read_header_path(content: &str) -> Option<&str> {
    let first = content.lines().next()?.strip_prefix("# ")?;
    let path = first.split(" (lines ").next()?.trim();
    (!path.is_empty() && !path.starts_with("blob:")).then_some(path)
}

fn collect_read_call_paths(nodes: &[NodeRecord]) -> HashMap<String, String> {
    let mut by_call_id = HashMap::new();
    for node in nodes {
        if node.role != NodeRole::Assistant {
            continue;
        }
        for call in crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref())
            .tool_calls
        {
            if call.name == "read"
                && let Ok(args) = serde_json::from_str::<Value>(&call.arguments_json)
                && let Some(path) = args.get("path").and_then(Value::as_str).map(str::trim)
                && !path.is_empty()
                && !path.starts_with("blob:")
            {
                by_call_id.insert(call.call_id, path.to_owned());
            }
        }
    }
    by_call_id
}

fn tool_node_read_path<'a>(
    node: &'a NodeRecord,
    call_paths: &'a HashMap<String, String>,
) -> Option<&'a str> {
    if let Some(p) = read_header_path(&node.content) {
        return Some(p);
    }
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let res = meta.tool_result?;
    call_paths.get(&res.call_id).map(String::as_str)
}

fn collect_latest_read_positions(
    history: &[NodeRecord],
    call_paths: &HashMap<String, String>,
) -> HashMap<String, (usize, String)> {
    let mut latest = HashMap::new();
    for (idx, node) in history.iter().enumerate() {
        if node.role == NodeRole::Tool
            && let Some(path) = tool_node_read_path(node, call_paths)
        {
            latest.insert(path.to_owned(), (idx, node.id.clone()));
        }
    }
    latest
}

fn is_superseded_read<'a>(
    node: &'a NodeRecord,
    idx: usize,
    call_paths: &'a HashMap<String, String>,
    latest: &'a HashMap<String, (usize, String)>,
) -> Option<(&'a str, &'a str)> {
    let path = tool_node_read_path(node, call_paths)?;
    let (key, (latest_idx, latest_id)) = latest.get_key_value(path)?;
    (*latest_idx > idx).then_some((key.as_str(), latest_id.as_str()))
}

/// Structurally evicts earlier `NodeRole::Tool` reads of the same `file_path` before summarizing
/// a compacted span (`D4-3`) so stale file snapshots never crowd out the latest read.
pub(super) fn evict_superseded_reads_for_summary<'a>(
    nodes: &[&'a NodeRecord],
) -> Vec<&'a NodeRecord> {
    let mut call_paths: HashMap<String, String> = HashMap::new();
    for &node in nodes {
        if node.role != NodeRole::Assistant {
            continue;
        }
        for call in crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref())
            .tool_calls
        {
            if call.name == "read"
                && let Ok(args) = serde_json::from_str::<Value>(&call.arguments_json)
                && let Some(path) = args.get("path").and_then(Value::as_str).map(str::trim)
                && !path.is_empty()
                && !path.starts_with("blob:")
            {
                call_paths.insert(call.call_id, path.to_owned());
            }
        }
    }
    let mut latest_by_path: HashMap<String, usize> = HashMap::new();
    for (idx, &node) in nodes.iter().enumerate() {
        if node.role == NodeRole::Tool
            && let Some(path) = tool_node_read_path(node, &call_paths)
        {
            latest_by_path.insert(path.to_owned(), idx);
        }
    }
    nodes
        .iter()
        .enumerate()
        .filter_map(|(idx, &node)| {
            if node.role == NodeRole::Tool
                && let Some(path) = tool_node_read_path(node, &call_paths)
                && latest_by_path.get(path).is_some_and(|&latest| latest > idx)
            {
                return None;
            }
            Some(node)
        })
        .collect()
}
