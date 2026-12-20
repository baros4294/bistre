//! Single-pass parsed history sidecar, direct streaming [`ParsedTurnWireMeta`] deserialization,
//! and shared wire-history preparation helpers.

#[cfg(test)]
mod parsed_history_tests;

use std::borrow::Cow;
use std::collections::HashSet;
use std::fmt;

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect};
use serde::Deserialize;
use serde::de::{DeserializeOwned, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::value::RawValue;

use crate::replay_policy::{
    ParsedTurnWireMeta, ReplayContext, StoredToolCall, StoredToolResult, TOOL_CALL_DID_NOT_RUN,
    cross_provider_reasoning_handoff_for_node, latest_compaction_ms, made_before_compaction,
};
use crate::tool_call_ids::ToolIdPlan;
use crate::wire_history::{
    MAX_REPLAYED_IMAGE_TURNS, format_plain_tool_calls, latest_assistant_index,
};

#[cfg(test)]
std::thread_local! {
    static PARSE_TURN_WIRE_META_CALLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
pub(crate) fn reset_parse_turn_wire_meta_count() {
    PARSE_TURN_WIRE_META_CALLS.with(|c| c.set(0));
}

#[cfg(test)]
pub(crate) fn parse_turn_wire_meta_count() -> usize {
    PARSE_TURN_WIRE_META_CALLS.with(std::cell::Cell::get)
}

fn next_decoded<'de, A: MapAccess<'de>, T: DeserializeOwned>(
    map: &mut A,
) -> Result<Option<T>, A::Error> {
    let raw: &'de RawValue = map.next_value()?;
    Ok(match serde_json::from_str::<T>(raw.get()) {
        Ok(val) => Some(val),
        Err(_) => None,
    })
}

struct LenientTurnWireMeta(ParsedTurnWireMeta);

impl<'de> Deserialize<'de> for LenientTurnWireMeta {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MetaMapVisitor;
        impl<'de> Visitor<'de> for MetaMapVisitor {
            type Value = LenientTurnWireMeta;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object of turn wire metadata")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = ParsedTurnWireMeta::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "origin" => out.origin = next_decoded(&mut map)?,
                        "server_state" => out.server_state = next_decoded(&mut map)?,
                        "reasoning_blocks" => {
                            out.reasoning_blocks = next_decoded(&mut map)?.unwrap_or_default();
                        }
                        "tool_calls" => {
                            out.tool_calls = next_decoded(&mut map)?.unwrap_or_default();
                        }
                        "tool_result" => out.tool_result = next_decoded(&mut map)?,
                        "thinking_text" => {
                            out.thinking_text = next_decoded::<_, String>(&mut map)?
                                .filter(|s| !s.trim().is_empty());
                        }
                        "continuation_segments" => {
                            out.continuation_segments = next_decoded(&mut map)?.unwrap_or_default();
                        }
                        "replay_reasoning_content" => {
                            out.replay_reasoning_content = next_decoded(&mut map)?.unwrap_or(false);
                        }
                        _ => {
                            let _ignored: IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(LenientTurnWireMeta(out))
            }
        }
        deserializer.deserialize_map(MetaMapVisitor)
    }
}

/// Deserializes `ParsedTurnWireMeta` directly from `&str` without constructing a
/// `serde_json::Value` DOM or cloning subtrees.
#[must_use]
pub(crate) fn parse_turn_wire_meta_streaming(meta_json: Option<&str>) -> ParsedTurnWireMeta {
    #[cfg(test)]
    PARSE_TURN_WIRE_META_CALLS.with(|c| c.set(c.get().saturating_add(1)));

    let Some(raw) = meta_json else {
        return ParsedTurnWireMeta::default();
    };
    match serde_json::from_str::<LenientTurnWireMeta>(raw) {
        Ok(lenient) => lenient.0,
        Err(_) => ParsedTurnWireMeta::default(),
    }
}

fn parse_metas(nodes: &[NodeRecord]) -> Vec<ParsedTurnWireMeta> {
    nodes
        .iter()
        .map(|n| parse_turn_wire_meta_streaming(n.provider_meta_json.as_deref()))
        .collect()
}

/// Sidecar pairing a history slice or owned `Vec<NodeRecord>` with a parallel
/// `Vec<ParsedTurnWireMeta>` parsed once for the stage.
#[derive(Debug, Clone)]
pub(crate) struct ParsedHistory<H = Vec<NodeRecord>> {
    nodes: H,
    metas: Vec<ParsedTurnWireMeta>,
}

impl<'a> ParsedHistory<&'a [NodeRecord]> {
    #[must_use]
    pub(crate) fn from_slice(nodes: &'a [NodeRecord]) -> Self {
        let metas = parse_metas(nodes);
        Self { nodes, metas }
    }
}

impl ParsedHistory<Vec<NodeRecord>> {
    #[must_use]
    pub(crate) fn from_vec(nodes: Vec<NodeRecord>) -> Self {
        let metas = parse_metas(&nodes);
        Self { nodes, metas }
    }

    #[must_use]
    pub(crate) const fn from_parts(nodes: Vec<NodeRecord>, metas: Vec<ParsedTurnWireMeta>) -> Self {
        Self { nodes, metas }
    }

    #[must_use]
    pub(crate) fn into_parts(self) -> (Vec<NodeRecord>, Vec<ParsedTurnWireMeta>) {
        (self.nodes, self.metas)
    }

    pub(crate) fn retain_with_meta(
        &mut self,
        mut keep: impl FnMut(&NodeRecord, &ParsedTurnWireMeta) -> bool,
    ) {
        let mut next_nodes = Vec::with_capacity(self.nodes.len());
        let mut next_metas = Vec::with_capacity(self.metas.len());
        for (node, meta) in self.nodes.drain(..).zip(self.metas.drain(..)) {
            if keep(&node, &meta) {
                next_nodes.push(node);
                next_metas.push(meta);
            }
        }
        self.nodes = next_nodes;
        self.metas = next_metas;
    }
}

impl<H: AsRef<[NodeRecord]>> ParsedHistory<H> {
    #[must_use]
    pub(crate) fn nodes(&self) -> &[NodeRecord] {
        self.nodes.as_ref()
    }

    #[must_use]
    pub(crate) fn metas(&self) -> &[ParsedTurnWireMeta] {
        &self.metas
    }
}

/// Pre-parsed index of the most recent assistant turn from a different dialect, provider, or model.
#[must_use]
pub(crate) fn latest_foreign_turn_index_with_metas(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    target: &ReplayContext,
) -> Option<usize> {
    history
        .iter()
        .zip(metas)
        .enumerate()
        .rev()
        .find_map(|(idx, (node, meta))| {
            if node.role != NodeRole::Assistant {
                return None;
            }
            let orig = meta.origin.as_ref()?;
            let same_provider_gemini = target.dialect == ProviderDialect::GoogleGemini
                && orig.dialect == ProviderDialect::GoogleGemini
                && orig.provider_id == target.provider_id;
            if same_provider_gemini {
                return None;
            }
            let foreign = orig.dialect != target.dialect
                || orig.provider_id != target.provider_id
                || orig.model_id != target.model_id;
            foreign.then_some(idx)
        })
}

struct PendingToolCall {
    turn_id: String,
    thread_id: String,
    created_at_ms: i64,
    call: StoredToolCall,
}

fn flush_pending_dangling(
    out_nodes: &mut Vec<NodeRecord>,
    out_metas: &mut Vec<ParsedTurnWireMeta>,
    pending: &mut Vec<PendingToolCall>,
) {
    for item in pending.drain(..) {
        let tool_result = StoredToolResult {
            call_id: item.call.call_id,
            name: item.call.name,
            is_error: true,
            media_attachments: Vec::new(),
        };
        let meta_json = serde_json::json!({ "tool_result": &tool_result }).to_string();
        out_nodes.push(NodeRecord {
            id: format!("{}:did-not-run:{}", item.turn_id, tool_result.call_id),
            thread_id: item.thread_id,
            parent_id: Some(item.turn_id),
            role: NodeRole::Tool,
            content: TOOL_CALL_DID_NOT_RUN.to_owned(),
            provider_meta_json: Some(meta_json),
            created_at_ms: item.created_at_ms,
        });
        out_metas.push(ParsedTurnWireMeta {
            tool_result: Some(tool_result),
            ..ParsedTurnWireMeta::default()
        });
    }
}

/// [`crate::replay_policy::answer_dangling_tool_calls`] over pre-parsed history without re-parsing
/// metadata or cloning full `NodeRecord`s into `pending`.
#[must_use]
pub(crate) fn answer_dangling_tool_calls_parsed(
    history: ParsedHistory<Vec<NodeRecord>>,
) -> ParsedHistory<Vec<NodeRecord>> {
    let (nodes, metas) = history.into_parts();
    let mut out_nodes = Vec::with_capacity(nodes.len());
    let mut out_metas = Vec::with_capacity(metas.len());
    let mut pending: Vec<PendingToolCall> = Vec::new();
    for (node, meta) in nodes.into_iter().zip(metas) {
        if node.role == NodeRole::Tool {
            if let Some(res) = meta.tool_result.as_ref() {
                pending.retain(|item| item.call.call_id != res.call_id);
            }
            out_nodes.push(node);
            out_metas.push(meta);
            continue;
        }
        flush_pending_dangling(&mut out_nodes, &mut out_metas, &mut pending);
        if node.role == NodeRole::Assistant {
            for call in &meta.tool_calls {
                if !call.call_id.is_empty() {
                    pending.push(PendingToolCall {
                        turn_id: node.id.clone(),
                        thread_id: node.thread_id.clone(),
                        created_at_ms: node.created_at_ms,
                        call: call.clone(),
                    });
                }
            }
        }
        out_nodes.push(node);
        out_metas.push(meta);
    }
    flush_pending_dangling(&mut out_nodes, &mut out_metas, &mut pending);
    ParsedHistory::from_parts(out_nodes, out_metas)
}

/// Shared post-expansion preparation for all five provider wire-history builders.
pub(crate) struct WireHistoryPrep<'a> {
    pub(crate) history: Cow<'a, [NodeRecord]>,
    pub(crate) metas: Vec<ParsedTurnWireMeta>,
    pub(crate) chain_skip: usize,
    pub(crate) compaction_at: Option<i64>,
    pub(crate) foreign_idx: Option<usize>,
    pub(crate) ids: ToolIdPlan,
    pub(crate) last_asst: Option<usize>,
    pub(crate) retained_images: HashSet<String>,
}

impl<'a> WireHistoryPrep<'a> {
    #[must_use]
    pub(crate) fn new(
        history: &'a [NodeRecord],
        chain_skip: usize,
        replay_ctx: Option<&ReplayContext>,
        max_tool_id_len: usize,
    ) -> Self {
        let (history_cow, chain_skip) =
            crate::engine::continuation_segments::expand_continuation_segments_with_skip(
                history, chain_skip,
            );
        let slice = history_cow.as_ref();
        let metas = ParsedHistory::from_slice(slice).metas;
        let compaction_at = latest_compaction_ms(slice);
        let foreign_idx =
            replay_ctx.and_then(|ctx| latest_foreign_turn_index_with_metas(slice, &metas, ctx));
        let ids = ToolIdPlan::new_with_metas_and_max_len(slice, &metas, max_tool_id_len);
        let last_asst = latest_assistant_index(slice);
        let retained_images =
            crate::compaction::plan_image_retention(slice, MAX_REPLAYED_IMAGE_TURNS);
        Self {
            history: history_cow,
            metas,
            chain_skip,
            compaction_at,
            foreign_idx,
            ids,
            last_asst,
            retained_images,
        }
    }

    #[must_use]
    pub(crate) fn is_stale(&self, idx: usize, node: &NodeRecord) -> bool {
        made_before_compaction(self.compaction_at, node)
            || self.foreign_idx.is_some_and(|fi| idx <= fi)
    }
}

/// Applies cross-provider reasoning handoff and plain-text tool-call fallback for assistant text.
#[must_use]
pub(crate) fn assistant_text_with_handoff_and_plain_calls(
    node_content: &str,
    meta: &ParsedTurnWireMeta,
    replay_ctx: Option<&ReplayContext>,
    is_last_assistant: bool,
    has_tools: bool,
) -> String {
    let mut text = node_content.to_owned();
    if let Some(ctx) = replay_ctx
        && let Some(handoff) =
            cross_provider_reasoning_handoff_for_node(meta, ctx, is_last_assistant)
    {
        text = format!("[Prior reasoning summary]\n{handoff}\n\n{text}");
    }
    if !has_tools && !meta.tool_calls.is_empty() {
        let calls_txt = format_plain_tool_calls(&meta.tool_calls);
        text = if text.is_empty() {
            calls_txt
        } else {
            format!("{text}\n\n{calls_txt}")
        };
    }
    text
}
