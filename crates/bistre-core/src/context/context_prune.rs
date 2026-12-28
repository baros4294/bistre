//! Conditional Tier-2 model-initiated reversible context pruning (`context_prune`, Spec 04).
//!
//! Offered only when context fill reaches [`CONTEXT_PRUNE_OFFER_PERCENT`] (30%) so short chats
//! incur zero schema tokens. All operations preserve 100% of immutable SQLite DAG history:
//! - `mask`: records reversible exclusions on noisy `NodeRole::Tool` nodes.
//! - `fold`: commits a reversible `NodeRole::CompactionSummary` node with the model's own
//!   subtask summary plus engine-enforced provenance pointers (0 extra LLM calls, 1-tap undo).

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::LazyLock;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, ToolRiskTier, TrustPreset};
use bistre_storage::StorageHandle;
use serde::Serialize;
use serde_json::Value;
use serde_json::value::RawValue;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::tools::ToolExecutionOutput;

#[path = "context_prune_recovery.rs"]
mod recovery;

pub(crate) use recovery::prune_thread_context;

/// Result of a single-shot [`prune_thread_context`] recovery pass.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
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
pub fn apply_masked_tools(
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
                    && let Some(stripped) = strip_tool_result_media_attachments(raw_meta)
                {
                    node.provider_meta_json = Some(stripped);
                }
            }
            node
        })
        .collect()
}

/// Removes `tool_result.media_attachments` without constructing a `serde_json::Value` DOM,
/// returning `None` when absent or malformed so callers leave `provider_meta_json` untouched.
fn strip_tool_result_media_attachments(raw_meta: &str) -> Option<String> {
    if !raw_meta.contains("media_attachments") && !raw_meta.contains('\\') {
        return None;
    }
    let Ok(mut top) = serde_json::from_str::<BTreeMap<Cow<'_, str>, &RawValue>>(raw_meta) else {
        return None;
    };
    let tr_raw = *top.get("tool_result")?;
    let Ok(mut tr) = serde_json::from_str::<BTreeMap<Cow<'_, str>, &RawValue>>(tr_raw.get()) else {
        return None;
    };
    tr.remove("media_attachments")?;
    let Ok(tr_reencoded) = serde_json::value::to_raw_value(&tr) else {
        return None;
    };
    top.insert(Cow::Borrowed("tool_result"), tr_reencoded.as_ref());
    match serde_json::to_string(&top) {
        Ok(encoded) => Some(encoded),
        Err(_) => None,
    }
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
        .any(|s| s.name.as_ref() == CONTEXT_PRUNE)
    {
        return true;
    }
    // Append at tail so unlocking `context_prune` mid-run never shifts earlier tool prefixes.
    catalog.canonical_schemas.push(schema());
    true
}

static CONTEXT_PRUNE_SCHEMA: LazyLock<crate::agent_tools::WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "context_prune",
        "Reversibly shrink working context: `mask` drops stale tool outputs or turns by node_id while preserving full history for recall.",
        r#"{"type":"object","properties":{"action":{"type":"string","enum":["mask"]},"node_ids":{"type":"array","items":{"type":"string"}}},"required":["action"]}"#,
    )
});

fn schema() -> crate::agent_tools::WireFunctionDef {
    CONTEXT_PRUNE_SCHEMA.clone()
}

#[derive(bistre_protocol::MapDeserialize)]
struct ContextPruneActionArgs {
    action: String,
}

#[derive(bistre_protocol::MapDeserialize)]
struct ContextPruneMaskArgs {
    node_ids: Vec<Value>,
}

enum RejectedNodeId<'a> {
    Raw(&'a Value),
    Trimmed(&'a str),
}

impl Serialize for RejectedNodeId<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Raw(val) => val.serialize(serializer),
            Self::Trimmed(id) => serializer.serialize_str(id),
        }
    }
}

#[derive(Serialize)]
struct RejectedMaskNode<'a> {
    id: RejectedNodeId<'a>,
    reason: Cow<'static, str>,
}

#[derive(Serialize)]
struct ContextPruneMaskOutput<'a> {
    masked_ids: &'a [String],
    rejected: &'a [RejectedMaskNode<'a>],
    reversible: bool,
}

/// Dispatches `context_prune` (`mask`) against `thread_id`.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let parsed: ContextPruneActionArgs = bistre_protocol::from_json_value(args)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_prune_action"))?;
    match parsed.action.trim() {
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
) -> Result<(), Cow<'static, str>> {
    match role {
        None => Err(Cow::Borrowed("not_found")),
        Some(NodeRole::Tool) => {
            if masked_tools.iter().any(|existing| existing == id) {
                Ok(())
            } else if masked_tools.len() >= MAX_MASKED_TOOLS {
                Err(Cow::Borrowed("masked_limit"))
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
                        .map_or_else(|| Cow::Borrowed(err.key.as_key()), Cow::Owned)
                })
        }
        Some(_) => Err(Cow::Borrowed("unsupported_role")),
    }
}

fn dispatch_mask(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let parsed: ContextPruneMaskArgs = bistre_protocol::from_json_value(args)
        .map_err(|_| crate::tool_spill::err_invalid("node_ids"))?;
    if parsed.node_ids.is_empty() || parsed.node_ids.len() > MAX_MASK_IDS {
        return Err(crate::tool_spill::err_invalid("node_ids"));
    }
    let lookup_ids: Vec<&str> = parsed
        .node_ids
        .iter()
        .filter_map(|raw| raw.as_str().map(str::trim).filter(|s| !s.is_empty()))
        .collect();
    let node_roles: HashMap<String, NodeRole> = storage.get_node_roles(thread_id, &lookup_ids)?;
    let mut masked_tools = load_masked_tools(storage, thread_id)?;
    let mut masked_tools_dirty = false;
    let mut masked_ids: Vec<String> = Vec::new();
    let mut rejected: Vec<RejectedMaskNode<'_>> = Vec::new();
    let mut seen_req: HashSet<&str> = HashSet::new();

    for raw in &parsed.node_ids {
        let Some(id) = raw.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
            rejected.push(RejectedMaskNode {
                id: RejectedNodeId::Raw(raw),
                reason: Cow::Borrowed("invalid_node_id"),
            });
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
            Err(reason) => rejected.push(RejectedMaskNode {
                id: RejectedNodeId::Trimmed(id),
                reason,
            }),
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
    let output_text = serde_json::to_string(&ContextPruneMaskOutput {
        masked_ids: &masked_ids,
        rejected: &rejected,
        reversible: true,
    })
    .map_err(|_| crate::tool_spill::err_internal("context_prune_encode"))?;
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

#[cfg(test)]
#[path = "context_prune_tests.rs"]
mod tests;
