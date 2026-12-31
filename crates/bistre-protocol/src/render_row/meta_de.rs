//! Zero-DOM single-pass `serde::de::Visitor` decoders for `render_row::meta`.

use crate::ThinDeserialize;
use std::borrow::Cow;
use std::fmt;
use std::marker::PhantomData;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;

use crate::queries::append_json_key;
use crate::{ContextAttachmentChip, ResolvedContextItem, StoredAttachment, UI_HIDDEN_META_KEYS};

use super::meta::{ParsedNodeMeta, ParsedToolCall, SingleUsage, default_node_meta};
use super::meta_lossy::{
    LossyBool, LossyI64, LossyNonEmptyStr, LossyString, LossyStringVec, LossyU64, RawToolCallSlot,
    ReasoningBlocksHasSignature,
};

/// Parses `NodeRecord.provider_meta_json` in a single pass with zero `serde_json::Value` DOM
/// allocation, extracting all `ParsedNodeMeta` fields while building `slim_meta_json`.
pub(super) fn parse_node_meta_single_pass(raw: Option<&str>) -> ParsedNodeMeta {
    let Some(text) = raw else {
        return default_node_meta();
    };
    let mut de = serde_json::Deserializer::from_str(text);
    let visitor = NodeMetaVisitor {
        raw_len: text.len(),
        _marker: PhantomData,
    };
    if let Ok(parsed) = serde::Deserializer::deserialize_map(&mut de, visitor)
        && de.end().is_ok()
    {
        return parsed;
    }
    ParsedNodeMeta {
        slim_meta_json: Some(text.to_owned()),
        ..default_node_meta()
    }
}

/// Lazily decodes the summary-eligible string keys of a tool call's `arguments_json`.
pub(super) fn parse_tool_summary_args(arguments_json: &str) -> Option<ToolSummaryArgs> {
    match serde_json::from_str::<ToolSummaryArgs>(arguments_json) {
        Ok(args) => Some(args),
        Err(_) => None,
    }
}

/// Lazily decodes the `question` and `options` fields of an `ask_user` tool call.
pub(super) fn parse_ask_user_args(arguments_json: &str) -> Option<AskUserArgs> {
    match serde_json::from_str::<AskUserArgs>(arguments_json) {
        Ok(args) => Some(args),
        Err(_) => None,
    }
}

/// Lazily decodes the `title` and `summary` fields of an `exit_plan_mode` tool call.
pub(super) fn parse_plan_approval_args(arguments_json: &str) -> Option<PlanApprovalArgs> {
    match serde_json::from_str::<PlanApprovalArgs>(arguments_json) {
        Ok(args) => Some(args),
        Err(_) => None,
    }
}

#[derive(Default, ThinDeserialize)]
pub(super) struct ToolSummaryArgs {
    #[thin_serde(default)]
    pub path: LossyString,
    #[thin_serde(default)]
    pub from: LossyString,
    #[thin_serde(default)]
    pub pattern: LossyString,
    #[thin_serde(default)]
    pub command: LossyString,
    #[thin_serde(default)]
    pub url: LossyString,
    #[thin_serde(default)]
    pub query: LossyString,
}

#[derive(Default, ThinDeserialize)]
pub(super) struct AskUserArgs {
    #[thin_serde(default)]
    pub question: LossyString,
    #[thin_serde(default)]
    pub options: LossyStringVec,
}

#[derive(Default, ThinDeserialize)]
pub(super) struct PlanApprovalArgs {
    #[thin_serde(default)]
    pub title: LossyString,
    #[thin_serde(default)]
    pub summary: LossyString,
}

struct NodeMetaVisitor<'a> {
    raw_len: usize,
    _marker: PhantomData<&'a ()>,
}

impl<'de> Visitor<'de> for NodeMetaVisitor<'de> {
    type Value = ParsedNodeMeta;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut acc = NodeMetaAcc::new(self.raw_len);
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            acc.visit_entry(key.as_ref(), &mut map)?;
        }
        Ok(acc.finish())
    }
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Tracks single-pass metadata presence and signature flags."
)]
#[derive(Default)]
struct NodeMetaAcc {
    out: ParsedNodeMeta,
    slim: String,
    first_slim: bool,
    risk_tier: Option<String>,
    model_id: Option<String>,
    model_fallback: Option<String>,
    thinking_text: Option<String>,
    reasoning_text: Option<String>,
    thought_sig: bool,
    reasoning_sig: bool,
    block_sig: bool,
    has_usage_key: bool,
    nested_usage: Option<RawUsageFields>,
    top_usage: RawUsageFields,
}

impl NodeMetaAcc {
    fn new(raw_len: usize) -> Self {
        let mut slim = String::with_capacity(raw_len.clamp(2, 256));
        slim.push('{');
        Self {
            out: default_node_meta(),
            slim,
            first_slim: true,
            ..Self::default()
        }
    }

    fn visit_entry<'de, A: MapAccess<'de>>(
        &mut self,
        key: &str,
        map: &mut A,
    ) -> Result<(), A::Error> {
        match key {
            "attachments" => {
                let raw_atts: &'de RawValue = map.next_value()?;
                match serde_json::from_str::<Vec<StoredAttachment>>(raw_atts.get()) {
                    Ok(v) => self.out.attachments = v,
                    Err(err) => tracing::debug!(error = %err, "parse node attachments failed"),
                }
            }
            "context_attachments" => {
                let raw_ctx: &'de RawValue = map.next_value()?;
                match serde_json::from_str::<Vec<ResolvedContextItem>>(raw_ctx.get()) {
                    Ok(items) => {
                        self.out.context_chips = items
                            .iter()
                            .filter(|item| item.ok && !item.content.trim().is_empty())
                            .map(ContextAttachmentChip::from)
                            .collect();
                    }
                    Err(err) => {
                        tracing::debug!(error = %err, "parse node context attachments failed");
                    }
                }
            }
            "reasoning_blocks" => {
                let ReasoningBlocksHasSignature(has_sig) = map.next_value()?;
                self.block_sig = has_sig;
            }
            k if UI_HIDDEN_META_KEYS.contains(&k) => {
                let _ignored: IgnoredAny = map.next_value()?;
            }
            k => {
                let raw_val: &'de RawValue = map.next_value()?;
                let trimmed = raw_val.get().trim();
                self.push_slim(k, trimmed);
                self.apply_visible_field(k, trimmed);
            }
        }
        Ok(())
    }

    fn push_slim(&mut self, key: &str, trimmed: &str) {
        if !self.first_slim {
            self.slim.push(',');
        }
        self.first_slim = false;
        append_json_key(&mut self.slim, key);
        self.slim.push_str(trimmed);
    }

    fn apply_visible_field(&mut self, key: &str, trimmed: &str) {
        match key {
            "interrupted" => self.out.interrupted = trimmed == "true",
            "truncated" => self.out.truncated = trimmed == "true",
            "goal_check" => self.out.goal_check = trimmed == "true",
            "bg_task_wakeup" => self.out.bg_task_wakeup = trimmed == "true",
            "duration_ms" => self.out.duration_ms = parse_u64(trimmed).unwrap_or(0),
            "thinking_duration_ms" => {
                self.out.thinking_duration_ms = parse_u64(trimmed).unwrap_or(0);
            }
            "compacted_count" => self.out.compacted_count = parse_u64(trimmed).unwrap_or(0),
            "risk_tier" => self.risk_tier = parse_non_empty_str(trimmed),
            "diff_text" => self.out.diff_text = parse_non_empty_str(trimmed),
            "checkpoint_id" => self.out.checkpoint_id = parse_non_empty_str(trimmed),
            "model_id" => self.model_id = parse_str(trimmed),
            "model" => self.model_fallback = parse_str(trimmed),
            "thinking_text" => self.thinking_text = parse_str(trimmed),
            "reasoning_text" => self.reasoning_text = parse_str(trimmed),
            "thought_signature" => self.thought_sig = is_non_empty_json_str(trimmed),
            "reasoning_signature" => self.reasoning_sig = is_non_empty_json_str(trimmed),
            "tool_calls" => self.out.calls = parse_tool_calls(trimmed),
            "tool_result" => self.apply_tool_result(trimmed),
            "usage" => {
                self.has_usage_key = true;
                self.nested_usage = parse_usage_obj(trimmed);
            }
            _ => self.top_usage.apply_field(key, trimmed),
        }
    }

    fn apply_tool_result(&mut self, trimmed: &str) {
        if let Ok(res) = serde_json::from_str::<RawToolResult>(trimmed) {
            self.out.result_call_id = res.call_id.0.unwrap_or_default();
            self.out.result_name = res.name.0.unwrap_or_default();
            self.out.is_error = res.is_error.0 == Some(true);
        } else {
            self.out.result_call_id.clear();
            self.out.result_name.clear();
            self.out.is_error = false;
        }
    }

    fn finish(mut self) -> ParsedNodeMeta {
        self.slim.push('}');
        self.out.slim_meta_json = Some(self.slim);
        if let Some(tier) = self.risk_tier {
            self.out.risk_tier = tier;
        }
        self.out.model_id = self.model_id.or(self.model_fallback).unwrap_or_default();
        self.out.thinking_text = self
            .thinking_text
            .or(self.reasoning_text)
            .unwrap_or_default();
        self.out.has_signature = self.thought_sig || self.reasoning_sig || self.block_sig;
        self.out.usage = match self.nested_usage.as_ref() {
            Some(nested) => nested.to_single_usage(self.has_usage_key, Some(&self.top_usage)),
            None => self.top_usage.to_single_usage(self.has_usage_key, None),
        };
        self.out
    }
}

#[derive(Default)]
struct RawUsageFields {
    input_tokens: u64,
    output_tokens: u64,
    cached_input_tokens: u64,
    cache_creation_input_tokens: u64,
    reasoning_tokens: u64,
    has_estimated_cost_micros: bool,
    estimated_cost_micros: Option<i64>,
    cost_micros: Option<i64>,
    cost_known: Option<bool>,
    usage_estimated: Option<bool>,
    elapsed_ms: u64,
    decode_ms: u64,
    decode_tokens: u64,
    decode_tokens_net: Option<bool>,
    output_chunks: u64,
    first_token_ms: u64,
    first_visible_ms: u64,
}

impl RawUsageFields {
    fn apply_field(&mut self, key: &str, trimmed: &str) {
        match key {
            "input_tokens" => self.input_tokens = parse_u64(trimmed).unwrap_or(0),
            "output_tokens" => self.output_tokens = parse_u64(trimmed).unwrap_or(0),
            "cached_input_tokens" => self.cached_input_tokens = parse_u64(trimmed).unwrap_or(0),
            "cache_creation_input_tokens" => {
                self.cache_creation_input_tokens = parse_u64(trimmed).unwrap_or(0);
            }
            "reasoning_tokens" => self.reasoning_tokens = parse_u64(trimmed).unwrap_or(0),
            "estimated_cost_micros" => {
                self.has_estimated_cost_micros = true;
                self.estimated_cost_micros = parse_i64(trimmed);
            }
            "cost_micros" => self.cost_micros = parse_i64(trimmed),
            "cost_known" => self.cost_known = parse_bool(trimmed),
            "usage_estimated" => self.usage_estimated = parse_bool(trimmed),
            "elapsed_ms" => self.elapsed_ms = parse_u64(trimmed).unwrap_or(0),
            "decode_ms" => self.decode_ms = parse_u64(trimmed).unwrap_or(0),
            "decode_tokens" => self.decode_tokens = parse_u64(trimmed).unwrap_or(0),
            "decode_tokens_net" => self.decode_tokens_net = parse_bool(trimmed),
            "output_chunks" => self.output_chunks = parse_u64(trimmed).unwrap_or(0),
            "first_token_ms" => self.first_token_ms = parse_u64(trimmed).unwrap_or(0),
            "first_visible_ms" => self.first_visible_ms = parse_u64(trimmed).unwrap_or(0),
            _ => {}
        }
    }

    fn to_single_usage(
        &self,
        has_usage_key: bool,
        fallback_timing: Option<&Self>,
    ) -> Option<SingleUsage> {
        let cost_micros = if self.has_estimated_cost_micros {
            self.estimated_cost_micros.unwrap_or(0)
        } else {
            self.cost_micros.unwrap_or(0)
        };
        let has_any =
            self.input_tokens > 0 || self.output_tokens > 0 || cost_micros > 0 || has_usage_key;
        if !has_any {
            return None;
        }
        let pick_u64 = |primary: u64, get: fn(&Self) -> u64| {
            if primary > 0 {
                primary
            } else {
                fallback_timing.map_or(0, get)
            }
        };
        Some(SingleUsage {
            input_tokens: self.input_tokens,
            output_tokens: self.output_tokens,
            cached_input_tokens: self.cached_input_tokens,
            cache_creation_input_tokens: self.cache_creation_input_tokens,
            reasoning_tokens: self.reasoning_tokens,
            cost_micros,
            cost_known: self.cost_known.unwrap_or(cost_micros > 0),
            usage_estimated: self.usage_estimated.unwrap_or(false),
            elapsed_ms: pick_u64(self.elapsed_ms, |f| f.elapsed_ms),
            decode_ms: pick_u64(self.decode_ms, |f| f.decode_ms),
            decode_tokens: pick_u64(self.decode_tokens, |f| f.decode_tokens),
            decode_tokens_net: self
                .decode_tokens_net
                .or_else(|| fallback_timing.and_then(|f| f.decode_tokens_net))
                .unwrap_or(false),
            output_chunks: pick_u64(self.output_chunks, |f| f.output_chunks),
            first_token_ms: pick_u64(self.first_token_ms, |f| f.first_token_ms),
            first_visible_ms: pick_u64(self.first_visible_ms, |f| f.first_visible_ms),
        })
    }
}

fn parse_usage_obj(trimmed: &str) -> Option<RawUsageFields> {
    let mut de = serde_json::Deserializer::from_str(trimmed);
    if let Ok(fields) = serde::Deserializer::deserialize_map(&mut de, UsageObjVisitor)
        && de.end().is_ok()
    {
        return Some(fields);
    }
    None
}

struct UsageObjVisitor;

impl<'de> Visitor<'de> for UsageObjVisitor {
    type Value = RawUsageFields;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a usage JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut f = RawUsageFields::default();
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            match key.as_ref() {
                "input_tokens" => f.input_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "output_tokens" => f.output_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "cached_input_tokens" => {
                    f.cached_input_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0);
                }
                "cache_creation_input_tokens" => {
                    f.cache_creation_input_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0);
                }
                "reasoning_tokens" => {
                    f.reasoning_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0);
                }
                "estimated_cost_micros" => {
                    f.has_estimated_cost_micros = true;
                    f.estimated_cost_micros = map.next_value::<LossyI64>()?.0;
                }
                "cost_micros" => f.cost_micros = map.next_value::<LossyI64>()?.0,
                "cost_known" => f.cost_known = map.next_value::<LossyBool>()?.0,
                "usage_estimated" => f.usage_estimated = map.next_value::<LossyBool>()?.0,
                "elapsed_ms" => f.elapsed_ms = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "decode_ms" => f.decode_ms = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "decode_tokens" => f.decode_tokens = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "decode_tokens_net" => f.decode_tokens_net = map.next_value::<LossyBool>()?.0,
                "output_chunks" => f.output_chunks = map.next_value::<LossyU64>()?.0.unwrap_or(0),
                "first_token_ms" => {
                    f.first_token_ms = map.next_value::<LossyU64>()?.0.unwrap_or(0);
                }
                "first_visible_ms" => {
                    f.first_visible_ms = map.next_value::<LossyU64>()?.0.unwrap_or(0);
                }
                _ => {
                    let _ignored: IgnoredAny = map.next_value()?;
                }
            }
        }
        Ok(f)
    }
}

fn parse_tool_calls(trimmed: &str) -> Vec<ParsedToolCall> {
    let mut de = serde_json::Deserializer::from_str(trimmed);
    if let Ok(calls) = serde::Deserializer::deserialize_seq(&mut de, ToolCallsVisitor)
        && de.end().is_ok()
    {
        return calls;
    }
    Vec::new()
}

struct ToolCallsVisitor;

impl<'de> Visitor<'de> for ToolCallsVisitor {
    type Value = Vec<ParsedToolCall>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a tool_calls JSON array")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        while let Some(RawToolCallSlot(item)) = seq.next_element()? {
            if let Some(call) = item {
                out.push(call);
            }
        }
        Ok(out)
    }
}

#[derive(Default, ThinDeserialize)]
struct RawToolResult {
    #[thin_serde(default)]
    call_id: LossyString,
    #[thin_serde(default)]
    name: LossyString,
    #[thin_serde(default)]
    is_error: LossyBool,
}

fn parse_str(trimmed: &str) -> Option<String> {
    match serde_json::from_str::<String>(trimmed) {
        Ok(s) => Some(s),
        Err(_) => None,
    }
}

fn parse_non_empty_str(trimmed: &str) -> Option<String> {
    parse_str(trimmed).filter(|s| !s.is_empty())
}

fn is_non_empty_json_str(trimmed: &str) -> bool {
    match serde_json::from_str::<LossyNonEmptyStr>(trimmed) {
        Ok(LossyNonEmptyStr(non_empty)) => non_empty,
        Err(_) => false,
    }
}

fn parse_u64(trimmed: &str) -> Option<u64> {
    match serde_json::from_str::<u64>(trimmed) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn parse_i64(trimmed: &str) -> Option<i64> {
    match serde_json::from_str::<i64>(trimmed) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn parse_bool(trimmed: &str) -> Option<bool> {
    match trimmed {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}
