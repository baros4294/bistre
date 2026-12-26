//! Canonical persisted turn wire metadata, reasoning blocks, and tool call/result structs
//! shared between `bistre-protocol` and `bistre-core` replay policy.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{ProviderDialect, StoredAttachment};

/// Official Google Gemini sentinel value for synthetic or cross-provider-migrated function calls
/// that lack an original Gemini `thoughtSignature`.
pub const GEMINI_THOUGHT_SIGNATURE_BYPASS: &str = "skip_thought_signature_validator";

/// Versioned typed reasoning/thinking block stored inside `NodeRecord.provider_meta_json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReasoningBlock {
    /// `OpenAI` Responses API encrypted reasoning item (`include: ["reasoning.encrypted_content"]`).
    OpenAiReasoning {
        id: String,
        #[serde(default)]
        summary: Vec<Value>,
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
    OpenRouterDetails { details: Vec<Value> },
}

#[derive(Deserialize)]
struct RawReasoningBlock {
    kind: String,
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    summary: Vec<Value>,
    #[serde(default)]
    encrypted_content: Option<String>,
    #[serde(default)]
    thinking: Option<String>,
    #[serde(default)]
    signature: Option<String>,
    #[serde(default)]
    data: Option<String>,
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    signatures: Option<Vec<String>>,
    #[serde(default)]
    details: Option<Vec<Value>>,
}

const REASONING_BLOCK_VARIANTS: &[&str] = &[
    "open_ai_reasoning",
    "anthropic_thinking",
    "anthropic_redacted_thinking",
    "anthropic_compaction",
    "gemini_thought",
    "plain_reasoning",
    "gemini_text_signature",
    "gemini_picture_signatures",
    "open_router_details",
];

impl<'de> Deserialize<'de> for ReasoningBlock {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let raw = RawReasoningBlock::deserialize(deserializer)?;
        match raw.kind.as_str() {
            "open_ai_reasoning" => Ok(Self::OpenAiReasoning {
                id: raw.id.ok_or_else(|| D::Error::missing_field("id"))?,
                summary: raw.summary,
                encrypted_content: raw
                    .encrypted_content
                    .ok_or_else(|| D::Error::missing_field("encrypted_content"))?,
            }),
            "anthropic_thinking" => Ok(Self::AnthropicThinking {
                thinking: raw
                    .thinking
                    .ok_or_else(|| D::Error::missing_field("thinking"))?,
                signature: raw
                    .signature
                    .ok_or_else(|| D::Error::missing_field("signature"))?,
            }),
            "anthropic_redacted_thinking" => Ok(Self::AnthropicRedactedThinking {
                data: raw.data.ok_or_else(|| D::Error::missing_field("data"))?,
            }),
            "anthropic_compaction" => Ok(Self::AnthropicCompaction {
                content: raw
                    .content
                    .ok_or_else(|| D::Error::missing_field("content"))?,
            }),
            "gemini_thought" => Ok(Self::GeminiThought {
                text: raw.text.ok_or_else(|| D::Error::missing_field("text"))?,
                signature: raw.signature,
            }),
            "plain_reasoning" => Ok(Self::PlainReasoning {
                text: raw.text.ok_or_else(|| D::Error::missing_field("text"))?,
            }),
            "gemini_text_signature" => Ok(Self::GeminiTextSignature {
                signature: raw
                    .signature
                    .ok_or_else(|| D::Error::missing_field("signature"))?,
            }),
            "gemini_picture_signatures" => Ok(Self::GeminiPictureSignatures {
                signatures: raw
                    .signatures
                    .ok_or_else(|| D::Error::missing_field("signatures"))?,
            }),
            "open_router_details" => Ok(Self::OpenRouterDetails {
                details: raw
                    .details
                    .ok_or_else(|| D::Error::missing_field("details"))?,
            }),
            other => Err(D::Error::unknown_variant(other, REASONING_BLOCK_VARIANTS)),
        }
    }
}

/// Canonical persisted tool call attached to an `Assistant` turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredToolCall {
    pub call_id: String,
    pub name: String,
    pub arguments_json: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thought_signature: Option<String>,
}

/// Canonical persisted tool result metadata attached to a `NodeRole::Tool` node.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredToolResult {
    pub call_id: String,
    pub name: String,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub media_attachments: Vec<StoredAttachment>,
}

/// Provenance recorded on every committed `Assistant` node to decide prefix-binding safety.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnOriginMeta {
    pub dialect: ProviderDialect,
    pub provider_id: String,
    pub model_id: String,
    pub system_hash: String,
    pub tools_hash: String,
}

/// Optional server-side chaining handle (`store: true` opt-in only).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
