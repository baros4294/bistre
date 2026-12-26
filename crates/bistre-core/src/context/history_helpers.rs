//! Lightweight turn-history helpers (token estimation, pin slicing, role alternation,
//! image retention, and subagent handoff formatting) retained after deleting legacy compaction.

use std::collections::HashSet;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use crate::context::parsed_history::ParsedHistory;
use crate::tokenizer::{count_node_tokens_for_model, count_tokens_for_model};

#[cfg(test)]
pub(crate) use crate::tokenizer::count_tokens as estimate_tokens_for_text;

#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct TurnHistoryOptions {
    pub(crate) keep_assistant_tail: bool,
    pub(crate) history_open_available: Option<bool>,
    pub(crate) history_open_permitted: Option<bool>,
}

pub(crate) fn estimate_tokens_for_model(text: &str, model_id: Option<&str>) -> u64 {
    count_tokens_for_model(text, model_id)
}

pub(crate) fn estimate_node_tokens_for_model(node: &NodeRecord, model_id: Option<&str>) -> u64 {
    count_node_tokens_for_model(node, model_id).saturating_add(replayed_meta_tokens(node, model_id))
}

pub(crate) fn estimate_history_tokens_for_model(
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    history.iter().fold(0_u64, |acc, n| {
        acc.saturating_add(estimate_node_tokens_for_model(n, model_id))
    })
}

pub(crate) fn estimate_branch_tokens_for_model(
    system_prompt: &str,
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_full_branch_token_estimate();
    count_tokens_for_model(system_prompt, model_id)
        .saturating_add(estimate_history_tokens_for_model(history, model_id))
}

fn replayed_meta_tokens(node: &NodeRecord, model_id: Option<&str>) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let mut total = 0_u64;
    if let Some(thinking) = meta.thinking_text.as_deref() {
        total = total.saturating_add(count_tokens_for_model(thinking, model_id));
    }
    for call in &meta.tool_calls {
        total = total
            .saturating_add(count_tokens_for_model(&call.name, model_id))
            .saturating_add(count_tokens_for_model(&call.arguments_json, model_id));
    }
    total
}

#[must_use]
pub(crate) fn from_pin<'a>(branch: &'a [NodeRecord], pin: Option<&str>) -> &'a [NodeRecord] {
    let Some(pin_id) = pin.map(str::trim).filter(|s| !s.is_empty()) else {
        return branch;
    };
    match branch.iter().position(|n| n.id == pin_id) {
        Some(idx) => branch.get(idx..).unwrap_or(branch),
        None => branch,
    }
}

#[must_use]
pub(crate) fn parse_meta_json(raw: Option<&str>) -> Option<Value> {
    let s = raw?.trim();
    if s.is_empty() {
        return None;
    }
    match serde_json::from_str(s) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

#[must_use]
pub(crate) fn format_cross_provider_reasoning_handoff(raw: &str) -> String {
    const MAX_CHARS: usize = 8_000;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let total_chars = trimmed.chars().count();
    if total_chars > MAX_CHARS {
        let truncated: String = trimmed.chars().take(MAX_CHARS).collect();
        let omitted = total_chars.saturating_sub(MAX_CHARS);
        format!("[Prior reasoning handoff]\n{truncated}\n... [{omitted} chars omitted]")
    } else {
        format!("[Prior reasoning handoff]\n{trimmed}")
    }
}

fn node_attachment_array(role: NodeRole, meta: &Value) -> Option<&[Value]> {
    let atts = if role == NodeRole::Tool {
        meta.get("tool_result")?.get("media_attachments")?
    } else {
        meta.get("attachments")?
    };
    atts.as_array().map(Vec::as_slice)
}

#[must_use]
pub(crate) fn plan_image_retention(
    nodes: &[NodeRecord],
    max_retained_images: usize,
) -> HashSet<String> {
    let mut retained = HashSet::new();
    if max_retained_images == 0 {
        return retained;
    }
    for node in nodes.iter().rev() {
        if retained.len() >= max_retained_images {
            break;
        }
        let Some(meta) = parse_meta_json(node.provider_meta_json.as_deref()) else {
            continue;
        };
        let Some(atts) = node_attachment_array(node.role, &meta) else {
            continue;
        };
        let has_image = atts.iter().any(|att| {
            att.get("mime_type")
                .and_then(Value::as_str)
                .is_some_and(|m| m.starts_with("image/"))
        });
        if has_image {
            retained.insert(node.id.clone());
        }
    }
    retained
}

fn merge_user_provider_meta(prev_meta: Option<&str>, next_meta: Option<&str>) -> Option<String> {
    let next_raw = next_meta.map(str::trim).filter(|s| !s.is_empty())?;
    let Some(prev_raw) = prev_meta.map(str::trim).filter(|s| !s.is_empty()) else {
        return Some(next_raw.to_owned());
    };
    let (Some(Value::Object(mut prev_obj)), Some(Value::Object(next_obj))) = (
        parse_meta_json(Some(prev_raw)),
        parse_meta_json(Some(next_raw)),
    ) else {
        return Some(prev_raw.to_owned());
    };
    for (k, v) in next_obj {
        match (prev_obj.get_mut(&k), v) {
            (Some(Value::Array(prev_arr)), Value::Array(next_arr)) => {
                for item in next_arr {
                    if !prev_arr.contains(&item) {
                        prev_arr.push(item);
                    }
                }
            }
            (None, val) => {
                prev_obj.insert(k, val);
            }
            _ => {}
        }
    }
    Some(Value::Object(prev_obj).to_string())
}

#[must_use]
pub(crate) fn enforce_role_alternation_parsed(
    history: ParsedHistory<Vec<NodeRecord>>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    let (mut nodes, _metas) = history.into_parts();
    if let Some(first_start) = nodes
        .iter()
        .position(|n| n.role == NodeRole::User || crate::replay_policy::is_branch_fold_record(n))
    {
        if first_start > 0 {
            nodes.drain(..first_start);
        }
    } else {
        nodes.clear();
    }
    if !keep_assistant_tail {
        while nodes.last().is_some_and(|n| n.role == NodeRole::Assistant) {
            nodes.pop();
        }
    }
    let mut out: Vec<NodeRecord> = Vec::with_capacity(nodes.len());
    for node in nodes {
        let merge_users = out.last().is_some_and(|prev| {
            prev.role == NodeRole::User
                && node.role == NodeRole::User
                && !crate::goal::is_goal_reminder(prev)
                && !crate::goal::is_goal_reminder(&node)
        });
        if merge_users && let Some(prev) = out.last_mut() {
            if !prev.content.is_empty() && !node.content.is_empty() {
                prev.content.push_str("\n\n");
            }
            prev.content.push_str(&node.content);
            if let Some(merged) = merge_user_provider_meta(
                prev.provider_meta_json.as_deref(),
                node.provider_meta_json.as_deref(),
            ) {
                prev.provider_meta_json = Some(merged);
            }
        } else {
            out.push(node);
        }
    }
    out
}

#[cfg(test)]
#[must_use]
pub(crate) fn enforce_role_alternation_with(
    nodes: Vec<NodeRecord>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    enforce_role_alternation_parsed(ParsedHistory::from_vec(nodes), keep_assistant_tail)
}
