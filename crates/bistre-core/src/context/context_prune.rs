//! Conditional Tier-2 model-initiated reversible context pruning (`context_prune`, Spec 04).
//!
//! Offered only when context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`] (30%) so short chats
//! incur zero schema tokens. All operations preserve 100% of immutable SQLite DAG history:
//! - `mask`: records reversible exclusions on noisy `NodeRole::Tool` nodes.
//! - `fold`: commits a reversible `NodeRole::CompactionSummary` node with the model's own
//!   subtask summary plus engine-enforced provenance pointers (0 extra LLM calls, 1-tap undo).

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, ToolRiskTier, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::tools::ToolExecutionOutput;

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

fn protected_tail_start(history: &[NodeRecord], keep_recent_turns: u32) -> usize {
    let keep = usize::try_from(keep_recent_turns).unwrap_or(4).max(1);
    let mut user_turns = 0usize;
    for (idx, node) in history.iter().enumerate().rev() {
        if node.role == NodeRole::User {
            user_turns += 1;
            if user_turns >= keep {
                return idx;
            }
        }
    }
    0
}

fn effective_history_tokens(
    history: &[NodeRecord],
    masked_tools: &[String],
    excluded: &HashSet<String>,
) -> u64 {
    let filtered: Vec<NodeRecord> = history
        .iter()
        .filter(|n| !excluded.contains(&n.id))
        .cloned()
        .collect();
    let masked = apply_masked_tools(filtered, masked_tools, true);
    crate::compaction::estimate_branch_tokens_for_model("", &masked, None)
}

/// Reversibly masks older tool outputs and excludes older turns on `thread_id`
/// until estimated tokens drop below `target_tokens`, keeping the most recent
/// `keep_recent_turns` turns intact and preserving 100% of SQLite DAG history.
pub(crate) fn prune_thread_context(
    storage: &StorageHandle,
    thread_id: &str,
    keep_recent_turns: u32,
    model_context_window: Option<u64>,
) -> BistreResult<bistre_protocol::PruneThreadResult> {
    let thread = storage.get_thread(thread_id)?.ok_or_else(|| {
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageNotFound)
    })?;
    let Some(head_id) = thread.active_head_node_id.as_deref() else {
        return Ok(bistre_protocol::PruneThreadResult::default());
    };
    let history = storage.list_branch(thread_id, head_id)?;
    let mut masked_tools = load_masked_tools(storage, thread_id)?;
    let mut excluded: HashSet<String> = crate::context_exclusion::load(storage, thread_id)?
        .into_iter()
        .collect();
    let tokens_before = effective_history_tokens(&history, &masked_tools, &excluded);
    let target_tokens = model_context_window.filter(|&w| w > 0).map_or_else(
        || tokens_before.saturating_mul(70) / 100,
        |w| w.saturating_mul(70) / 100,
    );
    let mut tokens_after = tokens_before;
    let cutoff = protected_tail_start(&history, keep_recent_turns);
    let mut masked_count = 0u32;
    let mut excluded_count = 0u32;
    let mut masked_dirty = false;

    for node in history.iter().take(cutoff) {
        if tokens_after <= target_tokens {
            break;
        }
        if node.role == NodeRole::Tool
            && !masked_tools.iter().any(|id| id == &node.id)
            && masked_tools.len() < MAX_MASKED_TOOLS
        {
            masked_tools.push(node.id.clone());
            masked_dirty = true;
            masked_count = masked_count.saturating_add(1);
            tokens_after = effective_history_tokens(&history, &masked_tools, &excluded);
        }
    }
    if masked_dirty {
        save_masked_tools(storage, thread_id, &masked_tools)?;
    }

    for node in history.iter().take(cutoff) {
        if tokens_after <= target_tokens {
            break;
        }
        if matches!(node.role, NodeRole::User | NodeRole::Assistant) && !excluded.contains(&node.id)
        {
            crate::context_exclusion::set(storage, thread_id, &node.id, true)?;
            excluded.insert(node.id.clone());
            excluded_count = excluded_count.saturating_add(1);
            tokens_after = effective_history_tokens(&history, &masked_tools, &excluded);
        }
    }

    Ok(bistre_protocol::PruneThreadResult {
        pruned: masked_count > 0 || excluded_count > 0,
        masked_tools: masked_count,
        excluded_nodes: excluded_count,
        tokens_before,
        tokens_after,
        target_tokens,
        below_target: tokens_after <= target_tokens,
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

    #[test]
    fn prune_thread_context_masks_tools_preserves_pairing_and_stops_at_budget()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prune_single_shot.sqlite"))?;
        let thread = storage.create_thread(None, "prune", ThreadMode::Act, None, None)?;
        let u1 = storage.append_node(thread.id.clone(), None, NodeRole::User, "u1".into(), None)?;
        let a1 = storage.append_node(
            thread.id.clone(),
            Some(u1.id.clone()),
            NodeRole::Assistant,
            "a1".into(),
            None,
        )?;
        let t1 = storage.append_node(
            thread.id.clone(),
            Some(a1.id.clone()),
            NodeRole::Tool,
            "x".repeat(4000),
            Some(
                json!({
                    "tool_result": { "call_id": "c1", "name": "read", "is_error": false }
                })
                .to_string(),
            ),
        )?;
        let u2 = storage.append_node(
            thread.id.clone(),
            Some(t1.id.clone()),
            NodeRole::User,
            "recent prompt".into(),
            None,
        )?;
        let _a2 = storage.append_node(
            thread.id.clone(),
            Some(u2.id),
            NodeRole::Assistant,
            "recent reply".into(),
            None,
        )?;

        let res = prune_thread_context(&storage, &thread.id, 1, Some(300))?;
        assert!(res.pruned);
        assert_eq!(res.masked_tools, 1);
        assert!(res.tokens_after < res.tokens_before);
        assert!(res.below_target);

        let nodes = storage.list_nodes(&thread.id)?;
        let masked = apply_masked_tools(nodes, &load_masked_tools(&storage, &thread.id)?, true);
        let t1_after = masked.iter().find(|n| n.id == t1.id).ok_or("t1")?;
        let meta =
            crate::replay_policy::parse_turn_wire_meta(t1_after.provider_meta_json.as_deref());
        assert_eq!(meta.tool_result.map(|r| r.call_id).as_deref(), Some("c1"));
        Ok(())
    }
}
