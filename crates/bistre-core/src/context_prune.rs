//! Conditional Tier-2 model-initiated reversible context pruning (`context_prune`, Spec 04).
//!
//! Offered only when context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`] (30%) so short chats
//! incur zero schema tokens. All operations preserve 100% of immutable SQLite DAG history:
//! - `mask`: records reversible exclusions on noisy `NodeRole::Tool` nodes.
//! - `fold`: commits a reversible `NodeRole::CompactionSummary` node with the model's own
//!   subtask summary plus engine-enforced provenance pointers (0 extra LLM calls, 1-tap undo).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ThreadMode, ToolRiskTier, TrustPreset,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::compaction::{DEFAULT_KEEP_RECENT_TOKENS, create_hierarchical_compaction};
use crate::tools::ToolExecutionOutput;

/// Tool name exposed conditionally once context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`].
pub(crate) const CONTEXT_PRUNE: &str = "context_prune";
/// Context fill percentage at which `context_prune` becomes available.
pub(crate) const CONTEXT_PRUNE_OFFER_PERCENT: u64 = 30;
/// Maximum node IDs accepted in one `mask` call.
const MAX_MASK_IDS: usize = 64;
/// Maximum summary characters accepted in one `fold` call.
const MAX_FOLD_SUMMARY_CHARS: usize = 16_000;

/// Adds `context_prune` in alphabetical order when tools are active outside Write mode and
/// context fill is at least [`CONTEXT_PRUNE_OFFER_PERCENT`] (or `already_offered` freezes the
/// tool epoch for prompt-cache stability).
pub(crate) fn offer(
    catalog: &mut ActiveToolCatalog,
    mode: ThreadMode,
    estimated_tokens: u64,
    context_window: Option<u64>,
    already_offered: bool,
) -> bool {
    if catalog.trust_preset == TrustPreset::Off
        || mode == ThreadMode::Write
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
    let at = catalog
        .canonical_schemas
        .partition_point(|s| s.get("name").and_then(Value::as_str) < Some(CONTEXT_PRUNE));
    catalog.canonical_schemas.insert(at, schema());
    true
}

fn schema() -> Value {
    json!({
        "name": CONTEXT_PRUNE,
        "description": "Reversibly shrink working context at subtask boundaries: `mask` drops stale tool outputs by node_id, `fold` replaces older turns with your summary while preserving full history for recall.",
        "parameters": {
            "type": "object",
            "properties": {
                "action": { "type": "string", "enum": ["mask", "fold"] },
                "node_ids": { "type": "array", "items": { "type": "string" } },
                "summary": { "type": "string" },
                "keep_recent_tokens": { "type": "integer" }
            },
            "required": ["action"]
        }
    })
}

/// Dispatches `context_prune` (`mask` or `fold`) against `thread_id`.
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
        "fold" => dispatch_fold(storage, thread_id, args),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_prune_action",
        )),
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
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "node_ids"))?;
    let mut masked = 0_usize;
    for id in raw_ids.iter().filter_map(Value::as_str).map(str::trim) {
        if id.is_empty() {
            continue;
        }
        if crate::context_exclusion::set(storage, thread_id, id, true).is_ok() {
            masked += 1;
        }
    }
    Ok(ToolExecutionOutput {
        tool_name: CONTEXT_PRUNE.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("masked {masked} messages"),
        output_text: format!(
            "Masked {masked} messages reversibly from active context (originals stay saved)."
        ),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

fn dispatch_fold(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let summary = args
        .get("summary")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.chars().count() <= MAX_FOLD_SUMMARY_CHARS)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "summary"))?;
    let keep_tokens = args
        .get("keep_recent_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_KEEP_RECENT_TOKENS)
        .clamp(2_000, 32_000);
    let head = storage
        .get_thread(thread_id)?
        .and_then(|t| t.active_head_node_id)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_messages"))?;
    let branch = storage.list_branch(thread_id, &head)?;
    let node =
        create_hierarchical_compaction(storage, thread_id, &branch, keep_tokens, Some(summary))?;
    Ok(ToolExecutionOutput {
        tool_name: CONTEXT_PRUNE.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("folded context ({})", node.id),
        output_text: format!(
            "Context folded into reversible summary {}. Earlier messages remain searchable via `history_search` and `history_open`.",
            node.id
        ),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::NodeRole;

    #[test]
    fn context_prune_is_absent_below_threshold_and_offered_at_30_percent() {
        let mut cat = ActiveToolCatalog {
            trust_preset: TrustPreset::GuidedCraft,
            ..ActiveToolCatalog::default()
        };
        assert!(!offer(
            &mut cat,
            ThreadMode::Code,
            20_000,
            Some(100_000),
            false
        ));
        assert_eq!(cat.canonical_schemas, [] as [Value; 0]);

        assert!(offer(
            &mut cat,
            ThreadMode::Code,
            30_000,
            Some(100_000),
            false
        ));
        assert_eq!(cat.canonical_schemas.len(), 1);
        assert_eq!(cat.canonical_schemas[0]["name"], CONTEXT_PRUNE);

        // Write mode never gets context_prune.
        let mut write_cat = ActiveToolCatalog {
            trust_preset: TrustPreset::GuidedCraft,
            ..ActiveToolCatalog::default()
        };
        assert!(!offer(
            &mut write_cat,
            ThreadMode::Write,
            50_000,
            Some(100_000),
            false
        ));
    }

    #[test]
    fn fold_creates_reversible_hierarchical_summary() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cp.sqlite"))?;
        let thread = storage.create_thread(None, "t", ThreadMode::Code, None, None)?;
        let mut parent = None;
        for i in 0..8 {
            let u = storage.append_node(
                thread.id.clone(),
                parent,
                NodeRole::User,
                format!("Task step {i}: {}", "details ".repeat(300)),
                None,
            )?;
            let a = storage.append_node(
                thread.id.clone(),
                Some(u.id),
                NodeRole::Assistant,
                format!("Completed step {i}: {}", "result ".repeat(300)),
                None,
            )?;
            parent = Some(a.id);
        }
        let out = dispatch(
            &storage,
            &thread.id,
            &json!({
                "action": "fold",
                "summary": "Completed steps 0-5 cleanly.",
                "keep_recent_tokens": 2500
            }),
        )?;
        assert!(out.ok);
        let nodes = storage.list_nodes(&thread.id)?;
        let summary_node = nodes
            .iter()
            .find(|n| n.role == NodeRole::CompactionSummary)
            .ok_or("missing summary node")?;
        assert!(
            summary_node
                .content
                .contains("Completed steps 0-5 cleanly.")
        );
        assert!(summary_node.content.contains("history_search"));
        crate::compaction::undo_compaction(&storage, &thread.id, &summary_node.id)?;
        assert!(
            storage
                .list_nodes(&thread.id)?
                .iter()
                .all(|n| n.role != NodeRole::CompactionSummary)
        );
        Ok(())
    }
}
