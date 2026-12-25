//! Lightweight turn-history helpers (token estimation, pin slicing, role alternation,
//! image retention, and subagent handoff formatting) retained after deleting legacy compaction.

use std::collections::HashSet;

pub(crate) use bistre_protocol::stage_handoff::{StageHandoffLedgers, format_subagent_task_prompt};
use bistre_protocol::stage_handoff::{apply_ledgers_to_summary_body, collect_branch_ledgers};
use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::context::parsed_history::ParsedHistory;
use crate::tokenizer::{count_node_tokens, count_tokens};

pub(crate) use crate::tokenizer::count_tokens as estimate_tokens_for_text;

#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct TurnHistoryOptions {
    pub(crate) keep_assistant_tail: bool,
    pub(crate) history_open_available: Option<bool>,
    pub(crate) history_open_permitted: Option<bool>,
}

pub(crate) fn estimate_tokens_for_model(text: &str, _model_id: Option<&str>) -> u64 {
    count_tokens(text)
}

pub(crate) fn estimate_node_tokens_for_model(node: &NodeRecord, _model_id: Option<&str>) -> u64 {
    count_node_tokens(node, replayed_meta_tokens)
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
    count_tokens(system_prompt).saturating_add(estimate_history_tokens_for_model(history, model_id))
}

fn replayed_meta_tokens(node: &NodeRecord) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let mut total = 0_u64;
    if let Some(thinking) = meta.thinking_text.as_deref() {
        total = total.saturating_add(count_tokens(thinking));
    }
    for call in &meta.tool_calls {
        total = total
            .saturating_add(count_tokens(&call.name))
            .saturating_add(count_tokens(&call.arguments_json));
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
        let Some(atts) = meta.get("attachments").and_then(Value::as_array) else {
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

#[must_use]
pub(crate) fn enforce_role_alternation_parsed(
    history: ParsedHistory<Vec<NodeRecord>>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    let (mut nodes, _metas) = history.into_parts();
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

fn load_thread_ledgers(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<StageHandoffLedgers> {
    let Some(head_id) = storage
        .get_thread(thread_id)?
        .and_then(|t| t.active_head_node_id)
    else {
        return Ok(StageHandoffLedgers::default());
    };
    let branch = storage.list_branch(thread_id, &head_id)?;
    let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    Ok(collect_branch_ledgers(from_pin(&branch, pin.as_deref())))
}

#[must_use]
pub(crate) fn prepare_subagent_handoff(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
    blind_verifier: bool,
    tasks: Vec<String>,
) -> (Vec<String>, StageHandoffLedgers) {
    if blind_verifier {
        let sanitized = tasks
            .into_iter()
            .map(|t| crate::agent::subagent::profiles::sanitize_blind_verifier_prompt(&t, &[]))
            .collect();
        return (sanitized, StageHandoffLedgers::default());
    }
    let mut ledgers = crate::events::ok_or_warn(
        load_thread_ledgers(storage, thread_id),
        "failed to load stage handoff ledgers",
    )
    .unwrap_or_default();
    ledgers.merge_from(&StageHandoffLedgers::from_tool_args(args));
    (tasks, ledgers)
}

#[must_use]
pub(crate) fn compact_subagent_history_summary(
    condensed: &[NodeRecord],
    active_ledgers: &StageHandoffLedgers,
) -> String {
    let mut carried = active_ledgers.clone();
    carried.merge_from(&collect_branch_ledgers(condensed));
    let mut summary = String::from("Condensed subagent history:\n");
    for node in condensed.iter().take(12) {
        let snippet: String = node.content.chars().take(240).collect();
        summary.push_str("- [");
        summary.push_str(node.role.as_str());
        summary.push_str("] ");
        summary.push_str(&snippet);
        summary.push('\n');
    }
    apply_ledgers_to_summary_body(summary, &carried).0
}
