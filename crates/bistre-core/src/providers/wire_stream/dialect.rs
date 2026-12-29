//! Closed per-dialect SSE accumulator state and bounded Gemini event ID ring window.

use std::collections::{BTreeMap, HashSet, VecDeque};
use std::sync::Arc;

use bistre_protocol::ProviderDialect;

use super::outcome::{AnthropicBlockAcc, CallSlotKey, GeminiPartialCallAcc, OpenAiToolAcc};

/// Maximum Gemini Interactions SSE event IDs retained for duplicate suppression per stream.
pub(crate) const GEMINI_EVENT_ID_WINDOW: usize = 8_192;

/// Bounded FIFO deduplication window for Gemini Interactions SSE event IDs.
#[derive(Debug, Default)]
pub(crate) struct GeminiEventIdWindow {
    order: VecDeque<Arc<str>>,
    set: HashSet<Arc<str>>,
}

impl GeminiEventIdWindow {
    /// Returns `true` when `ev_id` is already present in the active 8192-entry window.
    /// Otherwise inserts it, evicting the oldest entry once full, and returns `false`.
    pub(crate) fn insert_or_duplicate(&mut self, ev_id: &str) -> bool {
        if self.set.contains(ev_id) {
            return true;
        }
        if self.order.len() >= GEMINI_EVENT_ID_WINDOW
            && let Some(evicted) = self.order.pop_front()
        {
            self.set.remove(&evicted);
        }
        let shared: Arc<str> = Arc::from(ev_id);
        self.order.push_back(Arc::clone(&shared));
        self.set.insert(shared);
        false
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.set.len()
    }
}

/// `OpenAI` Responses SSE accumulator state.
#[derive(Debug, Default)]
pub(crate) struct OpenAiAcc {
    pub(crate) calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    pub(crate) streamed_calls: bool,
    pub(crate) highest_sequence_number: Option<u64>,
}

/// Anthropic Messages SSE accumulator state.
#[derive(Debug, Default)]
pub(crate) struct AnthropicAcc {
    pub(crate) blocks: BTreeMap<usize, AnthropicBlockAcc>,
    pub(crate) message_delta_seen: bool,
    pub(crate) message_stop_seen: bool,
}

impl AnthropicAcc {
    /// Appends a streamed `thinking_delta` to block `idx`, creating a thinking slot if absent.
    pub(crate) fn append_thinking_delta(&mut self, idx: usize, delta: &str) {
        match self.blocks.get_mut(&idx) {
            Some(AnthropicBlockAcc::Thinking { text, .. }) => text.push_str(delta),
            Some(
                AnthropicBlockAcc::RedactedThinking { .. }
                | AnthropicBlockAcc::Compaction { .. }
                | AnthropicBlockAcc::ToolUse { .. }
                | AnthropicBlockAcc::ServerToolUse
                | AnthropicBlockAcc::Ignored,
            ) => {}
            None => {
                self.blocks.insert(
                    idx,
                    AnthropicBlockAcc::Thinking {
                        text: delta.to_owned(),
                        signature: String::new(),
                    },
                );
            }
        }
    }

    /// Appends a streamed `signature_delta` to block `idx`, creating a thinking slot if absent.
    pub(crate) fn append_signature_delta(&mut self, idx: usize, delta: &str) {
        match self.blocks.get_mut(&idx) {
            Some(AnthropicBlockAcc::Thinking { signature, .. }) => signature.push_str(delta),
            Some(
                AnthropicBlockAcc::RedactedThinking { .. }
                | AnthropicBlockAcc::Compaction { .. }
                | AnthropicBlockAcc::ToolUse { .. }
                | AnthropicBlockAcc::ServerToolUse
                | AnthropicBlockAcc::Ignored,
            ) => {}
            None => {
                self.blocks.insert(
                    idx,
                    AnthropicBlockAcc::Thinking {
                        text: String::new(),
                        signature: delta.to_owned(),
                    },
                );
            }
        }
    }

    /// Appends a streamed `input_json_delta` to a `ToolUse` block and returns `true` when
    /// a non-empty tool-argument delta was recorded.
    pub(crate) fn append_tool_input_delta(&mut self, idx: usize, delta: &str) -> bool {
        match self.blocks.get_mut(&idx) {
            Some(AnthropicBlockAcc::ToolUse { input_json, .. }) => {
                input_json.push_str(delta);
                !delta.is_empty()
            }
            Some(
                AnthropicBlockAcc::ServerToolUse
                | AnthropicBlockAcc::Thinking { .. }
                | AnthropicBlockAcc::RedactedThinking { .. }
                | AnthropicBlockAcc::Compaction { .. }
                | AnthropicBlockAcc::Ignored,
            ) => false,
            None => {
                self.blocks.insert(
                    idx,
                    AnthropicBlockAcc::ToolUse {
                        id: String::new(),
                        name: String::new(),
                        input_json: delta.to_owned(),
                    },
                );
                !delta.is_empty()
            }
        }
    }

    /// Appends a streamed `compaction_delta` to block `idx`, creating a compaction slot if absent.
    pub(crate) fn append_compaction_delta(&mut self, idx: usize, delta: &str) {
        match self.blocks.get_mut(&idx) {
            Some(AnthropicBlockAcc::Compaction { text }) => text.push_str(delta),
            Some(
                AnthropicBlockAcc::Thinking { .. }
                | AnthropicBlockAcc::RedactedThinking { .. }
                | AnthropicBlockAcc::ToolUse { .. }
                | AnthropicBlockAcc::ServerToolUse
                | AnthropicBlockAcc::Ignored,
            ) => {}
            None => {
                self.blocks.insert(
                    idx,
                    AnthropicBlockAcc::Compaction {
                        text: delta.to_owned(),
                    },
                );
            }
        }
    }

    /// Returns `true` when any pending block holds non-ignored content (thinking, compaction, or tool use).
    #[must_use]
    pub(crate) fn has_pending_content(&self) -> bool {
        self.blocks
            .values()
            .any(|b| !matches!(b, AnthropicBlockAcc::Ignored))
    }
}

/// Google Gemini Interactions and classic `generateContent` accumulator state.
#[derive(Debug, Default)]
pub(crate) struct GeminiAcc {
    pub(crate) calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    pub(crate) classic_partial_call: Option<GeminiPartialCallAcc>,
    pub(crate) thought_buf: String,
    pub(crate) thought_sig: Option<String>,
    pub(crate) latest_thought_sig: Option<String>,
    /// The latest signature seen on a plain text part (classic `generateContent`).
    pub(crate) text_sig: Option<String>,
    /// One per picture part of a Gemini reply, empty when it carried no signature.
    pub(crate) picture_sigs: Vec<String>,
    /// Streamed Gemini text tracked to suppress duplicate terminal summary re-emission.
    pub(crate) streamed_text: String,
    /// Streamed Gemini thinking tracked to suppress duplicate terminal summary re-emission.
    pub(crate) streamed_thinking: String,
    pub(crate) streamed_calls: bool,
    pub(crate) seen_event_ids: GeminiEventIdWindow,
}

/// Chat Completions (`CustomOpenAi` / Chat fallback) accumulator state.
#[derive(Debug, Default)]
pub(crate) struct CustomOpenAiAcc {
    pub(crate) chat_calls_by_index: BTreeMap<usize, OpenAiToolAcc>,
    pub(crate) chat_wire_to_slot: BTreeMap<usize, usize>,
    /// `OpenRouter` `reasoning_details` fragments of this reply.
    pub(crate) reasoning_details: crate::reasoning_details::DetailsAssembler,
}

/// Closed per-dialect accumulator so a stream can hold state for only one dialect at a time.
#[derive(Debug)]
pub(crate) enum DialectAccumulator {
    OpenAi(OpenAiAcc),
    Anthropic(AnthropicAcc),
    Gemini(Box<GeminiAcc>),
    CustomOpenAi(CustomOpenAiAcc),
}

impl Default for DialectAccumulator {
    fn default() -> Self {
        Self::OpenAi(OpenAiAcc::default())
    }
}

impl DialectAccumulator {
    #[must_use]
    pub(crate) fn for_dialect(dialect: ProviderDialect) -> Self {
        match dialect {
            ProviderDialect::OpenAi | ProviderDialect::Unknown => {
                Self::OpenAi(OpenAiAcc::default())
            }
            ProviderDialect::Anthropic => Self::Anthropic(AnthropicAcc::default()),
            ProviderDialect::GoogleGemini => Self::Gemini(Box::default()),
            ProviderDialect::CustomOpenAi => Self::CustomOpenAi(CustomOpenAiAcc::default()),
        }
    }

    pub(crate) fn openai_mut(&mut self) -> &mut OpenAiAcc {
        if !matches!(self, Self::OpenAi(_)) {
            *self = Self::OpenAi(OpenAiAcc::default());
        }
        match self {
            Self::OpenAi(acc) => acc,
            _ => unreachable!("dialect was just initialized to OpenAi"),
        }
    }

    pub(crate) fn anthropic_mut(&mut self) -> &mut AnthropicAcc {
        if !matches!(self, Self::Anthropic(_)) {
            *self = Self::Anthropic(AnthropicAcc::default());
        }
        match self {
            Self::Anthropic(acc) => acc,
            _ => unreachable!("dialect was just initialized to Anthropic"),
        }
    }

    pub(crate) fn gemini_mut(&mut self) -> &mut GeminiAcc {
        if !matches!(self, Self::Gemini(_)) {
            *self = Self::Gemini(Box::default());
        }
        match self {
            Self::Gemini(acc) => acc,
            _ => unreachable!("dialect was just initialized to Gemini"),
        }
    }

    pub(crate) fn custom_openai_mut(&mut self) -> &mut CustomOpenAiAcc {
        if !matches!(self, Self::CustomOpenAi(_)) {
            *self = Self::CustomOpenAi(CustomOpenAiAcc::default());
        }
        match self {
            Self::CustomOpenAi(acc) => acc,
            _ => unreachable!("dialect was just initialized to CustomOpenAi"),
        }
    }

    #[cfg(test)]
    pub(crate) const fn openai(&self) -> Option<&OpenAiAcc> {
        match self {
            Self::OpenAi(acc) => Some(acc),
            Self::Anthropic(_) | Self::Gemini(_) | Self::CustomOpenAi(_) => None,
        }
    }

    pub(crate) fn gemini(&self) -> Option<&GeminiAcc> {
        match self {
            Self::Gemini(acc) => Some(acc),
            Self::OpenAi(_) | Self::Anthropic(_) | Self::CustomOpenAi(_) => None,
        }
    }
}
