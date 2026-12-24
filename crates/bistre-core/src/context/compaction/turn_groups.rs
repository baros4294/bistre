//! Atomic turn-group partitioning, KV-cache suffix floor policy, and role-alternation merging
//! for context compaction (`D4-3`, `D4-4`).

use bistre_protocol::compaction::CompactionPolicy;
use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::{Value, json};

use super::{estimate_tokens_for_text, parse_meta_json, replayed_meta_tokens};

/// Replay role used for alternation checks (`CompactionSummary` is replayed as a user turn).
const fn replay_role(role: NodeRole) -> Option<bool> {
    match role {
        NodeRole::User | NodeRole::CompactionSummary => Some(true),
        NodeRole::Assistant => Some(false),
        NodeRole::System | NodeRole::Tool | NodeRole::Unknown => None,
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
            && !crate::turn_context::is_ephemeral_trailing_context(prev)
            && !crate::turn_context::is_ephemeral_trailing_context(&node)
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
    bistre_protocol::compaction::partition_atomic_turn_groups(regular, assistant_has_tool_calls)
}

/// Finds the atomic-group split index in `regular` preserving BOTH `policy.keep_recent_tokens`
/// AND the `cache_ratio_permille`-aware recent-turn suffix floor without splitting tool pairs.
#[must_use]
pub(crate) fn split_branch_with_policy(
    regular: &[&NodeRecord],
    policy: CompactionPolicy,
) -> Option<usize> {
    let groups = partition_atomic_turn_groups(regular);
    bistre_protocol::compaction::split_branch_with_policy(regular, &groups, policy, |n| {
        estimate_tokens_for_text(&n.content).saturating_add(replayed_meta_tokens(n))
    })
}
