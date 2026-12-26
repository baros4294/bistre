//! Conditional Tier-2 model-initiated reversible context pruning (`context_prune`, Spec 04).
//!
//! Offered only when context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`] (30%) so short chats
//! incur zero schema tokens. All operations preserve 100% of immutable SQLite DAG history:
//! - `mask`: records reversible exclusions on noisy `NodeRole::Tool` nodes.
//! - `fold`: commits a reversible `NodeRole::CompactionSummary` node with the model's own
//!   subtask summary plus engine-enforced provenance pointers (0 extra LLM calls, 1-tap undo).

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, ToolRiskTier, TrustPreset};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::compaction;
use crate::tools::ToolExecutionOutput;

/// Result of a single-shot [`prune_thread_context`] recovery pass.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PruneThreadContextResult {
    pub pruned: bool,
    pub tokens_before: u64,
    pub tokens_after: u64,
    pub target_tokens: u64,
    pub masked_tool_count: u32,
    pub excluded_node_count: u32,
    pub reached_target: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff_summary: Option<String>,
}

/// Tool name exposed conditionally once context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`].
pub(crate) const CONTEXT_PRUNE: &str = "context_prune";
/// Context fill percentage at which `context_prune` becomes available.
pub(crate) const CONTEXT_PRUNE_OFFER_PERCENT: u64 = 30;
/// `kv_meta` prefix storing reversibly masked `NodeRole::Tool` node IDs (`3B-P0-3`).
pub(crate) const MASKED_TOOL_KEY_PREFIX: &str = "thread_masked_tools:";
/// Maximum node IDs accepted in one `mask` call.
const MAX_MASK_IDS: usize = bistre_storage::MAX_NODE_ROLE_LOOKUP_IDS;
/// Maximum persisted masked `NodeRole::Tool` node IDs per thread.
const MAX_MASKED_TOOLS: usize = 512;

/// Loads reversibly masked `NodeRole::Tool` node IDs for `thread_id` (fails closed on corrupt JSON).
pub(crate) fn load_masked_tools(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Vec<String>> {
    let Some(raw) = storage.get_kv_meta(&format!("{MASKED_TOOL_KEY_PREFIX}{thread_id}"))? else {
        return Ok(Vec::new());
    };
    serde_json::from_str(&raw).map_err(|_| crate::tool_spill::err_invalid("masked_tools_decode"))
}

fn save_masked_tools(storage: &StorageHandle, thread_id: &str, ids: &[String]) -> BistreResult<()> {
    let encoded = serde_json::to_string(ids)
        .map_err(|_| crate::tool_spill::err_internal("masked_tools_encode"))?;
    storage.set_kv_meta(format!("{MASKED_TOOL_KEY_PREFIX}{thread_id}"), encoded)
}

/// Applies reversible tool-output masks to `history` while preserving `tool_result` metadata
/// (`call_id`, `name`, `is_error`) so provider pairing never produces orphan `tool_use` HTTP 400s.
pub(crate) fn apply_masked_tools(
    history: Vec<NodeRecord>,
    masked_tool_ids: &[String],
    history_open_available: bool,
) -> Vec<NodeRecord> {
    if masked_tool_ids.is_empty() {
        return history;
    }
    let masked: HashSet<&str> = masked_tool_ids.iter().map(String::as_str).collect();
    history
        .into_iter()
        .map(|mut node| {
            if node.role == NodeRole::Tool && masked.contains(node.id.as_str()) {
                node.content = if history_open_available {
                    format!(
                        "[tool output masked; history_open(\"{}\") restores]",
                        node.id
                    )
                } else {
                    format!("[tool output masked; node {}]", node.id)
                };
                if let Some(raw_meta) = node.provider_meta_json.as_deref()
                    && let Ok(mut meta) = serde_json::from_str::<Value>(raw_meta)
                    && let Some(tr) = meta.get_mut("tool_result").and_then(Value::as_object_mut)
                {
                    // Preserve `call_id`, `name`, and `is_error`; drop bulky inline media only.
                    tr.remove("media_attachments");
                    node.provider_meta_json = Some(meta.to_string());
                }
            }
            node
        })
        .collect()
}

/// Adds `context_prune` in alphabetical order when tools are active outside Write mode and
/// context fill is at least [`CONTEXT_PRUNE_OFFER_PERCENT`] (or `already_offered` freezes the
/// tool epoch for prompt-cache stability).
pub(crate) fn offer(
    catalog: &mut ActiveToolCatalog,
    _mode: ThreadMode,
    estimated_tokens: u64,
    context_window: Option<u64>,
    already_offered: bool,
) -> bool {
    if catalog.trust_preset == TrustPreset::Off
        || catalog.permissions.get(CONTEXT_PRUNE) == Some(&ToolPermission::Off)
    {
        return false;
    }
    let threshold_met = context_window.is_some_and(|win| {
        win > 0
            && estimated_tokens.saturating_mul(100)
                >= win.saturating_mul(CONTEXT_PRUNE_OFFER_PERCENT)
    });
    if !already_offered && !threshold_met {
        return false;
    }
    if catalog
        .canonical_schemas
        .iter()
        .any(|s| s.get("name").and_then(Value::as_str) == Some(CONTEXT_PRUNE))
    {
        return true;
    }
    // Append at tail so unlocking `context_prune` mid-run never shifts earlier tool prefixes.
    catalog.canonical_schemas.push(schema());
    true
}

fn schema() -> Value {
    serde_json::from_str(r#"{"name":"context_prune","description":"Reversibly shrink working context: `mask` drops stale tool outputs or turns by node_id while preserving full history for recall.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["mask"]},"node_ids":{"type":"array","items":{"type":"string"}}},"required":["action"]}}"#).unwrap_or(Value::Null)
}

/// Dispatches `context_prune` (`mask`) against `thread_id`.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map_or("", str::trim);
    match action {
        "mask" => dispatch_mask(storage, thread_id, args),
        _ => Err(crate::tool_spill::err_invalid("invalid_prune_action")),
    }
}

fn mask_single_node(
    storage: &StorageHandle,
    thread_id: &str,
    id: &str,
    role: Option<NodeRole>,
    masked_tools: &mut Vec<String>,
    masked_tools_dirty: &mut bool,
) -> Result<(), String> {
    match role {
        None => Err("not_found".to_owned()),
        Some(NodeRole::Tool) => {
            if masked_tools.iter().any(|existing| existing == id) {
                Ok(())
            } else if masked_tools.len() >= MAX_MASKED_TOOLS {
                Err("masked_limit".to_owned())
            } else {
                masked_tools.push(id.to_owned());
                *masked_tools_dirty = true;
                Ok(())
            }
        }
        Some(NodeRole::User | NodeRole::Assistant) => {
            crate::context_exclusion::set(storage, thread_id, id, true)
                .map(|_| ())
                .map_err(|err| {
                    err.detail_code
                        .unwrap_or_else(|| err.key.as_key().to_owned())
                })
        }
        Some(_) => Err("unsupported_role".to_owned()),
    }
}

fn dispatch_mask(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let raw_ids = args
        .get("node_ids")
        .and_then(Value::as_array)
        .filter(|arr| !arr.is_empty() && arr.len() <= MAX_MASK_IDS)
        .ok_or_else(|| crate::tool_spill::err_invalid("node_ids"))?;
    let lookup_ids: Vec<&str> = raw_ids
        .iter()
        .filter_map(|raw| raw.as_str().map(str::trim).filter(|s| !s.is_empty()))
        .collect();
    let node_roles: HashMap<String, NodeRole> = storage.get_node_roles(thread_id, &lookup_ids)?;
    let mut masked_tools = load_masked_tools(storage, thread_id)?;
    let mut masked_tools_dirty = false;
    let mut masked_ids: Vec<String> = Vec::new();
    let mut rejected: Vec<Value> = Vec::new();
    let mut seen_req: HashSet<&str> = HashSet::new();

    for raw in raw_ids {
        let Some(id) = raw.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
            rejected.push(json!({ "id": raw, "reason": "invalid_node_id" }));
            continue;
        };
        if !seen_req.insert(id) {
            continue;
        }
        match mask_single_node(
            storage,
            thread_id,
            id,
            node_roles.get(id).copied(),
            &mut masked_tools,
            &mut masked_tools_dirty,
        ) {
            Ok(()) => masked_ids.push(id.to_owned()),
            Err(reason) => rejected.push(json!({ "id": id, "reason": reason })),
        }
    }
    if masked_tools_dirty {
        save_masked_tools(storage, thread_id, &masked_tools)?;
    }
    let ok = !masked_ids.is_empty() || rejected.is_empty();
    let summary = format!(
        "masked {} messages ({} rejected)",
        masked_ids.len(),
        rejected.len()
    );
    let output_text = json!({
        "masked_ids": masked_ids,
        "rejected": rejected,
        "reversible": true,
    })
    .to_string();
    Ok(prune_output(ok, summary, output_text))
}

fn prune_output(ok: bool, summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput::simple(
        CONTEXT_PRUNE,
        ToolRiskTier::Tier0ReadOnly,
        ok,
        summary,
        output_text,
    )
}

/// Returns the starting index of the protected tail containing the most recent `keep_recent_turns`
/// user turns. All nodes at or after this index are left untouched during single-shot pruning.
fn protected_tail_start(history: &[NodeRecord], keep_recent_turns: u32) -> usize {
    if keep_recent_turns == 0 {
        return history.len();
    }
    let mut seen = 0_u32;
    for (idx, node) in history.iter().enumerate().rev() {
        if node.role == NodeRole::User {
            seen = seen.saturating_add(1);
            if seen >= keep_recent_turns {
                return idx;
            }
        }
    }
    0
}

fn resolve_target_tokens(
    tokens_before: u64,
    limit_tokens: Option<u64>,
    reserve_tokens: u64,
    explicit_target: Option<u64>,
) -> u64 {
    if let Some(target) = explicit_target {
        return target;
    }
    if let Some(limit) = limit_tokens {
        let window_target = limit.saturating_sub(reserve_tokens).max(1);
        if window_target < tokens_before {
            return window_target;
        }
    }
    tokens_before.saturating_mul(70).saturating_div(100).max(1)
}

fn mask_older_tool_outputs(
    storage: &StorageHandle,
    thread_id: &str,
    eligible: &[NodeRecord],
    model_ref: Option<&str>,
    target_tokens: u64,
    estimated: &mut u64,
) -> BistreResult<u32> {
    let mut masked_tools = load_masked_tools(storage, thread_id)?;
    let mut masked_dirty = false;
    let mut masked_count = 0_u32;

    for node in eligible {
        if *estimated <= target_tokens {
            break;
        }
        if node.role != NodeRole::Tool || masked_tools.iter().any(|id| id == &node.id) {
            continue;
        }
        let before_tok = compaction::estimate_node_tokens_for_model(node, model_ref);
        let placeholder_tok = compaction::estimate_tokens_for_model(
            &format!("[tool output masked; node {}]", node.id),
            model_ref,
        );
        if before_tok <= placeholder_tok {
            continue;
        }
        if mask_single_node(
            storage,
            thread_id,
            &node.id,
            Some(NodeRole::Tool),
            &mut masked_tools,
            &mut masked_dirty,
        )
        .is_ok()
        {
            *estimated = estimated.saturating_sub(before_tok.saturating_sub(placeholder_tok));
            masked_count = masked_count.saturating_add(1);
        }
    }
    if masked_dirty {
        save_masked_tools(storage, thread_id, &masked_tools)?;
    }
    Ok(masked_count)
}

fn exclude_older_turns(
    storage: &StorageHandle,
    thread_id: &str,
    eligible: &[NodeRecord],
    model_ref: Option<&str>,
    target_tokens: u64,
    estimated: &mut u64,
) -> u32 {
    let mut dummy_tools = Vec::new();
    let mut dummy_dirty = false;
    let mut excluded_count = 0_u32;
    let mut idx = 0;

    while idx < eligible.len() && *estimated > target_tokens {
        let Some(node) = eligible.get(idx) else {
            break;
        };
        if !matches!(node.role, NodeRole::User | NodeRole::Assistant) {
            idx += 1;
            continue;
        }
        let mut turn_end = idx + 1;
        if node.role == NodeRole::User {
            while let Some(next) = eligible.get(turn_end) {
                if next.role == NodeRole::User {
                    break;
                }
                turn_end += 1;
            }
        }
        for turn_node in eligible.get(idx..turn_end).unwrap_or_default() {
            let tok = compaction::estimate_node_tokens_for_model(turn_node, model_ref);
            if matches!(turn_node.role, NodeRole::User | NodeRole::Assistant) {
                if mask_single_node(
                    storage,
                    thread_id,
                    &turn_node.id,
                    Some(turn_node.role),
                    &mut dummy_tools,
                    &mut dummy_dirty,
                )
                .is_ok()
                {
                    excluded_count = excluded_count.saturating_add(1);
                    *estimated = estimated.saturating_sub(tok);
                }
            } else if turn_node.role == NodeRole::Tool {
                // Excluding an assistant node also drops its paired tool results on projection.
                *estimated = estimated.saturating_sub(tok);
            }
        }
        idx = turn_end;
    }
    excluded_count
}

fn build_handoff_summary(
    storage: &StorageHandle,
    thread_id: &str,
    title: &str,
    history: &[NodeRecord],
) -> BistreResult<Option<String>> {
    const MAX_HANDOFF_CHARS: usize = 3_600;
    const MAX_SNIPPET_CHARS: usize = 480;
    let mut sections: Vec<String> = Vec::new();
    let trimmed_title = title.trim();
    if !trimmed_title.is_empty() {
        sections.push(format!("Continuation from: {trimmed_title}"));
    }
    if let Some(goal) = crate::goal::load(storage, thread_id)? {
        let obj = goal.objective.trim();
        if !obj.is_empty() {
            sections.push(format!("Goal: {obj}"));
        }
    }
    let mut recent: Vec<String> = Vec::new();
    for node in history.iter().rev() {
        if !matches!(node.role, NodeRole::User | NodeRole::Assistant) {
            continue;
        }
        let text = node.content.trim();
        if text.is_empty() {
            continue;
        }
        let role = if node.role == NodeRole::User {
            "User"
        } else {
            "Assistant"
        };
        let clipped: String = text.chars().take(MAX_SNIPPET_CHARS).collect();
        let ellipsis = if text.chars().count() > MAX_SNIPPET_CHARS {
            "..."
        } else {
            ""
        };
        recent.push(format!("{role}: {clipped}{ellipsis}"));
        if recent.len() >= 6 {
            break;
        }
    }
    recent.reverse();
    if recent.is_empty() {
        return Ok(None);
    }
    sections.push(recent.join("\n\n"));
    let joined = sections.join("\n\n");
    let clipped: String = joined.chars().take(MAX_HANDOFF_CHARS).collect();
    Ok(Some(clipped))
}

/// Reversibly prunes older tool outputs and turns on `thread_id` in one shot until estimated
/// tokens drop to or below the target threshold, keeping the most recent `keep_recent_turns`
/// turns intact and preserving 100% of immutable SQLite DAG history.
pub(crate) fn prune_thread_context(
    storage: &StorageHandle,
    data_dir: Option<&Path>,
    thread_id: &str,
    keep_recent_turns: u32,
    target_tokens: Option<u64>,
    rates_for: &dyn Fn(&str) -> Option<crate::registry::ModelRates>,
) -> BistreResult<PruneThreadContextResult> {
    let thread = storage.get_thread(thread_id)?.ok_or_else(|| {
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageNotFound)
    })?;
    let Some(leaf_id) = thread.active_head_node_id.as_deref() else {
        return Ok(PruneThreadContextResult::default());
    };
    let before = crate::context_breakdown::build_invariant_breakdown(
        storage, data_dir, thread_id, leaf_id, rates_for,
    )?;
    let tokens_before = before.base.total_sent();
    let target = resolve_target_tokens(
        tokens_before,
        before.base.limit_tokens,
        before.base.reserve_tokens,
        target_tokens,
    );
    if target_tokens.is_some() && tokens_before <= target {
        return Ok(PruneThreadContextResult {
            pruned: false,
            tokens_before,
            tokens_after: tokens_before,
            target_tokens: target,
            masked_tool_count: 0,
            excluded_node_count: 0,
            reached_target: true,
            handoff_summary: None,
        });
    }
    let history = crate::turn_context::project_turn_history(storage, thread_id, leaf_id, true)?;
    let protected_start = protected_tail_start(&history, keep_recent_turns);
    let eligible = history.get(..protected_start).unwrap_or_default();
    let model_ref = before.model.as_deref();
    let mut estimated = tokens_before;

    let masked_tool_count = mask_older_tool_outputs(
        storage,
        thread_id,
        eligible,
        model_ref,
        target,
        &mut estimated,
    )?;
    let excluded_node_count = if estimated > target {
        exclude_older_turns(
            storage,
            thread_id,
            eligible,
            model_ref,
            target,
            &mut estimated,
        )
    } else {
        0
    };

    let after = crate::context_breakdown::build_invariant_breakdown(
        storage, data_dir, thread_id, leaf_id, rates_for,
    )?;
    let tokens_after = after.base.total_sent();
    let pruned = tokens_after < tokens_before;
    let reached_target = tokens_after <= target;
    let handoff_summary = if reached_target {
        None
    } else {
        build_handoff_summary(storage, thread_id, &thread.title, &history)?
    };
    Ok(PruneThreadContextResult {
        pruned,
        tokens_before,
        tokens_after,
        target_tokens: target,
        masked_tool_count,
        excluded_node_count,
        reached_target,
        handoff_summary,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn context_prune_is_absent_below_threshold_and_offered_at_30_percent() {
        let mut cat = ActiveToolCatalog {
            trust_preset: TrustPreset::GuidedCraft,
            ..ActiveToolCatalog::default()
        };
        assert!(!offer(
            &mut cat,
            ThreadMode::Act,
            20_000,
            Some(100_000),
            false
        ));
        assert_eq!(cat.canonical_schemas, [] as [Value; 0]);

        assert!(offer(
            &mut cat,
            ThreadMode::Act,
            30_000,
            Some(100_000),
            false
        ));
        assert_eq!(cat.canonical_schemas.len(), 1);
        assert_eq!(
            cat.canonical_schemas
                .first()
                .and_then(|s| s.get("name"))
                .and_then(Value::as_str),
            Some(CONTEXT_PRUNE)
        );
    }

    fn seed_tool_mask_thread(
        storage: &StorageHandle,
    ) -> Result<(String, NodeRecord, NodeRecord), Box<dyn std::error::Error>> {
        let thread = storage.create_thread(None, "mask", ThreadMode::Act, None, None)?;
        let u = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "Read".to_owned(),
            None,
        )?;
        let a_meta = json!({
            "tool_calls": [{ "call_id": "call-read-1", "name": "read", "arguments_json": "{}" }]
        });
        let a = storage.append_node(
            thread.id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            String::new(),
            Some(a_meta.to_string()),
        )?;
        let t_meta = json!({
            "tool_result": {
                "call_id": "call-read-1",
                "name": "read",
                "is_error": false,
                "media_attachments": [{
                    "id": "att-1",
                    "mime_type": "image/png",
                    "filename": "shot.png",
                    "byte_len": 1024,
                    "sha256": "abc"
                }]
            }
        });
        let tool = storage.append_node(
            thread.id.clone(),
            Some(a.id),
            NodeRole::Tool,
            "large file body ".repeat(200),
            Some(t_meta.to_string()),
        )?;
        let summary = storage.append_node(
            thread.id.clone(),
            Some(tool.id.clone()),
            NodeRole::System,
            "System note".to_owned(),
            None,
        )?;
        Ok((thread.id, tool, summary))
    }

    #[test]
    fn mask_supports_tool_nodes_preserving_call_id_and_reports_rejected()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("mask.sqlite"))?;
        let (thread_id, tool, summary) = seed_tool_mask_thread(&storage)?;
        let out = dispatch(
            &storage,
            &thread_id,
            &json!({ "action": "mask", "node_ids": [tool.id, "missing-node", summary.id] }),
        )?;
        assert!(out.ok);
        let payload: Value = serde_json::from_str(&out.output_text)?;
        assert_eq!(payload.pointer("/masked_ids/0"), Some(&json!(tool.id)));
        assert_eq!(payload.get("reversible"), Some(&json!(true)));
        let rejected = payload
            .get("rejected")
            .and_then(Value::as_array)
            .ok_or("missing rejected")?;
        assert_eq!(rejected.len(), 2);
        assert!(rejected.iter().any(|r| {
            r.get("id") == Some(&json!("missing-node"))
                && r.get("reason") == Some(&json!("not_found"))
        }));
        assert!(rejected.iter().any(|r| {
            r.get("id") == Some(&json!(summary.id))
                && r.get("reason") == Some(&json!("unsupported_role"))
        }));
        let stored_nodes = storage.list_nodes(&thread_id)?;
        let stored_tool = stored_nodes
            .iter()
            .find(|n| n.id == tool.id)
            .ok_or("stored tool")?;
        assert!(stored_tool.content.starts_with("large file body"));
        let masked_set = load_masked_tools(&storage, &thread_id)?;
        let no_hint = apply_masked_tools(stored_nodes.clone(), &masked_set, false);
        let masked_no_hint = no_hint
            .iter()
            .find(|n| n.id == tool.id)
            .ok_or("masked tool")?;
        assert!(masked_no_hint.content.contains(&tool.id));
        assert!(!masked_no_hint.content.contains("history_open"));
        let parsed_meta = crate::replay_policy::parse_turn_wire_meta(
            masked_no_hint.provider_meta_json.as_deref(),
        );
        let tr = parsed_meta.tool_result.ok_or("preserved tool_result")?;
        assert_eq!(tr.call_id, "call-read-1");
        assert_eq!(tr.name, "read");
        assert_eq!(tr.media_attachments.len(), 0);
        let with_hint = apply_masked_tools(stored_nodes, &masked_set, true);
        let masked_with_hint = with_hint
            .iter()
            .find(|n| n.id == tool.id)
            .ok_or("masked hint")?;
        assert!(masked_with_hint.content.contains("history_open"));
        Ok(())
    }

    fn append_tool_turn(
        storage: &StorageHandle,
        tid: &str,
        parent: Option<String>,
        idx: u32,
        tool_repeat: usize,
    ) -> Result<(NodeRecord, NodeRecord), Box<dyn std::error::Error>> {
        let u = storage.append_node(
            tid.to_owned(),
            parent,
            NodeRole::User,
            format!("Inspect file {idx}"),
            None,
        )?;
        let call_id = format!("call-{idx}");
        let a = storage.append_node(
            tid.to_owned(),
            Some(u.id),
            NodeRole::Assistant,
            String::new(),
            Some(
                json!({
                    "tool_calls": [{ "call_id": call_id, "name": "read", "arguments_json": "{}" }]
                })
                .to_string(),
            ),
        )?;
        let tool = storage.append_node(
            tid.to_owned(),
            Some(a.id),
            NodeRole::Tool,
            format!("chunk-{idx} ").repeat(tool_repeat),
            Some(
                json!({
                    "tool_result": { "call_id": call_id, "name": "read", "is_error": false }
                })
                .to_string(),
            ),
        )?;
        let reply = storage.append_node(
            tid.to_owned(),
            Some(tool.id.clone()),
            NodeRole::Assistant,
            format!("Finished turn {idx}"),
            None,
        )?;
        Ok((tool, reply))
    }

    #[test]
    fn single_shot_prune_preserves_tool_pairing_and_stops_at_target_budget()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prune_budget.sqlite"))?;
        let thread = storage.create_thread(None, "Long chat", ThreadMode::Act, None, None)?;
        let (tool1, r1) = append_tool_turn(&storage, &thread.id, None, 1, 250)?;
        let (tool2, r2) = append_tool_turn(&storage, &thread.id, Some(r1.id), 2, 250)?;
        let (tool3, r3) = append_tool_turn(&storage, &thread.id, Some(r2.id), 3, 250)?;

        let before = crate::context_breakdown::branch_context_breakdown(
            &storage,
            None,
            &thread.id,
            &r3.id,
            "",
            &|_| None,
        )?;
        // Target budget allows masking only tool1 (not tool2), keeping turn 3 intact.
        let target = before.total_sent().saturating_sub(200);
        let res = prune_thread_context(&storage, None, &thread.id, 1, Some(target), &|_| None)?;

        assert!(res.pruned);
        assert!(res.reached_target);
        assert!(res.tokens_after <= target);
        assert_eq!(res.masked_tool_count, 1);
        assert_eq!(res.excluded_node_count, 0);
        assert_eq!(res.handoff_summary, None);

        let masked = load_masked_tools(&storage, &thread.id)?;
        assert_eq!(masked, vec![tool1.id.clone()]);
        assert!(!masked.contains(&tool2.id));
        assert!(!masked.contains(&tool3.id));

        // Immutable SQLite DAG history stays 100% intact.
        let raw_tool1 = storage
            .get_node(&thread.id, &tool1.id)?
            .ok_or("raw tool1")?;
        assert!(raw_tool1.content.starts_with("chunk-1 "));

        // Projected history preserves tool_result call_id/name/is_error pairing.
        let projected =
            crate::turn_context::project_turn_history(&storage, &thread.id, &r3.id, true)?;
        let proj_tool1 = projected
            .iter()
            .find(|n| n.id == tool1.id)
            .ok_or("projected tool1")?;
        let meta =
            crate::replay_policy::parse_turn_wire_meta(proj_tool1.provider_meta_json.as_deref());
        let tr = meta.tool_result.ok_or("tool_result preserved")?;
        assert_eq!(tr.call_id, "call-1");
        assert_eq!(tr.name, "read");
        assert!(!tr.is_error);
        Ok(())
    }

    #[test]
    fn single_shot_prune_excludes_older_turns_and_returns_handoff_when_over_budget()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prune_handoff.sqlite"))?;
        let thread = storage.create_thread(None, "Deep dive", ThreadMode::Act, None, None)?;
        let u1 = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "older context ".repeat(180),
            None,
        )?;
        let a1 = storage.append_node(
            thread.id.clone(),
            Some(u1.id.clone()),
            NodeRole::Assistant,
            "older answer ".repeat(180),
            None,
        )?;
        let u2 = storage.append_node(
            thread.id.clone(),
            Some(a1.id.clone()),
            NodeRole::User,
            "recent question ".repeat(120),
            None,
        )?;
        let _a2 = storage.append_node(
            thread.id.clone(),
            Some(u2.id),
            NodeRole::Assistant,
            "recent answer ".repeat(120),
            None,
        )?;

        // Impossibly tight budget forces turn exclusion AND handoff summary fallback.
        let res = prune_thread_context(&storage, None, &thread.id, 1, Some(10), &|_| None)?;

        assert!(res.pruned);
        assert!(!res.reached_target);
        assert!(res.tokens_after < res.tokens_before);
        assert_eq!(res.excluded_node_count, 2);
        let excluded = crate::context_exclusion::load(&storage, &thread.id)?;
        assert!(excluded.contains(&u1.id));
        assert!(excluded.contains(&a1.id));
        let summary = res.handoff_summary.ok_or("handoff summary")?;
        assert!(summary.contains("Deep dive"));
        assert!(summary.contains("recent question"));
        Ok(())
    }
}
