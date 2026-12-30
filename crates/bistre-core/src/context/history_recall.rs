//! Lossless recall after compaction: a summary stands in for earlier messages in the prompt,
//! but every message stays saved. Two read-only tools let the model search the condensed
//! messages (`history_search`) and open any saved message of the branch in full
//! (`history_open`), so nothing a summary left out is lost (Spec 04, ADR-0005).

use bistre_protocol::ThinDeserialize;
use std::sync::LazyLock;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord, TrustPreset};
use bistre_storage::StorageHandle;
use serde::Deserialize;
use serde_json::Value;

use super::history_recall_search::{format_recalled_snippet, search, unwrap_tool_content};
use crate::{
    agent_tools::{ActiveToolCatalog, ToolPermission, WireFunctionDef},
    tools::ToolExecutionOutput,
};

/// Searches the messages the latest summary condensed.
pub(crate) const SEARCH: &str = "history_search";
/// Opens one saved message of the branch in full, in parts.
pub(crate) const OPEN: &str = "history_open";

pub(super) const MAX_QUERY_CHARS: usize = 200;
pub(super) const MAX_MATCHES: usize = 20;
pub(super) const SNIPPET_CHARS: usize = 240;
const MAX_OPEN_CHARS: usize = 8_000;
pub(super) const MAX_STEP_LABEL_CHARS: usize = 80;

/// Returns `true` when `node` represents condensed, folded, spilled, or masked history.
#[must_use]
pub(crate) fn is_condensed_node(n: &NodeRecord) -> bool {
    let is_fold_meta = n.provider_meta_json.as_deref().is_some_and(|raw| {
        crate::context::parsed_history::json_has_true_bool_flag(raw, "branch_fold")
    });
    is_fold_meta
        || n.content.contains("[Folded ")
        || n.content.contains("[tool output masked;")
        || n.content.contains("[tool output spilled:")
        || n.content.contains("[omitted")
        || n.content.contains("[masked")
        || n.content.contains("[trimmed")
}

/// Returns `true` when any node in `history` is condensed, folded, spilled, or masked.
#[must_use]
pub(crate) fn has_condensed_history(history: &[NodeRecord]) -> bool {
    history.iter().any(is_condensed_node)
}

/// Adds both tools strictly at the deterministic tail of `canonical_schemas` whenever
/// any message in `history` is condensed, masked, compacted, or trimmed and tools are on.
pub(crate) fn offer(catalog: &mut ActiveToolCatalog, history: &[NodeRecord]) {
    if catalog.trust_preset == TrustPreset::Off || !has_condensed_history(history) {
        return;
    }
    for (name, schema) in [(OPEN, open_schema()), (SEARCH, search_schema())] {
        if catalog.permissions.get(name) == Some(&ToolPermission::Off)
            || catalog
                .canonical_schemas
                .iter()
                .any(|s| s.name.as_ref() == name)
        {
            continue;
        }
        catalog.canonical_schemas.push(schema);
    }
}

static HISTORY_SEARCH_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    let desc = format!(
        "Search earlier messages of this chat and scoped saved memory notes via unified hybrid ranking. Defaults strictly to this chat and its scoped memory; set cross_thread=true to recall non-private chats in the same workspace, or include_memories=false to exclude memory notes. Returns up to {MAX_MATCHES} ranked matches with message ids for {OPEN}."
    );
    crate::tools::parse_tool_def(
        SEARCH,
        &desc,
        r#"{"type":"object","properties":{"query":{"type":"string","description":"Words to find."},"cross_thread":{"type":"boolean","description":"Optional explicit opt-in to search other non-private chats in the same workspace (default false)."},"include_memories":{"type":"boolean","description":"Include scoped persistent memory notes in hybrid results (default true)."}},"required":["query"]}"#,
    )
});

static HISTORY_OPEN_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    let desc = format!(
        "Open one saved message of this chat in full by its id (from {SEARCH}). Long messages come in parts of {MAX_OPEN_CHARS} characters; pass the offset the last part names to read on."
    );
    crate::tools::parse_tool_def(
        OPEN,
        &desc,
        r#"{"type":"object","properties":{"id":{"type":"string"},"offset":{"type":"integer","minimum":0}},"required":["id"]}"#,
    )
});

fn search_schema() -> WireFunctionDef {
    HISTORY_SEARCH_SCHEMA.clone()
}

fn open_schema() -> WireFunctionDef {
    HISTORY_OPEN_SCHEMA.clone()
}

/// Runs `history_search` or `history_open` on the chat's active branch.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (branch, pin, workspace_id, excluded) = active_branch(storage, thread_id)?;
    let (summary, output_text) = match tool_name {
        SEARCH => search(
            storage,
            thread_id,
            &workspace_id,
            &branch,
            pin.as_deref(),
            &excluded,
            args,
        )?,
        OPEN => open(&branch, pin.as_deref(), args)?,
        _ => {
            return Err(crate::tool_spill::err_invalid("unknown_tool"));
        }
    };
    Ok(ToolExecutionOutput::readonly(tool_name, summary, output_text).already_framed())
}

type ActiveBranchContext = (
    Vec<NodeRecord>,
    Option<String>,
    String,
    std::collections::HashSet<String>,
);

/// The branch ending at the chat's active head (a run's tool results extend it), filtered for
/// user-excluded messages (fail closed), the context-start pin, and the thread workspace ID.
fn active_branch(storage: &StorageHandle, thread_id: &str) -> BistreResult<ActiveBranchContext> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| crate::tool_spill::err_not_found("no_messages"))?;
    let head = thread
        .active_head_node_id
        .ok_or_else(|| crate::tool_spill::err_not_found("no_messages"))?;
    let workspace_id = thread.workspace_id;
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    let raw_branch = if let Ok(head_id) = bistre_protocol::NodeId::parse(&head) {
        let dag = storage.load_thread_dag(thread_id)?;
        if dag.get(&head_id).is_some() {
            let unfolded = bistre_protocol::dag::unfold_branch(&dag, &head_id)?;
            bistre_protocol::dag::project_dag_nodes_to_records(&unfolded)
        } else {
            storage.list_branch(thread_id, &head)?
        }
    } else {
        storage.list_branch(thread_id, &head)?
    };
    let branch = crate::context_exclusion::apply(raw_branch, &excluded);
    let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    Ok((branch, pin, workspace_id, excluded.into_iter().collect()))
}

enum RawOffset {
    Valid(u64),
    Invalid,
}

impl<'de> Deserialize<'de> for RawOffset {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawOffsetVisitor;

        impl<'de> serde::de::Visitor<'de> for RawOffsetVisitor {
            type Value = RawOffset;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON offset value")
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(RawOffset::Valid(v))
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(u64::try_from(v).map_or(RawOffset::Invalid, RawOffset::Valid))
            }

            fn visit_u128<E: serde::de::Error>(self, v: u128) -> Result<Self::Value, E> {
                Ok(u64::try_from(v).map_or(RawOffset::Invalid, RawOffset::Valid))
            }

            fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_bytes<E: serde::de::Error>(self, _: &[u8]) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_some<D: serde::Deserializer<'de>>(
                self,
                deserializer: D,
            ) -> Result<Self::Value, D::Error> {
                deserializer.deserialize_any(self)
            }

            fn visit_newtype_struct<D: serde::Deserializer<'de>>(
                self,
                deserializer: D,
            ) -> Result<Self::Value, D::Error> {
                deserializer.deserialize_any(self)
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(RawOffset::Invalid)
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(RawOffset::Invalid)
            }
        }

        deserializer.deserialize_any(RawOffsetVisitor)
    }
}

#[derive(ThinDeserialize)]
struct HistoryOpenArgs<'a> {
    id: &'a str,
    #[thin_serde(default)]
    offset: Option<RawOffset>,
}

fn open(branch: &[NodeRecord], pin: Option<&str>, args: &Value) -> BistreResult<(String, String)> {
    let parsed = HistoryOpenArgs::deserialize(args)
        .map_err(|_| BistreError::new(DiagnosticKey::InvalidInput))?;
    let start = pin
        .and_then(|p| branch.iter().position(|n| n.id == p))
        .unwrap_or(0);
    let node = branch
        .get(start..)
        .unwrap_or_default()
        .iter()
        .find(|n| n.id == parsed.id)
        .ok_or_else(|| crate::tool_spill::err_not_found("not_in_chat"))?;
    let bad_offset = || crate::tool_spill::err_invalid("bad_offset");
    let offset = match parsed.offset {
        None => 0,
        Some(RawOffset::Valid(v)) => usize::try_from(v).map_err(|_| bad_offset())?,
        Some(RawOffset::Invalid) => return Err(bad_offset()),
    };
    let (tool_source, plain) = unwrap_tool_content(node);
    let total = plain.chars().count();
    if offset > total || (offset == total && offset > 0) {
        return Err(crate::tool_spill::err_invalid("offset_past_end"));
    }
    let slice: String = plain.chars().skip(offset).take(MAX_OPEN_CHARS).collect();
    let mut part = format_recalled_snippet(tool_source.as_deref(), &slice);
    let next = offset.saturating_add(MAX_OPEN_CHARS);
    if next < total {
        part = format!(
            "{part}\n\n[{} more characters; call {OPEN} with \"offset\": {next}]",
            total - next
        );
    }
    let label = plain
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or_default()
        .chars()
        .take(MAX_STEP_LABEL_CHARS)
        .collect();
    Ok((label, part))
}

#[cfg(test)]
use bistre_protocol::NodeRole;
#[cfg(test)]
#[path = "../tests/history_recall_tests.rs"]
mod tests;
