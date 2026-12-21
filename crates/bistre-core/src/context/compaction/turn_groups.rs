//! Atomic turn-group partitioning, KV-cache suffix floor policy, and role-alternation merging
//! for context compaction (`D4-3`, `D4-4`).

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::{Value, json};

use crate::tokenizer::{count_node_tokens, count_tokens};

use super::{estimate_tokens_for_text, parse_meta_json, tool_compaction};

/// Default minimum atomic turn groups preserved verbatim at the tail during compaction.
pub(crate) const DEFAULT_MIN_RECENT_TURN_GROUPS: usize = 4;

/// Policy protecting live working context and KV-cache prefix stability during compaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CompactionPolicy {
    pub(crate) keep_recent_tokens: u64,
    pub(crate) min_recent_turn_groups: usize,
    pub(crate) cache_ratio_permille: u64,
}

impl CompactionPolicy {
    #[must_use]
    pub(crate) const fn for_cache_ratio(
        keep_recent_tokens: u64,
        min_recent_turn_groups: usize,
        cache_ratio_permille: u64,
    ) -> Self {
        Self {
            keep_recent_tokens,
            min_recent_turn_groups,
            cache_ratio_permille,
        }
    }

    /// Computes the protected recent-turn suffix floor honoring `cache_ratio_permille`.
    #[must_use]
    pub(crate) const fn effective_turn_group_floor(self) -> usize {
        let bonus = if self.cache_ratio_permille <= 150 {
            2
        } else if self.cache_ratio_permille <= 250 {
            1
        } else {
            0
        };
        let base = if self.min_recent_turn_groups == 0 {
            1
        } else {
            self.min_recent_turn_groups
        };
        base.saturating_add(bonus)
    }
}

/// Replay role used for alternation checks (`CompactionSummary` is replayed as a user turn).
const fn replay_role(role: NodeRole) -> Option<bool> {
    match role {
        NodeRole::User | NodeRole::CompactionSummary => Some(true),
        NodeRole::Assistant => Some(false),
        NodeRole::System | NodeRole::Tool => None,
    }
}

fn assistant_has_tool_calls(node: &NodeRecord) -> bool {
    node.role == NodeRole::Assistant
        && !crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref())
            .tool_calls
            .is_empty()
}

/// Merges `attachments` arrays inside `provider_meta_json` when two consecutive user-side turns
/// are coalesced, so deleting an assistant reply or compacting never silently drops attachments.
fn merge_node_attachments(prev: &mut NodeRecord, next: &NodeRecord) {
    let next_atts = crate::attachments::parse_node_attachments(next.provider_meta_json.as_deref());
    if next_atts.is_empty() {
        return;
    }
    let mut prev_meta =
        parse_meta_json(prev.provider_meta_json.as_deref()).unwrap_or_else(|| json!({}));
    let mut combined =
        crate::attachments::parse_node_attachments(prev.provider_meta_json.as_deref());
    combined.extend(next_atts);
    if let Some(obj) = prev_meta.as_object_mut() {
        obj.insert("attachments".to_owned(), json!(combined));
        prev.provider_meta_json = Some(prev_meta.to_string());
    }
}

/// Post-compaction role-alternation validator: merges consecutive same-side turns (including
/// `CompactionSummary` + `User`, preserving all attachments!) and removes trailing assistant turns
/// so providers never receive consecutive `"user"` turns or an assistant-tailed history.
/// Never merges across a `NodeRole::Tool` boundary or into an ephemeral goal reminder.
#[cfg(test)]
pub(crate) fn enforce_role_alternation(history: Vec<NodeRecord>) -> Vec<NodeRecord> {
    enforce_role_alternation_with(history, false)
}

/// [`enforce_role_alternation`], optionally keeping a trailing assistant turn: resuming a
/// paused turn (Anthropic `pause_turn`) sends that turn back as-is so the model continues it.
#[cfg(test)]
pub(crate) fn enforce_role_alternation_with(
    history: Vec<NodeRecord>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    let parsed = crate::context::parsed_history::ParsedHistory::from_vec(history);
    enforce_role_alternation_parsed(parsed, keep_assistant_tail)
}

/// [`enforce_role_alternation_with`] over pre-parsed history without re-parsing metadata.
pub(crate) fn enforce_role_alternation_parsed(
    history: crate::context::parsed_history::ParsedHistory<Vec<NodeRecord>>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    let (nodes, metas) = history.into_parts();
    let mut out: Vec<(NodeRecord, bool)> = Vec::with_capacity(nodes.len());
    for (node, meta) in nodes.into_iter().zip(metas) {
        let has_tool_calls = node.role == NodeRole::Assistant && !meta.tool_calls.is_empty();
        let Some(side) = replay_role(node.role) else {
            out.push((node, has_tool_calls));
            continue;
        };
        if let Some((prev, prev_has_tools)) = out.last_mut()
            && replay_role(prev.role) == Some(side)
            && !crate::goal::is_goal_reminder(prev)
            && !crate::goal::is_goal_reminder(&node)
            && !(!side && (*prev_has_tools || has_tool_calls))
        {
            coalesce_same_side(prev, &node);
            merge_node_attachments(prev, &node);
            continue;
        }
        out.push((node, has_tool_calls));
    }
    while !keep_assistant_tail
        && out
            .last()
            .is_some_and(|(n, _)| replay_role(n.role) == Some(false))
    {
        out.pop();
    }
    out.into_iter().map(|(n, _)| n).collect()
}

fn coalesce_same_side(prev: &mut NodeRecord, node: &NodeRecord) {
    if prev.role == NodeRole::CompactionSummary && node.role == NodeRole::User {
        prev.content = format!(
            "[Earlier conversation summary]\n{}\n\n{}",
            prev.content, node.content
        );
        prev.role = NodeRole::User;
    } else if prev.role == NodeRole::User && node.role == NodeRole::CompactionSummary {
        prev.content = format!(
            "{}\n\n[Earlier conversation summary]\n{}",
            prev.content, node.content
        );
        let mut meta =
            parse_meta_json(prev.provider_meta_json.as_deref()).unwrap_or_else(|| json!({}));
        if let Some(obj) = meta.as_object_mut() {
            obj.insert("compaction".to_owned(), Value::Bool(true));
            prev.provider_meta_json = Some(meta.to_string());
        }
    } else {
        prev.content.push_str("\n\n");
        prev.content.push_str(&node.content);
    }
}

/// Partitions `regular` into indivisible atomic turn groups `[start, end)` so an assistant turn
/// with `tool_calls` is NEVER separated from its immediately following `NodeRole::Tool` results.
#[must_use]
pub(crate) fn partition_atomic_turn_groups(regular: &[&NodeRecord]) -> Vec<(usize, usize)> {
    let mut groups: Vec<(usize, usize)> = Vec::new();
    let mut i = 0_usize;
    while let Some(&node) = regular.get(i) {
        if node.role == NodeRole::Tool {
            if let Some((_, end)) = groups.last_mut() {
                *end = i.saturating_add(1);
            } else {
                groups.push((i, i.saturating_add(1)));
            }
            i += 1;
            continue;
        }
        let start = i;
        i += 1;
        if assistant_has_tool_calls(node) {
            while regular.get(i).is_some_and(|n| n.role == NodeRole::Tool) {
                i += 1;
            }
        }
        groups.push((start, i));
    }
    groups
}

/// Finds the atomic-group split index in `regular` preserving BOTH `policy.keep_recent_tokens`
/// AND the `cache_ratio_permille`-aware recent-turn suffix floor without splitting tool pairs.
#[must_use]
pub(crate) fn split_branch_with_policy(
    regular: &[&NodeRecord],
    policy: CompactionPolicy,
) -> Option<usize> {
    let groups = partition_atomic_turn_groups(regular);
    let min_groups = policy.effective_turn_group_floor();
    if groups.len() <= min_groups {
        return None;
    }
    let mut kept_tokens = 0_u64;
    let mut kept_groups = 0_usize;
    let mut split_group = groups.len();
    for (g_idx, &(start, end)) in groups.iter().enumerate().rev() {
        let group_tokens =
            regular
                .get(start..end)
                .unwrap_or_default()
                .iter()
                .fold(0_u64, |sum, &n| {
                    sum.saturating_add(estimate_tokens_for_text(&n.content))
                        .saturating_add(replayed_meta_tokens(n))
                });
        if kept_groups >= min_groups
            && kept_tokens.saturating_add(group_tokens) > policy.keep_recent_tokens
        {
            break;
        }
        kept_tokens = kept_tokens.saturating_add(group_tokens);
        kept_groups = kept_groups.saturating_add(1);
        split_group = g_idx;
    }
    (split_group > 0)
        .then(|| groups.get(split_group).map_or(0, |&(s, _)| s))
        .filter(|&idx| idx > 0 && idx < regular.len())
}

/// Counts total context tokens across system prompt and active branch history using the
/// universal embedded BPE tokenizer.
pub(crate) fn estimate_branch_tokens_for_model(
    system_prompt: &str,
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_full_branch_token_estimate();
    count_tokens(system_prompt).saturating_add(estimate_history_tokens_for_model(history, model_id))
}

/// Counts tokens for a single replayed history node using the embedded BPE tokenizer.
pub(crate) fn estimate_node_tokens_for_model(node: &NodeRecord, _model_id: Option<&str>) -> u64 {
    count_node_tokens(node, replayed_meta_tokens)
}

/// Counts total tokens across a slice of history nodes using the embedded BPE tokenizer.
pub(crate) fn estimate_history_tokens_for_model(
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    history.iter().fold(0_u64, |acc, node| {
        acc.saturating_add(estimate_node_tokens_for_model(node, model_id))
    })
}

/// What replay sends besides the text: tool calls (name + arguments), a tool result's
/// output, and reasoning blocks (their text, or their opaque payload, which the provider counts
/// too). Over-counting an opaque payload only makes compaction start a little early.
fn replayed_meta_tokens(node: &NodeRecord) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    tool_compaction::replayed_meta_tokens_from_parsed(&meta)
}
