//! Web sources of a chat's replies, aggregated from both provider-native grounding metadata
//! and built-in `web_fetch`/`web_search` tool calls across each turn.

use std::borrow::Cow;
use std::collections::HashMap;
use std::fmt;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use serde::Deserialize;
use serde::de::{Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::value::RawValue;

use crate::InProcessEngine;
use crate::context::grounding::{
    GROUNDING_META_VERSION, GroundingSource, MAX_SOURCES_PER_TURN, bind_sources_to_reply_lines,
    extract_markdown_link_sources, extract_sources_from_tool_call, merge_sources,
};
use crate::context::parsed_history::next_decoded;
use crate::replay_policy::{StoredToolCall, StoredToolResult};

/// The sources one reply used.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct NodeGrounding {
    pub node_id: String,
    pub sources: Vec<GroundingSource>,
}

/// Subset of `provider_meta_json` needed for grounding aggregation, parsed in one pass.
#[derive(Debug, Default)]
pub(crate) struct GroundingNodeMeta {
    pub(crate) tool_calls: Vec<StoredToolCall>,
    pub(crate) tool_result: Option<StoredToolResult>,
    pub(crate) grounding: Vec<GroundingSource>,
}

fn opt_string<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    let raw: &'de RawValue = Deserialize::deserialize(deserializer)?;
    Ok(match serde_json::from_str::<String>(raw.get()) {
        Ok(s) => Some(s),
        Err(_) => None,
    })
}

#[derive(Deserialize)]
struct WireGroundingSource {
    #[serde(default, deserialize_with = "opt_string")]
    url: Option<String>,
    #[serde(default, deserialize_with = "opt_string")]
    title: Option<String>,
    #[serde(default, deserialize_with = "opt_string")]
    cited_text: Option<String>,
}

#[derive(Deserialize)]
struct WireGroundingPayload<'a> {
    #[serde(default)]
    v: Option<u64>,
    #[serde(default, borrow)]
    sources: Vec<&'a RawValue>,
}

fn decode_grounding_payload<'de, A: MapAccess<'de>>(
    map: &mut A,
) -> Result<Vec<GroundingSource>, A::Error> {
    let raw: &'de RawValue = map.next_value()?;
    let Ok(payload) = serde_json::from_str::<WireGroundingPayload<'de>>(raw.get()) else {
        return Ok(Vec::new());
    };
    if payload.v != Some(GROUNDING_META_VERSION) {
        return Ok(Vec::new());
    }
    Ok(payload
        .sources
        .into_iter()
        .filter_map(|item| {
            let Ok(src) = serde_json::from_str::<WireGroundingSource>(item.get()) else {
                return None;
            };
            GroundingSource::parse(
                src.url.as_deref().unwrap_or(""),
                src.title.as_deref().unwrap_or(""),
                src.cited_text.as_deref(),
            )
        })
        .take(MAX_SOURCES_PER_TURN)
        .collect())
}

struct LenientGroundingNodeMeta(GroundingNodeMeta);

impl<'de> Deserialize<'de> for LenientGroundingNodeMeta {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MetaMapVisitor;
        impl<'de> Visitor<'de> for MetaMapVisitor {
            type Value = LenientGroundingNodeMeta;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object of grounding node metadata")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = GroundingNodeMeta::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "tool_calls" => {
                            out.tool_calls = next_decoded(&mut map)?.unwrap_or_default()
                        }
                        "tool_result" => out.tool_result = next_decoded(&mut map)?,
                        "grounding" => out.grounding = decode_grounding_payload(&mut map)?,
                        _ => {
                            let _ignored: IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(LenientGroundingNodeMeta(out))
            }
        }
        deserializer.deserialize_map(MetaMapVisitor)
    }
}

/// Parses `tool_calls`, `tool_result`, and `grounding` in one pass with zero `Value` DOM
/// allocation, skipping JSON parsing when `meta_json` is empty or lacks those keys.
#[must_use]
pub(crate) fn parse_grounding_node_meta_with_hook(
    meta_json: Option<&str>,
    on_parse: impl FnOnce(),
) -> GroundingNodeMeta {
    let Some(raw) = meta_json else {
        return GroundingNodeMeta::default();
    };
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || (!trimmed.contains("\"tool_calls\"")
            && !trimmed.contains("\"tool_result\"")
            && !trimmed.contains("\"grounding\""))
    {
        return GroundingNodeMeta::default();
    }
    on_parse();
    match serde_json::from_str::<LenientGroundingNodeMeta>(trimmed) {
        Ok(lenient) => lenient.0,
        Err(_) => GroundingNodeMeta::default(),
    }
}

pub(crate) fn aggregate_grounding_nodes(nodes: Vec<NodeRecord>) -> Vec<NodeGrounding> {
    aggregate_grounding_nodes_with_counter(nodes, || {})
}

pub(crate) fn aggregate_grounding_nodes_with_counter(
    nodes: Vec<NodeRecord>,
    mut on_parse: impl FnMut(),
) -> Vec<NodeGrounding> {
    let mut out = Vec::new();
    let mut pending_calls: HashMap<String, (String, String)> = HashMap::new();
    let mut pending_tool_sources: Vec<GroundingSource> = Vec::new();
    let mut used_web_tools = false;

    for node in nodes {
        match node.role {
            NodeRole::User | NodeRole::CompactionSummary | NodeRole::System => {
                pending_calls.clear();
                pending_tool_sources.clear();
                used_web_tools = false;
            }
            NodeRole::Tool => {
                let meta =
                    parse_grounding_node_meta_with_hook(node.provider_meta_json.as_deref(), || {
                        on_parse();
                    });
                if let Some(res) = meta.tool_result
                    && matches!(res.name.as_str(), "web_fetch" | "web_search")
                {
                    used_web_tools = true;
                    let args_json = pending_calls
                        .get(&res.call_id)
                        .map_or("{}", |(_, args)| args.as_str());
                    let extracted =
                        extract_sources_from_tool_call(&res.name, args_json, &node.content);
                    merge_sources(&mut pending_tool_sources, extracted);
                }
            }
            NodeRole::Assistant => {
                let meta =
                    parse_grounding_node_meta_with_hook(node.provider_meta_json.as_deref(), || {
                        on_parse();
                    });
                for call in &meta.tool_calls {
                    pending_calls.insert(
                        call.call_id.clone(),
                        (call.name.clone(), call.arguments_json.clone()),
                    );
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
            Ok(aggregate_grounding_nodes(nodes))
        })
        .await
    }
}
