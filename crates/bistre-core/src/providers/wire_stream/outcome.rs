//! Stream outcome payload, per-frame decode flags, slot accumulators, and hosted server-tool
//! lifecycle ledger.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::time::Instant;

use bistre_protocol::{DiagnosticKey, UsageMetrics};

use crate::finish::FinishKind;
use crate::replay_policy::{ContinuationSegment, ReasoningBlock, StoredToolCall, TurnOriginMeta};

/// Terminal lifecycle disposition of a streamed provider response.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum StreamDisposition {
    #[default]
    Completed,
    Cancelled,
    /// The stream ended without the dialect's terminal event after partial output.
    Interrupted,
}

impl StreamDisposition {
    #[must_use]
    pub const fn is_completed(self) -> bool {
        matches!(self, Self::Completed)
    }

    #[must_use]
    pub const fn is_cancelled(self) -> bool {
        matches!(self, Self::Cancelled)
    }

    #[must_use]
    pub const fn is_interrupted(self) -> bool {
        matches!(self, Self::Interrupted)
    }
}

/// Wire framing mode observed on a provider response.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ResponseFraming {
    #[default]
    StreamingSse,
    /// Single non-streaming JSON response body (not chunked SSE).
    PlainJson,
}

/// Whether the provider delivered a terminal/final usage block (distinguishes Anthropic
/// `message_start` `output_tokens: 1` stubs from completed `message_delta` totals).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum UsageCompleteness {
    #[default]
    Partial,
    Final,
}

/// Completed SSE stream payload paired with thinking trace, cryptographic reasoning blocks,
/// parsed tool calls, lifecycle disposition, and exact usage.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StreamOutcome {
    pub full_text: String,
    pub thinking_text: String,
    pub thinking_duration_ms: i64,
    pub reasoning_blocks: Vec<ReasoningBlock>,
    pub tool_calls: Vec<StoredToolCall>,
    pub provider_response_id: Option<String>,
    pub disposition: StreamDisposition,
    pub usage: UsageMetrics,
    /// Non-fatal notices raised while dispatching (heals, key failover), as `(key, detail)`.
    pub notices: Vec<(DiagnosticKey, String)>,
    /// Web pages the reply used (search results and citations), parsed and bounded.
    pub grounding: Vec<crate::grounding::GroundingSource>,
    /// How the reply ended; `None` when no terminal frame said.
    pub finish: Option<FinishKind>,
    /// The provider's own words when it ended the stream with an error, bounded.
    pub error_reason: Option<String>,
    /// Images and audio the reply carried (`media_wire`), bounded.
    pub(crate) media: Vec<crate::media_wire::GeneratedMedia>,
    /// Total request wall duration from dispatch start to stream completion (ms).
    pub elapsed_ms: i64,
    /// Active decode window from first emitted output delta to last emitted output delta (ms).
    pub decode_ms: u64,
    /// Active decode window from first visible text/tool-args delta to last visible delta (ms).
    pub visible_decode_ms: u64,
    /// Duration paused inside server-side tool execution (excluded from active decode ms).
    pub server_tool_pause_ms: u64,
    /// Number of non-empty output deltas observed (thinking, visible text, or tool call).
    pub output_chunks: u32,
    /// Number of non-empty visible text or tool-argument deltas observed.
    pub visible_chunks: u32,
    /// BPE tokens carried in the very first output delta (subtracted from `decode_tokens`).
    pub first_chunk_tokens: u32,
    /// BPE tokens carried in the very first visible delta.
    pub first_visible_chunk_tokens: u32,
    /// Whether the provider delivered a terminal/final usage block.
    pub usage_completeness: UsageCompleteness,
    /// Whether the response arrived as chunked SSE or a single plain JSON body.
    pub response_framing: ResponseFraming,
    /// Latest Gemini Interactions SSE event id (for `background: true` stream resume).
    pub last_event_id: Option<String>,
    /// Latest `OpenAI` Responses SSE sequence number (for `background: true` stream resume).
    pub last_sequence_number: Option<u64>,
    /// All applied HTTP 400 / header / fallback heals for capability caching.
    pub applied_heals: Vec<crate::error_policy::HealEvent>,
    /// Per-hop raw pre-stitched segments for lossless stateless continuation replay.
    pub continuation_segments: Vec<ContinuationSegment>,
    /// Provenance bound directly to this outcome (populated only when output arrives).
    pub origin: Option<TurnOriginMeta>,
    /// Whether server-side state storage was enabled for the latest hop of this outcome.
    pub store_enabled: bool,
    /// True when at least one unclosed or malformed tool-call accumulator was dropped.
    pub dropped_incomplete_tool_calls: bool,
    /// True once HTTP 200 headers arrived (request accepted and billable by the provider).
    pub dispatched: bool,
}

impl StreamOutcome {
    #[must_use]
    pub const fn is_cancelled(&self) -> bool {
        self.disposition.is_cancelled()
    }

    #[must_use]
    pub const fn is_interrupted(&self) -> bool {
        self.disposition.is_interrupted()
    }

    #[must_use]
    pub const fn is_plain_json(&self) -> bool {
        matches!(self.response_framing, ResponseFraming::PlainJson)
    }

    #[must_use]
    pub const fn has_final_usage(&self) -> bool {
        matches!(self.usage_completeness, UsageCompleteness::Final)
    }
}

/// Output of a single-pass dialect frame decode.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent single-pass frame decode flags."
)]
#[derive(Debug, Default)]
pub(in crate::providers) struct DecodedFrame<'a> {
    pub(in crate::providers) duplicate: bool,
    pub(in crate::providers) soft_terminal: bool,
    pub(in crate::providers) hard_terminal: bool,
    pub(in crate::providers) is_gemini_summary: bool,
    pub(in crate::providers) thinking: Option<Cow<'a, str>>,
    pub(in crate::providers) text: Option<Cow<'a, str>>,
    pub(in crate::providers) finish: Option<FinishKind>,
    pub(in crate::providers) error_message: Option<String>,
}

impl DecodedFrame<'_> {
    pub(in crate::providers) fn duplicate() -> Self {
        Self {
            duplicate: true,
            ..Self::default()
        }
    }

    pub(in crate::providers) fn mark_hard(&mut self) {
        self.soft_terminal = true;
        self.hard_terminal = true;
    }
}

/// Updates an optional owned string in place, reusing capacity and skipping copies when unchanged.
pub(in crate::providers) fn assign_opt_str(slot: &mut Option<String>, value: &str) {
    if let Some(existing) = slot.as_mut() {
        if existing != value {
            value.clone_into(existing);
        }
    } else {
        *slot = Some(value.to_owned());
    }
}

/// Ordered accumulator key ensuring numeric indices sort numerically (`0 < 1 < 2 < 10`) rather
/// than lexicographically (`"#10" < "#2"`).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum CallSlotKey {
    Index(usize),
    Id(String),
}

#[derive(Debug)]
pub(crate) enum AnthropicBlockAcc {
    Thinking {
        text: String,
        signature: String,
    },
    RedactedThinking {
        data: String,
    },
    Compaction {
        text: String,
    },
    ToolUse {
        id: String,
        name: String,
        input_json: String,
    },
    ServerToolUse,
    Ignored,
}

#[derive(Debug, Default)]
pub(crate) struct OpenAiToolAcc {
    pub(crate) call_id: String,
    pub(crate) name: String,
    pub(crate) arguments: String,
    pub(crate) thought_signature: Option<String>,
}

/// Persistent in-memory accumulator for Gemini classic `partialArgs` streaming.
#[derive(Debug, Default)]
pub(crate) struct GeminiPartialCallAcc {
    pub(crate) call_id: String,
    pub(crate) name: String,
    pub(crate) args_map: serde_json::Map<String, serde_json::Value>,
    pub(crate) raw_arguments: Option<String>,
    pub(crate) thought_signature: Option<String>,
}

/// `OpenAI` Responses output item types executed server-side by the provider.
pub(crate) const OPENAI_HOSTED_TOOL_TYPES: &[&str] = &[
    "web_search_call",
    "code_interpreter_call",
    "file_search_call",
    "image_generation_call",
    "mcp_call",
];

/// Returns `true` when an `OpenAI` Responses output item type represents a hosted server tool.
#[must_use]
pub(crate) fn is_openai_hosted_tool_type(item_type: &str) -> bool {
    OPENAI_HOSTED_TOOL_TYPES.contains(&item_type)
}

/// Keyed lifecycle ledger for in-flight provider-hosted server tools.
#[derive(Debug, Default)]
pub(crate) struct ActiveServerTools {
    active: BTreeSet<String>,
    pause_started: Option<Instant>,
}

impl ActiveServerTools {
    pub(crate) fn enter(&mut self, key: String, track_pause: bool) {
        self.active.insert(key);
        if track_pause && self.pause_started.is_none() {
            self.pause_started = Some(Instant::now());
        }
    }

    pub(crate) fn exit(&mut self, key: &str) -> (bool, u64) {
        let removed = self.active.remove(key);
        let ms = if self.active.is_empty() {
            self.take_pause_ms()
        } else {
            0
        };
        (removed, ms)
    }

    pub(crate) fn exit_first_with_prefix(&mut self, prefix: &str) -> u64 {
        let Some(matched) = self.active.iter().find(|k| k.starts_with(prefix)).cloned() else {
            return 0;
        };
        self.exit(&matched).1
    }

    pub(crate) fn clear(&mut self) -> u64 {
        self.active.clear();
        self.take_pause_ms()
    }

    #[must_use]
    pub(crate) fn is_active(&self) -> bool {
        !self.active.is_empty()
    }

    fn take_pause_ms(&mut self) -> u64 {
        self.pause_started
            .take()
            .map_or(0, |s| u64::try_from(s.elapsed().as_millis()).unwrap_or(0))
    }
}
