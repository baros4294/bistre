//! Single-pass parsed history sidecar, direct streaming [`ParsedTurnWireMeta`] deserialization,
//! and shared wire-history preparation helpers.

mod bool_flag;
#[cfg(test)]
mod parsed_history_tests;

pub(crate) use bool_flag::{json_has_true_bool_flag, json_is_human_user_turn_meta};

use std::borrow::Cow;
use std::collections::HashSet;

use bistre_protocol::{
    NodeRecord, NodeRole, ProviderDialect, ResolvedContextItem, StoredAttachment,
};
use serde::Deserialize;
use serde::de::{DeserializeOwned, Deserializer};
use serde_json::value::RawValue;

use crate::replay_policy::{
    ContinuationSegment, ParsedTurnWireMeta, ReasoningBlock, ReplayContext, ServerStateMeta,
    StoredToolCall, StoredToolResult, TOOL_CALL_DID_NOT_RUN, TurnOriginMeta,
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

pub(crate) fn lenient_opt<'de, D: Deserializer<'de>, T: DeserializeOwned>(
    deserializer: D,
) -> Result<Option<T>, D::Error> {
    let raw: &'de RawValue = Deserialize::deserialize(deserializer)?;
    Ok(match serde_json::from_str::<T>(raw.get()) {
        Ok(val) => Some(val),
        Err(_) => None,
    })
}

pub(crate) fn lenient_or_default<'de, D: Deserializer<'de>, T: DeserializeOwned + Default>(
    deserializer: D,
) -> Result<T, D::Error> {
    Ok(lenient_opt(deserializer)?.unwrap_or_default())
}

pub(crate) fn lenient_non_empty_string<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    Ok(lenient_opt::<_, String>(deserializer)?.filter(|s| !s.trim().is_empty()))
}

pub(crate) fn from_json_lenient<T: DeserializeOwned + Default>(raw: &str) -> T {
    let Ok(val) = serde_json::from_str(raw) else {
        return T::default();
    };
    val
}

#[derive(Default, Deserialize)]
struct RawTurnWireMeta {
    #[serde(default, deserialize_with = "lenient_opt")]
    origin: Option<TurnOriginMeta>,
    #[serde(default, deserialize_with = "lenient_opt")]
    server_state: Option<ServerStateMeta>,
    #[serde(default, deserialize_with = "lenient_or_default")]
    reasoning_blocks: Vec<ReasoningBlock>,
    #[serde(default, deserialize_with = "lenient_or_default")]
    tool_calls: Vec<StoredToolCall>,
    #[serde(default, deserialize_with = "lenient_opt")]
    tool_result: Option<StoredToolResult>,
    #[serde(default, deserialize_with = "lenient_non_empty_string")]
    thinking_text: Option<String>,
    #[serde(default, deserialize_with = "lenient_or_default")]
    continuation_segments: Vec<ContinuationSegment>,
    #[serde(default, deserialize_with = "lenient_or_default")]
    replay_reasoning_content: bool,
    #[serde(default, deserialize_with = "lenient_or_default")]
    attachments: Vec<StoredAttachment>,
    #[serde(default, deserialize_with = "lenient_or_default")]
    context_attachments: Vec<ResolvedContextItem>,
}

impl From<RawTurnWireMeta> for ParsedTurnWireMeta {
    fn from(raw: RawTurnWireMeta) -> Self {
        Self {
            origin: raw.origin,
            server_state: raw.server_state,
            reasoning_blocks: raw.reasoning_blocks,
            tool_calls: raw.tool_calls,
            tool_result: raw.tool_result,
            thinking_text: raw.thinking_text,
            continuation_segments: raw.continuation_segments,
            replay_reasoning_content: raw.replay_reasoning_content,
            attachments: raw.attachments,
            context_attachments: raw.context_attachments,
        }
    }
}

/// Deserializes `ParsedTurnWireMeta` directly from `&str` without constructing a
/// `serde_json::Value` DOM or cloning subtrees.
#[must_use]
pub(crate) fn parse_turn_wire_meta_streaming(meta_json: Option<&str>) -> ParsedTurnWireMeta {
    #[cfg(test)]
    PARSE_TURN_WIRE_META_CALLS.with(|c| c.set(c.get().saturating_add(1)));

    meta_json.map_or_else(ParsedTurnWireMeta::default, |raw| {
        from_json_lenient::<RawTurnWireMeta>(raw).into()
    })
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

#[cfg(test)]
impl<'a> ParsedHistory<&'a [NodeRecord]> {
    #[must_use]
    pub(crate) fn from_slice(nodes: &'a [NodeRecord]) -> Self {
        Self {
            nodes,
            metas: parse_metas(nodes),
        }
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
        (self.nodes, self.metas) = self
            .nodes
            .drain(..)
            .zip(self.metas.drain(..))
            .filter(|(n, m)| keep(n, m))
            .unzip();
    }
}

#[cfg(test)]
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
    #[derive(serde::Serialize)]
    struct DanglingToolResultMeta<'a> {
        tool_result: &'a StoredToolResult,
    }
    for item in pending.drain(..) {
        let tool_result = StoredToolResult {
            call_id: item.call.call_id,
            name: item.call.name,
            is_error: true,
            media_attachments: Vec::new(),
        };
        let meta_json = match serde_json::to_string(&DanglingToolResultMeta {
            tool_result: &tool_result,
        }) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(%err, "failed to serialize synthetic tool_result metadata");
                "{}".to_owned()
            }
        };
        out_nodes.push(crate::events::make_node(
            (
                format!("{}:did-not-run:{}", item.turn_id, tool_result.call_id),
                &item.thread_id,
                Some(item.turn_id),
            ),
            NodeRole::Tool,
            TOOL_CALL_DID_NOT_RUN.to_owned(),
            Some(meta_json),
            item.created_at_ms,
        ));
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
        } else {
            flush_pending_dangling(&mut out_nodes, &mut out_metas, &mut pending);
            if node.role == NodeRole::Assistant {
                for call in meta.tool_calls.iter().filter(|c| !c.call_id.is_empty()) {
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
        let history_cow = Cow::Borrowed(history);
        let slice = history_cow.as_ref();
        let metas = parse_metas(slice);
        Self {
            compaction_at: latest_compaction_ms(slice),
            foreign_idx: replay_ctx
                .and_then(|ctx| latest_foreign_turn_index_with_metas(slice, &metas, ctx)),
            ids: ToolIdPlan::with_metas_bounded(slice, &metas, max_tool_id_len, chain_skip),
            last_asst: latest_assistant_index(slice),
            retained_images: crate::compaction::plan_image_retention(
                slice,
                &metas,
                MAX_REPLAYED_IMAGE_TURNS,
            ),
            history: history_cow,
            metas,
            chain_skip,
        }
    }

    #[must_use]
    pub(crate) fn is_stale(&self, idx: usize, node: &NodeRecord) -> bool {
        made_before_compaction(self.compaction_at, node)
            || self.foreign_idx.is_some_and(|fi| idx <= fi)
    }

    #[must_use]
    pub(crate) fn turn(&self, idx: usize) -> Option<(&NodeRecord, &ParsedTurnWireMeta)> {
        self.history.get(idx).zip(self.metas.get(idx))
    }
}

/// Applies cross-provider reasoning handoff and plain-text tool-call fallback for assistant text.
#[must_use]
pub(crate) fn assistant_text_with_calls<'a>(
    node_content: &'a str,
    meta: &ParsedTurnWireMeta,
    replay_ctx: Option<&ReplayContext>,
    is_last_assistant: bool,
    has_tools: bool,
) -> Cow<'a, str> {
    let mut text = Cow::Borrowed(node_content);
    if let Some(ctx) = replay_ctx
        && let Some(handoff) =
            cross_provider_reasoning_handoff_for_node(meta, ctx, is_last_assistant)
    {
        text = Cow::Owned(format!("[Prior reasoning summary]\n{handoff}\n\n{text}"));
    }
    if !has_tools && !meta.tool_calls.is_empty() {
        let calls_txt = format_plain_tool_calls(&meta.tool_calls);
        text = if text.is_empty() {
            Cow::Owned(calls_txt)
        } else {
            Cow::Owned(format!("{text}\n\n{calls_txt}"))
        };
    }
    text
}
