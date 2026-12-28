//! Canonical persisted turn wire metadata, reasoning blocks, and tool call/result structs
//! shared between `bistre-protocol` and `bistre-core` replay policy.

use bistre_protocol_macros::MapDeserialize;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::value::RawValue;

use crate::{ProviderDialect, StoredAttachment};

/// Official Google Gemini sentinel value for synthetic or cross-provider-migrated function calls
/// that lack an original Gemini `thoughtSignature`.
pub const GEMINI_THOUGHT_SIGNATURE_BYPASS: &str = "skip_thought_signature_validator";

/// Owned raw JSON value stored verbatim without building a `serde_json::Value` DOM tree.
#[derive(Debug, Clone, Serialize)]
#[serde(transparent)]
pub struct RawJsonValue(Box<RawValue>);

impl RawJsonValue {
    /// Parses and wraps a validated raw JSON string.
    pub fn from_raw_str(raw: &str) -> Result<Self, serde_json::Error> {
        RawValue::from_string(raw.to_owned()).map(Self)
    }

    /// Wraps an already-owned validated `RawValue`.
    #[must_use]
    pub const fn from_boxed(raw: Box<RawValue>) -> Self {
        Self(raw)
    }

    /// Clones a borrowed `RawValue` into an owned `RawJsonValue`.
    #[must_use]
    pub fn from_raw_ref(raw: &RawValue) -> Self {
        Self(raw.to_owned())
    }

    /// Returns the underlying raw JSON text slice.
    #[must_use]
    pub fn get(&self) -> &str {
        self.0.get()
    }
}

impl PartialEq for RawJsonValue {
    fn eq(&self, other: &Self) -> bool {
        self.0.get() == other.0.get()
    }
}

impl Eq for RawJsonValue {}

impl<'de> Deserialize<'de> for RawJsonValue {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Box::<RawValue>::deserialize(deserializer).map(Self)
    }
}

/// Versioned typed reasoning/thinking block stored inside `NodeRecord.provider_meta_json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReasoningBlock {
    /// `OpenAI` Responses API encrypted reasoning item (`include: ["reasoning.encrypted_content"]`).
    OpenAiReasoning {
        id: String,
        #[serde(default)]
        summary: Vec<RawJsonValue>,
        encrypted_content: String,
    },
    /// Anthropic Messages API `thinking` block with exact cryptographic `signature`.
    AnthropicThinking { thinking: String, signature: String },
    /// Anthropic Messages API immutable `redacted_thinking` block.
    AnthropicRedactedThinking { data: String },
    /// Anthropic Messages API readable server-side `compaction` block replayed verbatim.
    AnthropicCompaction { content: String },
    /// Google Gemini `thought` part with encrypted `thoughtSignature`.
    GeminiThought {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signature: Option<String>,
    },
    /// Plaintext reasoning trace (`DeepSeek` / vLLM / Ollama / cross-provider handoff).
    PlainReasoning { text: String },
    /// Gemini `thoughtSignature` on a (often empty, trailing) text part of the answer; it goes
    /// back on the text part, never moved onto a tool call.
    GeminiTextSignature { signature: String },
    /// Gemini `thoughtSignature`s of a reply's picture (`inlineData`) parts, in order, empty
    /// for a picture that had none; with one for every picture, the pictures go back as the
    /// model's own parts.
    GeminiPictureSignatures { signatures: Vec<String> },
    /// `OpenRouter` `reasoning_details` entries of one reply, raw and in order.
    OpenRouterDetails { details: Vec<RawJsonValue> },
}

crate::impl_tagged_deserialize!(
    ReasoningBlock,
    tag = "kind",
    variants = {
        OpenAiReasoning => "open_ai_reasoning" {
            id: String,
            #[default]
            summary: Vec<RawJsonValue>,
            encrypted_content: String,
        },
        AnthropicThinking => "anthropic_thinking" {
            thinking: String,
            signature: String,
        },
        AnthropicRedactedThinking => "anthropic_redacted_thinking" {
            data: String,
        },
        AnthropicCompaction => "anthropic_compaction" {
            content: String,
        },
        GeminiThought => "gemini_thought" {
            text: String,
            #[default]
            signature: Option<String>,
        },
        PlainReasoning => "plain_reasoning" {
            text: String,
        },
        GeminiTextSignature => "gemini_text_signature" {
            signature: String,
        },
        GeminiPictureSignatures => "gemini_picture_signatures" {
            signatures: Vec<String>,
        },
        OpenRouterDetails => "open_router_details" {
            details: Vec<RawJsonValue>,
        },
    }
);

/// Canonical persisted tool call attached to an `Assistant` turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StoredToolCall {
    pub call_id: String,
    pub name: String,
    pub arguments_json: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thought_signature: Option<String>,
}

/// Canonical persisted tool result metadata attached to a `NodeRole::Tool` node.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StoredToolResult {
    pub call_id: String,
    pub name: String,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub media_attachments: Vec<StoredAttachment>,
}

/// Provenance recorded on every committed `Assistant` node to decide prefix-binding safety.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct TurnOriginMeta {
    pub dialect: ProviderDialect,
    pub provider_id: String,
    pub model_id: String,
    pub system_hash: String,
    pub tools_hash: String,
}

/// Optional server-side chaining handle (`store: true` opt-in only).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ServerStateMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interaction_id: Option<String>,
    #[serde(default)]
    pub store_enabled: bool,
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde skip_serializing_if passes field values by reference"
)]
fn is_false(v: &bool) -> bool {
    !*v
}

/// One hop of a multi-hop continued assistant reply, stored raw (pre-stitch) so turn `N+1`
/// replays `[Assistant(hop0), User(resume0), Assistant(hop1), ...]` with per-hop cryptographic
/// reasoning signatures intact and without cross-prefix concatenation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ContinuationSegment {
    pub raw_text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reasoning_blocks: Vec<ReasoningBlock>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<TurnOriginMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder_assistant: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking_text: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub replay_reasoning_content: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub prune_resume_on_commit: bool,
    #[serde(default)]
    pub created_at_ms: i64,
}

/// Injectable time source for deterministic run execution.
pub trait RuntimeClock: Send + Sync {
    fn now_unix_ms(&self) -> i64;
    fn advance_ms(&self, _delta_ms: i64) -> bool {
        false
    }
}

/// Deterministic manual clock with zero wall-clock drift.
#[derive(Debug)]
pub struct ManualClock {
    now_ms: std::sync::atomic::AtomicI64,
}

impl ManualClock {
    #[must_use]
    pub const fn new(initial_unix_ms: i64) -> Self {
        Self {
            now_ms: std::sync::atomic::AtomicI64::new(initial_unix_ms),
        }
    }
}

impl RuntimeClock for ManualClock {
    fn now_unix_ms(&self) -> i64 {
        self.now_ms.load(std::sync::atomic::Ordering::SeqCst)
    }

    fn advance_ms(&self, delta_ms: i64) -> bool {
        let _prev = self
            .now_ms
            .fetch_add(delta_ms, std::sync::atomic::Ordering::SeqCst);
        true
    }
}

/// Captured request metadata passed to an injected replay stream transport.
#[derive(Debug, Clone)]
pub struct ProviderStreamRequest {
    pub is_subagent: bool,
    pub run_id: String,
    pub thread_id: String,
    pub request_id: String,
    pub provider_id: String,
    pub dialect: ProviderDialect,
    pub model: String,
    pub system_prompt: String,
    pub history: Vec<crate::NodeRecord>,
    pub tools_wire: Vec<Value>,
    pub reasoning_effort: crate::ReasoningEffort,
    pub continuation_tier: Option<String>,
    pub continuation_token: Option<String>,
    pub previous_server_id: Option<String>,
}

/// Canonical label for a planned [`super::ContinuationTier`] recorded on replay requests.
#[must_use]
pub const fn continuation_tier_label(tier: &super::ContinuationTier) -> &'static str {
    match tier {
        super::ContinuationTier::Tier0TransportResume { .. } => "tier0_transport_resume",
        super::ContinuationTier::GeminiContinuationToken { .. } => "gemini_continuation_token",
        super::ContinuationTier::Tier1AServerChain { .. } => "tier1a_server_chain",
        super::ContinuationTier::Tier1BCStatelessReplay { .. } => "tier1bc_stateless_replay",
        super::ContinuationTier::Tier1DCleanRetry => "tier1d_clean_retry",
        super::ContinuationTier::Tier1DUnsignedCarryover { .. } => "tier1d_unsigned_carryover",
        super::ContinuationTier::Stop => "stop",
    }
}
