//! Canonical turn wire metadata, cryptographic reasoning block round-tripping, and safe
//! cross-provider / post-compaction replay policy (Spec 02 & late-2026 Big 3 wire standards).
//!
//! Invariants:
//! - Opaque reasoning signatures (`AnthropicThinking.signature`, `AnthropicRedactedThinking.data`,
//!   `OpenAiReasoning.encrypted_content`, `GeminiThought.signature`) are replayed ONLY when
//!   `(dialect, provider_id, model_id, system_hash, tools_hash)` match AND no intervening
//!   compaction or history mutation invalidated the prefix.
//! - Cross-provider switches NEVER forward opaque signatures, server response IDs, or
//!   provider-only encrypted compaction items.
//! - When replaying historical function calls to Gemini without a valid Gemini `thoughtSignature`,
//!   Google's documented sentinel [`GEMINI_THOUGHT_SIGNATURE_BYPASS`] prevents 400 validation errors.

use std::borrow::Cow;

pub use bistre_protocol::replay_types::{
    ContinuationSegment, GEMINI_THOUGHT_SIGNATURE_BYPASS, ReasoningBlock, ServerStateMeta,
    StoredToolCall, StoredToolResult, TurnOriginMeta,
};
use bistre_protocol::{
    NodeRecord, NodeRole, ProviderDialect, ResolvedContextItem, StoredAttachment,
};
use serde_json::Value;

/// Target request context used to validate whether stored opaque metadata may be replayed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplayContext {
    pub dialect: ProviderDialect,
    pub provider_id: String,
    pub model_id: String,
    pub system_hash: String,
    pub tools_hash: String,
    pub cache_key_seed: String,
}

impl ReplayContext {
    /// Builds a deterministic replay context from the outbound request parameters.
    #[must_use]
    pub fn new(
        dialect: ProviderDialect,
        provider_id: &str,
        model_id: &str,
        system_prompt: &str,
        tools_json_canonical: &str,
        thread_id: Option<&str>,
    ) -> Self {
        let seed = thread_id.unwrap_or(system_prompt);
        Self {
            dialect,
            provider_id: provider_id.to_owned(),
            model_id: model_id.to_owned(),
            system_hash: blake3_short_hash(system_prompt),
            tools_hash: blake3_short_hash(tools_json_canonical),
            cache_key_seed: blake3_short_hash(seed),
        }
    }

    /// Privacy-preserving deterministic `OpenAI` `prompt_cache_key` (contains zero PII).
    #[must_use]
    pub fn openai_prompt_cache_key(&self) -> String {
        format!("bistre_{}", self.cache_key_seed)
    }
}

/// Parsed subset of `NodeRecord.provider_meta_json` relevant to wire replay.
#[derive(Debug, Clone, Default)]
pub struct ParsedTurnWireMeta {
    pub origin: Option<TurnOriginMeta>,
    pub server_state: Option<ServerStateMeta>,
    pub reasoning_blocks: Vec<ReasoningBlock>,
    pub tool_calls: Vec<StoredToolCall>,
    pub tool_result: Option<StoredToolResult>,
    pub thinking_text: Option<String>,
    pub continuation_segments: Vec<ContinuationSegment>,
    pub replay_reasoning_content: bool,
    pub attachments: Vec<StoredAttachment>,
    pub context_attachments: Vec<ResolvedContextItem>,
}

/// Short 16-hex-char lowercase `blake3` fingerprint for prefix hashes and cache keys.
#[must_use]
pub fn blake3_short_hash(input: &str) -> String {
    let hex = blake3::hash(input.as_bytes()).to_hex();
    hex.as_str().get(..16).unwrap_or(hex.as_str()).to_owned()
}

/// Parses wire replay metadata from `NodeRecord.provider_meta_json`, defaulting omitted fields
/// when a node only stores `thinking_text` or `attachments`.
#[must_use]
pub fn parse_turn_wire_meta(meta_json: Option<&str>) -> ParsedTurnWireMeta {
    crate::context::parsed_history::parse_turn_wire_meta_streaming(meta_json)
}

fn same_prefix(orig: &TurnOriginMeta, target: &ReplayContext) -> bool {
    orig.dialect == target.dialect
        && orig.provider_id == target.provider_id
        && orig.system_hash == target.system_hash
        && orig.tools_hash == target.tools_hash
}

/// True when `origin` and `target` are on the same Google Gemini provider, allowing Gemini
/// Interactions `thought` steps to replay across same-provider model switches per official docs.
#[must_use]
pub fn can_replay_gemini_thought(
    origin: Option<&TurnOriginMeta>,
    target: &ReplayContext,
    history_contains_compaction: bool,
) -> bool {
    !history_contains_compaction
        && target.dialect == ProviderDialect::GoogleGemini
        && origin.is_some_and(|orig| same_prefix(orig, target))
}

/// Returns `true` ONLY when stored opaque reasoning blocks/signatures are cryptographically safe
/// to replay verbatim to `target` without triggering prefix-binding or signature 400 errors.
#[must_use]
pub fn can_replay_opaque_reasoning(
    origin: Option<&TurnOriginMeta>,
    target: &ReplayContext,
    history_contains_compaction: bool,
) -> bool {
    !history_contains_compaction
        && origin.is_some_and(|orig| same_prefix(orig, target) && orig.model_id == target.model_id)
}

/// Returns `Some(server_id)` ONLY when stateful chaining (`previous_response_id` /
/// `previous_interaction_id`) is safe: `store: true`, same provider/model/prefix, and no edits.
#[must_use]
pub fn eligible_server_chain_id<'a>(
    origin: Option<&TurnOriginMeta>,
    state: Option<&'a ServerStateMeta>,
    target: &ReplayContext,
    store_requested: bool,
) -> Option<&'a str> {
    if !store_requested {
        return None;
    }
    let st = state?;
    if !st.store_enabled || !can_replay_opaque_reasoning(origin, target, false) {
        return None;
    }
    match target.dialect {
        ProviderDialect::OpenAi => st.response_id.as_deref().filter(|s| !s.is_empty()),
        ProviderDialect::GoogleGemini => st.interaction_id.as_deref().filter(|s| !s.is_empty()),
        _ => None,
    }
}

/// A safe stateful chain: the stored reply to continue from, and where the items after
/// it (the only ones sent) begin in the history.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChainPlan {
    pub previous_id: String,
    pub first_new_index: usize,
}

/// Chain from the latest assistant reply when storing is on for this request, the history
/// is uncompacted, and no client-side history filter (`context_exclusion`, `thread_context_start`,
/// or `history_limit`) diverged from what the server stored.
#[must_use]
pub fn chain_plan_guarded(
    history: &[NodeRecord],
    target: &ReplayContext,
    store_enabled: bool,
    history_mutated: bool,
) -> Option<ChainPlan> {
    if !store_enabled || history_mutated || history_has_client_compaction(history) {
        return None;
    }
    let idx = history
        .iter()
        .rposition(|n| n.role == NodeRole::Assistant)?;
    let meta = parse_turn_wire_meta(history.get(idx)?.provider_meta_json.as_deref());
    let id = eligible_server_chain_id(
        meta.origin.as_ref(),
        meta.server_state.as_ref(),
        target,
        store_enabled,
    )?;
    Some(ChainPlan {
        previous_id: id.to_owned(),
        first_new_index: idx.saturating_add(1),
    })
}

/// Chain from the latest assistant reply when storing is on for this request and the
/// history is uncompacted (a compaction rewrote the prefix the server holds). The request
/// then sends only what came after that reply; the server already has the rest.
#[must_use]
pub fn chain_plan(
    history: &[NodeRecord],
    target: &ReplayContext,
    store_enabled: bool,
) -> Option<ChainPlan> {
    chain_plan_guarded(history, target, store_enabled, false)
}

pub use bistre_protocol::ui_node_meta;

/// The result sent back for a tool call that never ran (written to the model, not the UI).
pub const TOOL_CALL_DID_NOT_RUN: &str = "This tool call did not run (the reply was stopped).";

/// Pairs every tool call with a result: a call left without
/// one by a stopped or crashed run gets a "did not run" error result right after its turn's
/// existing results, so the next request is valid and the model knows the call did not run.
#[must_use]
pub fn answer_dangling_tool_calls(history: Vec<NodeRecord>) -> Vec<NodeRecord> {
    let parsed = crate::context::parsed_history::ParsedHistory::from_vec(history);
    crate::context::parsed_history::answer_dangling_tool_calls_parsed(parsed)
        .into_parts()
        .0
}

const MAX_NULL_STRIP_DEPTH: u8 = 32;

fn has_null_field(v: &Value, depth: u8) -> bool {
    if depth == 0 {
        return false;
    }
    match v {
        Value::Object(map) => map
            .values()
            .any(|entry| entry.is_null() || has_null_field(entry, depth - 1)),
        Value::Array(items) => items.iter().any(|item| has_null_field(item, depth - 1)),
        _ => false,
    }
}

/// Removes `null` object members in place, depth-bounded to 32 levels.
pub fn strip_null_fields(value: &mut Value) {
    fn strip_in_place(v: &mut Value, depth: u8) {
        if depth == 0 {
            return;
        }
        match v {
            Value::Object(map) => {
                map.retain(|_, entry| !entry.is_null());
                for entry in map.values_mut() {
                    strip_in_place(entry, depth - 1);
                }
            }
            Value::Array(items) => {
                for item in items {
                    strip_in_place(item, depth - 1);
                }
            }
            _ => {}
        }
    }
    strip_in_place(value, MAX_NULL_STRIP_DEPTH);
}

/// Returns `true` when `value` contains any `null` object member within the depth bound.
#[must_use]
pub(crate) fn value_has_null_field(value: &Value) -> bool {
    has_null_field(value, MAX_NULL_STRIP_DEPTH)
}

/// Drops `null` members from a stored provider item before it is sent back:
/// some providers reject `"field": null` they would accept as absent. Depth-bounded.
#[must_use]
pub fn without_null_fields(value: &Value) -> Value {
    let mut cloned = value.clone();
    if has_null_field(&cloned, MAX_NULL_STRIP_DEPTH) {
        strip_null_fields(&mut cloned);
    }
    cloned
}

/// Borrows `value` when it contains no `null` object members within the depth bound,
/// or returns an owned copy with `null` members stripped.
#[must_use]
pub(crate) fn without_null_fields_cow(value: &Value) -> Cow<'_, Value> {
    if has_null_field(value, MAX_NULL_STRIP_DEPTH) {
        let mut cloned = value.clone();
        strip_null_fields(&mut cloned);
        Cow::Owned(cloned)
    } else {
        Cow::Borrowed(value)
    }
}

/// Returns `true` when `n` is a projected DAG `BranchFold` summary record.
#[must_use]
pub(crate) fn is_branch_fold_record(n: &NodeRecord) -> bool {
    n.role == NodeRole::System
        && n.provider_meta_json.as_deref().is_some_and(|raw| {
            crate::context::parsed_history::json_has_true_bool_flag(raw, "branch_fold")
        })
}

fn is_compaction_node(n: &NodeRecord) -> bool {
    is_branch_fold_record(n)
        || (n.role == NodeRole::User && n.content.starts_with("[Earlier conversation summary]"))
}

/// When the history was last compacted: the newest summary marker's time, if any.
#[must_use]
pub fn latest_compaction_ms(history: &[NodeRecord]) -> Option<i64> {
    history
        .iter()
        .filter(|n| is_compaction_node(n))
        .map(|n| n.created_at_ms)
        .max()
}

/// A turn's opaque reasoning is bound to the prefix it was made with; only turns made
/// before the newest compaction lost that prefix (later turns were made after it).
#[must_use]
pub fn made_before_compaction(compaction_at: Option<i64>, node: &NodeRecord) -> bool {
    compaction_at.is_some_and(|at| node.created_at_ms <= at)
}

/// Detects whether `history` begins with a client-side compaction marker (which alters the
/// conversation prefix and therefore invalidates prefix-bound signatures on earlier turns).
#[must_use]
pub fn history_has_client_compaction(history: &[NodeRecord]) -> bool {
    history.iter().any(is_compaction_node)
}

/// Iterates `reasoning_blocks` for `meta` according to strict provenance and prefix-binding rules,
/// borrowing only the blocks safe to emit on the wire for `target`.
pub fn safe_reasoning_blocks_iter<'a>(
    meta: &'a ParsedTurnWireMeta,
    target: &ReplayContext,
    history_compacted: bool,
) -> impl Iterator<Item = &'a ReasoningBlock> + use<'a> {
    let dialect = target.dialect;
    let opaque_ok = can_replay_opaque_reasoning(meta.origin.as_ref(), target, history_compacted);
    let compaction_ok = can_replay_opaque_reasoning(meta.origin.as_ref(), target, false);
    let slice: &'a [ReasoningBlock] = if !opaque_ok && !compaction_ok {
        &[]
    } else {
        meta.reasoning_blocks.as_slice()
    };
    slice.iter().filter(move |blk| match (dialect, blk) {
        (ProviderDialect::Anthropic, ReasoningBlock::AnthropicCompaction { content }) => {
            compaction_ok && !content.is_empty()
        }
        _ if !opaque_ok => false,
        (
            ProviderDialect::OpenAi,
            ReasoningBlock::OpenAiReasoning {
                encrypted_content, ..
            },
        ) => !encrypted_content.is_empty(),
        (ProviderDialect::Anthropic, ReasoningBlock::AnthropicThinking { signature, .. })
        | (ProviderDialect::GoogleGemini, ReasoningBlock::GeminiTextSignature { signature }) => {
            !signature.is_empty()
        }
        (ProviderDialect::Anthropic, ReasoningBlock::AnthropicRedactedThinking { data }) => {
            !data.is_empty()
        }
        (ProviderDialect::GoogleGemini, ReasoningBlock::GeminiThought { signature, .. }) => {
            signature.as_deref().is_some_and(|s| !s.is_empty())
        }
        (ProviderDialect::GoogleGemini, ReasoningBlock::GeminiPictureSignatures { signatures }) => {
            !signatures.is_empty() && signatures.iter().all(|s| !s.is_empty())
        }
        _ => false,
    })
}

/// Resolves the `thoughtSignature` to attach to a Gemini `functionCall` part:
/// uses the original signature when provenance matches, else Google's documented bypass sentinel.
#[must_use]
pub fn gemini_function_call_signature<'a>(
    call: &'a StoredToolCall,
    origin: Option<&TurnOriginMeta>,
    target: &ReplayContext,
    history_compacted: bool,
) -> &'a str {
    if can_replay_opaque_reasoning(origin, target, history_compacted)
        && let Some(sig) = call.thought_signature.as_deref()
        && !sig.is_empty()
    {
        return sig;
    }
    GEMINI_THOUGHT_SIGNATURE_BYPASS
}

/// Builds a compact, bounded (`<= 8,000` chars) plaintext reasoning handoff note when switching
/// providers/models mid-conversation, preserving key reasoning context without ever leaking
/// opaque cryptographic signatures.
#[must_use]
pub fn cross_provider_reasoning_handoff_for_node(
    meta: &ParsedTurnWireMeta,
    target: &ReplayContext,
    is_latest_assistant: bool,
) -> Option<String> {
    if !is_latest_assistant {
        return None;
    }
    let switched = meta.origin.as_ref().is_some_and(|o| {
        o.dialect != target.dialect
            || o.provider_id != target.provider_id
            || o.model_id != target.model_id
    });
    if !switched {
        return None;
    }
    let raw = meta.thinking_text.as_deref()?;
    let handoff = crate::compaction::format_cross_provider_reasoning_handoff(raw);
    if handoff.is_empty() {
        None
    } else {
        Some(handoff)
    }
}

#[cfg(test)]
#[path = "replay_policy_tests.rs"]
mod tests;
