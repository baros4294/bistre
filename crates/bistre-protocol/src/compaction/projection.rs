//! Pure effective-history projection, summary metadata bounds, and lineage helpers over
//! [`NodeRecord`] slices.

use std::collections::HashSet;

use serde_json::{Value, json};

use crate::stage_handoff::{STAGE_HANDOFF_META_KEY, StageHandoffLedgers};
use crate::{NodeRecord, NodeRole};

/// Parses optional JSON metadata into a `serde_json::Value`, returning `None` on absence or error.
#[must_use]
pub fn parse_meta_json(raw: Option<&str>) -> Option<Value> {
    match serde_json::from_str::<Value>(raw?) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

/// Extracts `(first_kept_node_id, pinned_cover_first_id)` from a `CompactionSummary` node's
/// `provider_meta_json` so SQLite bounded queries and in-memory projection share one parser.
#[must_use]
pub fn summary_meta_bounds(raw: Option<&str>) -> (Option<String>, Option<String>) {
    let Some(val) = parse_meta_json(raw) else {
        return (None, None);
    };
    let get_str = |k: &str| val.get(k).and_then(Value::as_str);
    let first_kept = get_str("first_kept_node_id").map(ToOwned::to_owned);
    let cover_first = get_str("pinned_start_node_id")
        .and_then(|_| val.get("covered_span")?.as_array()?.first()?.as_str())
        .map(ToOwned::to_owned);
    (first_kept, cover_first)
}

/// Slices `branch` starting at `pinned_start_node_id` when present on the branch.
#[must_use]
pub fn from_pin<'a>(
    branch: &'a [NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> &'a [NodeRecord] {
    pinned_start_node_id
        .and_then(|pin| branch.iter().position(|n| n.id == pin))
        .and_then(|pos| branch.get(pos..))
        .unwrap_or(branch)
}

fn latest_summary_split(nodes: &[NodeRecord]) -> Option<(usize, usize, usize)> {
    let summary_pos = nodes
        .iter()
        .rposition(|n| n.role == NodeRole::CompactionSummary)?;
    let meta = parse_meta_json(nodes.get(summary_pos)?.provider_meta_json.as_deref());
    let kept_pos = meta
        .as_ref()
        .and_then(|v| v.get("first_kept_node_id").and_then(Value::as_str))
        .and_then(|kept_id| nodes.iter().position(|n| n.id == kept_id))
        .unwrap_or(summary_pos + 1);
    let cover_start = meta
        .as_ref()
        .filter(|v| {
            v.get("pinned_start_node_id")
                .and_then(Value::as_str)
                .is_some()
        })
        .and_then(|v| v.get("covered_span")?.as_array()?.first()?.as_str())
        .and_then(|first_id| nodes.get(..kept_pos)?.iter().position(|n| n.id == first_id))
        .unwrap_or(0);
    Some((summary_pos, kept_pos, cover_start))
}

/// Projects raw branch ancestry into the effective prompt window, honoring any Fixed Context
/// Start pin and the latest active `NodeRole::CompactionSummary`.
#[must_use]
pub fn project_effective_history(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((summary_pos, kept_pos, cover_start)) = latest_summary_split(start_slice) else {
        return start_slice.to_vec();
    };
    let Some(summary) = start_slice.get(summary_pos) else {
        return start_slice.to_vec();
    };
    let mut effective = Vec::new();
    let push_non_summary = |out: &mut Vec<NodeRecord>, slice: Option<&[NodeRecord]>| {
        out.extend(
            slice
                .unwrap_or_default()
                .iter()
                .filter(|n| n.role != NodeRole::CompactionSummary)
                .cloned(),
        );
    };
    if cover_start > 0 {
        push_non_summary(&mut effective, start_slice.get(..cover_start));
    }
    effective.push(summary.clone());
    push_non_summary(&mut effective, start_slice.get(kept_pos..));
    effective
}

/// Returns the non-summary messages condensed behind the latest `CompactionSummary`.
#[must_use]
pub fn condensed_messages(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((_, kept_pos, cover_start)) = latest_summary_split(start_slice) else {
        return Vec::new();
    };
    start_slice
        .get(cover_start..kept_pos)
        .unwrap_or_default()
        .iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .cloned()
        .collect()
}

/// Whether a compaction summary is active in `history`.
#[must_use]
pub fn history_opens_with_summary(history: &[NodeRecord]) -> bool {
    history.iter().any(|n| {
        n.role == NodeRole::CompactionSummary
            || parse_meta_json(n.provider_meta_json.as_deref())
                .is_some_and(|v| v.get("compaction") == Some(&Value::Bool(true)))
    })
}

/// Returns the set of node IDs whose image attachments should remain attached on replay.
#[must_use]
pub fn plan_image_retention(history: &[NodeRecord], max_recent_images: usize) -> HashSet<String> {
    let mut keep = HashSet::new();
    if max_recent_images == 0 {
        return keep;
    }
    let mut image_ids: Vec<String> = Vec::new();
    for node in history {
        let has_image = parse_meta_json(node.provider_meta_json.as_deref())
            .and_then(|v| v.get("attachments")?.as_array().cloned())
            .is_some_and(|arr| {
                arr.iter().any(|a| {
                    a.get("mime_type")
                        .and_then(Value::as_str)
                        .is_some_and(|m| m.starts_with("image/"))
                })
            });
        if has_image {
            image_ids.push(node.id.clone());
        }
    }
    let drop_count = if image_ids.len() <= max_recent_images {
        0
    } else if max_recent_images >= 4 {
        let excess = image_ids.len() - max_recent_images;
        excess.div_ceil(2).saturating_mul(2).min(image_ids.len())
    } else {
        image_ids.len() - max_recent_images
    };
    keep.extend(image_ids.into_iter().skip(drop_count));
    keep
}

/// Computes `(next_summary_level, child_summary_ids)` from prior `CompactionSummary` nodes.
#[must_use]
pub fn prior_summary_lineage(nodes: &[&NodeRecord]) -> (u64, Vec<String>) {
    let (mut max_lvl, mut ids) = (0_u64, Vec::new());
    for s in nodes
        .iter()
        .filter(|n| n.role == NodeRole::CompactionSummary)
    {
        if let Some(meta) = parse_meta_json(s.provider_meta_json.as_deref()) {
            if let Some(lvl) = meta.get("summary_level").and_then(Value::as_u64) {
                max_lvl = max_lvl.max(lvl);
            }
            if let Some(children) = meta.get("child_summary_ids").and_then(Value::as_array) {
                for cid in children.iter().filter_map(Value::as_str) {
                    if !ids.iter().any(|existing| existing == cid) {
                        ids.push(cid.to_owned());
                    }
                }
            }
        }
        if !ids.iter().any(|existing| existing == &s.id) {
            ids.push(s.id.clone());
        }
    }
    (max_lvl.saturating_add(1), ids)
}

/// Inputs for constructing canonical `CompactionSummary` `provider_meta_json`.
#[derive(Debug)]
pub struct SummaryMetaInput<'a> {
    pub compacted_count: usize,
    pub first_kept_node_id: &'a str,
    pub summary_level: u64,
    pub child_summary_ids: &'a [String],
    pub span: (&'a str, &'a str),
    pub touched_files: &'a [String],
    pub blob_refs: &'a [String],
    pub pin_id: Option<&'a str>,
    pub merged_ledgers: &'a StageHandoffLedgers,
}

/// Serializes canonical `CompactionSummary` metadata JSON.
#[must_use]
pub fn build_summary_meta_json(input: &SummaryMetaInput<'_>) -> String {
    let mut meta = json!({
        "compaction": true,
        "compacted_count": input.compacted_count,
        "first_kept_node_id": input.first_kept_node_id,
        "reversible": true,
        "summary_level": input.summary_level,
        "child_summary_ids": input.child_summary_ids,
        "covered_span": [input.span.0, input.span.1],
        "touched_files": input.touched_files,
        "blob_refs": input.blob_refs,
    });
    if let Some(obj) = meta.as_object_mut() {
        if let Some(pin) = input.pin_id {
            obj.insert("pinned_start_node_id".to_owned(), json!(pin));
        }
        if !input.merged_ledgers.is_empty() {
            obj.insert(
                STAGE_HANDOFF_META_KEY.to_owned(),
                json!(input.merged_ledgers),
            );
        }
    }
    meta.to_string()
}

/// Splits `effective` after a leading Fixed Context Start pin group if present.
#[must_use]
pub fn slice_after_pin<'a>(
    effective: &'a [NodeRecord],
    pin: Option<&str>,
    groups_fn: impl FnOnce(&[&NodeRecord]) -> Vec<(usize, usize)>,
) -> (Option<String>, Vec<&'a NodeRecord>) {
    let refs: Vec<&NodeRecord> = effective.iter().collect();
    if let Some(pin_id) = pin
        && refs.first().is_some_and(|n| n.id == pin_id)
    {
        let groups = groups_fn(&refs);
        let after_pin = groups.first().map_or(1, |&(_, end)| end);
        return (
            Some(pin_id.to_owned()),
            refs.get(after_pin..).unwrap_or_default().to_vec(),
        );
    }
    (None, refs)
}

/// Computes the split index retaining at least `keep_recent_turns.max(2)` nodes on atomic group
/// boundaries.
#[must_use]
pub fn split_branch_recent_turns(
    groups: &[(usize, usize)],
    keep_recent_turns: usize,
) -> Option<usize> {
    let min_keep = keep_recent_turns.max(2);
    let (mut kept_nodes, mut split_group) = (0_usize, groups.len());
    for (g_idx, &(start, end)) in groups.iter().enumerate().rev() {
        if kept_nodes >= min_keep {
            break;
        }
        kept_nodes = kept_nodes.saturating_add(end.saturating_sub(start));
        split_group = g_idx;
    }
    groups
        .get(split_group)
        .and_then(|&(s, _)| (split_group > 0 && s > 0).then_some(s))
}

/// Partitions `regular` into indivisible atomic turn groups `[start, end)` so an assistant turn
/// with tool calls is never separated from its immediately following `NodeRole::Tool` results.
#[must_use]
pub fn partition_atomic_turn_groups(
    regular: &[&NodeRecord],
    has_tool_calls: impl Fn(&NodeRecord) -> bool,
) -> Vec<(usize, usize)> {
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
        if has_tool_calls(node) {
            while regular.get(i).is_some_and(|n| n.role == NodeRole::Tool) {
                i += 1;
            }
        }
        groups.push((start, i));
    }
    groups
}

/// Finds the atomic-group split index in `regular` preserving `policy.keep_recent_tokens` and
/// the `cache_ratio_permille`-aware recent-turn suffix floor without splitting tool pairs.
#[must_use]
pub fn split_branch_with_policy(
    regular: &[&NodeRecord],
    groups: &[(usize, usize)],
    policy: super::CompactionPolicy,
    node_tokens: impl Fn(&NodeRecord) -> u64,
) -> Option<usize> {
    let min_groups = policy.effective_turn_group_floor();
    if groups.len() <= min_groups {
        return None;
    }
    let (mut kept_tokens, mut kept_groups, mut split_group) = (0_u64, 0_usize, groups.len());
    for (g_idx, &(start, end)) in groups.iter().enumerate().rev() {
        let group_tokens = regular
            .get(start..end)
            .unwrap_or_default()
            .iter()
            .fold(0_u64, |sum, &n| sum.saturating_add(node_tokens(n)));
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

/// Extracts touched file paths and `blob:` references from a compacted span for provenance.
#[must_use]
pub fn extract_provenance_refs(nodes: &[&NodeRecord]) -> (Vec<String>, Vec<String>) {
    let (mut files, mut blobs) = (Vec::new(), Vec::new());
    for node in nodes {
        if node.role == NodeRole::Tool {
            if let Some(path) = super::read_header_path(&node.content)
                && !files.iter().any(|f| f == path)
                && files.len() < 32
            {
                files.push(path.to_owned());
            }
            for token in node
                .content
                .split(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')' | ']'))
            {
                if let Some(blob) = token.strip_prefix("blob:")
                    && !blob.is_empty()
                    && !blobs.iter().any(|b| b == blob)
                    && blobs.len() < 16
                {
                    blobs.push(blob.to_owned());
                }
            }
        }
        let Some(calls) = parse_meta_json(node.provider_meta_json.as_deref())
            .and_then(|v| v.get("tool_calls")?.as_array().cloned())
        else {
            continue;
        };
        for call in calls {
            let args_raw = call.get("arguments_json").and_then(Value::as_str);
            if let Some(args) = parse_meta_json(args_raw)
                && let Some(path) = args.get("path").and_then(Value::as_str).map(str::trim)
                && !path.is_empty()
                && !path.starts_with("blob:")
                && !files.iter().any(|f| f == path)
                && files.len() < 32
            {
                files.push(path.to_owned());
            }
        }
    }
    (files, blobs)
}
