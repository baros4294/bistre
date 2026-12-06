//! Web sources of a chat's replies, aggregated from both provider-native grounding metadata
//! and built-in `web_fetch`/`web_search` tool calls across each turn.

use std::collections::HashMap;

use bistre_protocol::{BistreResult, NodeRole};

use crate::InProcessEngine;
use crate::grounding::{
    GroundingSource, bind_sources_to_reply_lines, extract_markdown_link_sources,
    extract_sources_from_tool_call, merge_sources, parse_grounding_meta,
};
use crate::replay_policy::parse_turn_wire_meta;

/// The sources one reply used.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct NodeGrounding {
    pub node_id: String,
    pub sources: Vec<GroundingSource>,
}

impl InProcessEngine {
    /// Every reply in `thread_id` that used web sources (provider-native citations plus
    /// built-in `web_fetch` and `web_search` tool results), oldest first.
    pub(crate) async fn list_thread_grounding_inner(
        &self,
        thread_id: String,
    ) -> BistreResult<Vec<NodeGrounding>> {
        crate::off_worker::off_worker(&self.storage, move |s| {
            let nodes = s.list_nodes(&thread_id)?;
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
                        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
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
                        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                        for call in &meta.tool_calls {
                            pending_calls.insert(
                                call.call_id.clone(),
                                (call.name.clone(), call.arguments_json.clone()),
                            );
                        }
                        let mut sources = parse_grounding_meta(node.provider_meta_json.as_deref());
                        let is_final_step =
                            meta.tool_calls.is_empty() || !node.content.trim().is_empty();
                        if is_final_step && !pending_tool_sources.is_empty() {
                            merge_sources(&mut sources, core::mem::take(&mut pending_tool_sources));
                        }
                        if is_final_step && used_web_tools {
                            merge_sources(
                                &mut sources,
                                extract_markdown_link_sources(&node.content),
                            );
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
            Ok(out)
        })
        .await
    }
}
