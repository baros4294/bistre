//! Web sources of a chat's replies, aggregated from both provider-native grounding metadata
//! and built-in `web_fetch`/`web_search` tool calls across each turn.

use std::collections::HashMap;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use serde::Deserialize;
use serde_json::value::RawValue;

use crate::InProcessEngine;
use crate::context::grounding::{
    GROUNDING_META_VERSION, GroundingSource, MAX_SOURCES_PER_TURN, bind_sources_to_reply_lines,
    extract_markdown_link_sources, extract_sources_from_tool_call, merge_sources,
};
use crate::context::parsed_history::{from_json_lenient, lenient_opt, lenient_or_default};
use crate::replay_policy::{StoredToolCall, StoredToolResult};

/// The sources one reply used.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct NodeGrounding {
    pub node_id: String,
    pub sources: Vec<GroundingSource>,
}

/// Subset of `provider_meta_json` needed for grounding aggregation, parsed in one pass.
#[derive(Debug, Default, Deserialize)]
pub(crate) struct GroundingNodeMeta {
    #[serde(default, deserialize_with = "lenient_or_default")]
    pub(crate) tool_calls: Vec<StoredToolCall>,
    #[serde(default, deserialize_with = "lenient_opt")]
    pub(crate) tool_result: Option<StoredToolResult>,
    #[serde(default, deserialize_with = "decode_grounding_field")]
    pub(crate) grounding: Vec<GroundingSource>,
}

#[derive(Deserialize)]
struct WireGroundingSource {
    #[serde(default, deserialize_with = "lenient_or_default")]
    url: String,
    #[serde(default, deserialize_with = "lenient_or_default")]
    title: String,
    #[serde(default, deserialize_with = "lenient_opt")]
    cited_text: Option<String>,
}

#[derive(Deserialize)]
struct WireGroundingPayload<'a> {
    #[serde(default)]
    v: Option<u64>,
    #[serde(default, borrow)]
    sources: Vec<&'a RawValue>,
}

fn decode_grounding_field<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Vec<GroundingSource>, D::Error> {
    let raw: &'de RawValue = Deserialize::deserialize(deserializer)?;
    let Ok(payload) = serde_json::from_str::<WireGroundingPayload<'_>>(raw.get()) else {
        return Ok(Vec::new());
    };
    if payload.v != Some(GROUNDING_META_VERSION) {
        return Ok(Vec::new());
    }
    Ok(payload
        .sources
        .into_iter()
        .filter_map(|item| {
            serde_json::from_str::<WireGroundingSource>(item.get()).map_or(None, |src| {
                GroundingSource::parse(&src.url, &src.title, src.cited_text.as_deref())
            })
        })
        .take(MAX_SOURCES_PER_TURN)
        .collect())
}

/// Parses `tool_calls`, `tool_result`, and `grounding` in one pass with zero `Value` DOM
/// allocation, skipping JSON parsing when `meta_json` is empty or lacks those keys.
#[must_use]
pub(crate) fn parse_grounding_node_meta_with_hook(
    meta_json: Option<&str>,
    on_parse: impl FnOnce(),
) -> GroundingNodeMeta {
    let Some(trimmed) = meta_json.map(str::trim).filter(|s| {
        !s.is_empty()
            && (s.contains("\"tool_calls\"")
                || s.contains("\"tool_result\"")
                || s.contains("\"grounding\""))
    }) else {
        return GroundingNodeMeta::default();
    };
    on_parse();
    from_json_lenient(trimmed)
}

pub(crate) fn aggregate_grounding_nodes_with_counter(
    nodes: Vec<NodeRecord>,
    mut on_parse: impl FnMut(),
) -> Vec<NodeGrounding> {
    let mut out = Vec::new();
    let mut pending_calls: HashMap<String, String> = HashMap::new();
    let mut pending_tool_sources: Vec<GroundingSource> = Vec::new();
    let mut used_web_tools = false;

    for node in nodes {
        if matches!(
            node.role,
            NodeRole::User | NodeRole::CompactionSummary | NodeRole::System
        ) {
            pending_calls.clear();
            pending_tool_sources.clear();
            used_web_tools = false;
            continue;
        }
        let meta =
            parse_grounding_node_meta_with_hook(node.provider_meta_json.as_deref(), &mut on_parse);
        if node.role == NodeRole::Tool {
            if let Some(res) = meta.tool_result
                && matches!(res.name.as_str(), "web_fetch" | "web_search")
            {
                used_web_tools = true;
                let args_json = pending_calls.get(&res.call_id).map_or("{}", String::as_str);
                merge_sources(
                    &mut pending_tool_sources,
                    extract_sources_from_tool_call(&res.name, args_json, &node.content),
                );
            }
            continue;
        }
        for call in &meta.tool_calls {
            pending_calls.insert(call.call_id.clone(), call.arguments_json.clone());
        }
        let mut sources = meta.grounding;
        let is_final_step = meta.tool_calls.is_empty() || !node.content.trim().is_empty();
        if is_final_step && !pending_tool_sources.is_empty() {
            merge_sources(&mut sources, core::mem::take(&mut pending_tool_sources));
        }
        if is_final_step && used_web_tools {
            merge_sources(&mut sources, extract_markdown_link_sources(&node.content));
            used_web_tools = false;
        }
        if !sources.is_empty() {
            bind_sources_to_reply_lines(&mut sources, &node.content);
            out.push(NodeGrounding {
                node_id: node.id,
                sources,
            });
        }
    }
    out
}

impl InProcessEngine {
    /// Every reply in `thread_id` that used web sources (provider-native citations plus
    /// built-in `web_fetch` and `web_search` tool results), oldest first.
    pub(crate) async fn list_thread_grounding_inner(
        &self,
        thread_id: String,
    ) -> BistreResult<Vec<NodeGrounding>> {
        crate::off_worker::off_worker(&self.storage, move |s| {
            let nodes = s.list_grounding_candidate_nodes(&thread_id)?;
            Ok(aggregate_grounding_nodes_with_counter(nodes, || {}))
        })
        .await
    }
}
