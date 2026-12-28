//! Provider `/models` catalog parsing, shared zero-DOM usage/annotation wire structs,
//! and test inspection entry points backed by the single-pass dialect decoders.

use std::fmt;
use std::marker::PhantomData;

use bistre_protocol::finish::{OptStr, OptU64};
use bistre_protocol::{MapDeserialize, ProviderDialect, ProviderModelInfo, UsageMetrics};
use serde::Deserialize;
use serde::de::{Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::grounding::GroundingCollector;
#[cfg(test)]
use crate::wire_stream::StreamState;

struct LenientObject<T>(Option<T>);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientObject<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjVisitor<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for ObjVisitor<T> {
            type Value = LenientObject<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                T::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(|v| LenientObject(Some(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientObject(None))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
        }
        deserializer.deserialize_any(ObjVisitor(PhantomData))
    }
}

struct LenientObjectArray<T>(Option<Vec<T>>);

impl<T> Default for LenientObjectArray<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientObjectArray<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ArrVisitor<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for ArrVisitor<T> {
            type Value = LenientObjectArray<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(LenientObject(item)) = seq.next_element::<LenientObject<T>>()? {
                    if let Some(val) = item {
                        out.push(val);
                    }
                }
                Ok(LenientObjectArray(Some(out)))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientObjectArray(None))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
        }
        deserializer.deserialize_any(ArrVisitor(PhantomData))
    }
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ModelsEnvelope<'a> {
    models: LenientObjectArray<ModelEntry<'a>>,
    data: LenientObjectArray<ModelEntry<'a>>,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ModelEntry<'a> {
    id: OptStr<'a>,
    name: OptStr<'a>,
    #[serde(rename = "displayName")]
    display_name_camel: OptStr<'a>,
    display_name: OptStr<'a>,
}

/// Parses live `/models` JSON directly from `&str` across Big 3 + `OpenAI`-compatible/Ollama
/// endpoints without allocating a `serde_json::Value` DOM tree.
pub(crate) fn parse_models_payload_str(
    dialect: ProviderDialect,
    raw: &str,
) -> Result<Vec<ProviderModelInfo>, serde_json::Error> {
    let mut out = Vec::new();
    match dialect {
        ProviderDialect::GoogleGemini => {
            if let LenientObject(Some(env)) =
                serde_json::from_str::<LenientObject<ModelsEnvelope<'_>>>(raw)?
                && let Some(items) = env.models.0
            {
                for item in items {
                    let Some(raw_name) = item.name.as_deref() else {
                        continue;
                    };
                    let id = raw_name.strip_prefix("models/").unwrap_or(raw_name);
                    let display = item.display_name_camel.as_deref().unwrap_or(id);
                    out.push(ProviderModelInfo::basic(id.to_owned(), display.to_owned()));
                }
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {
            if let LenientObject(Some(env)) =
                serde_json::from_str::<LenientObject<ModelsEnvelope<'_>>>(raw)?
            {
                if let Some(items) = env.data.0 {
                    for item in items {
                        let Some(id) = item.id.as_deref() else {
                            continue;
                        };
                        let display = item.display_name.as_deref().unwrap_or(id);
                        out.push(ProviderModelInfo::basic(id.to_owned(), display.to_owned()));
                    }
                } else if let Some(items) = env.models.0 {
                    for item in items {
                        let Some(id) = item.name.as_deref().or(item.id.as_deref()) else {
                            continue;
                        };
                        out.push(ProviderModelInfo::basic(id.to_owned(), id.to_owned()));
                    }
                }
            }
        }
        ProviderDialect::Unknown => {
            let _ignored: IgnoredAny = serde_json::from_str(raw)?;
        }
    }
    bistre_protocol::sort_by_thin(&mut out, &mut |a, b| a.id.cmp(&b.id));
    out.dedup_by(|a, b| a.id == b.id);
    Ok(out)
}

/// Parses live `/models` JSON from a `serde_json::Value` in tests via [`parse_models_payload_str`].
#[cfg(test)]
pub(crate) fn parse_models_payload(
    dialect: ProviderDialect,
    body: &serde_json::Value,
) -> Vec<ProviderModelInfo> {
    crate::ok_opt(parse_models_payload_str(dialect, &body.to_string())).unwrap_or_default()
}

/// Shared zero-DOM grounding annotation / citation wire struct across all 4 dialects.
#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct WireAnnotation<'a> {
    #[serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) url: OptStr<'a>,
    pub(super) title: OptStr<'a>,
    pub(super) cited_text: OptStr<'a>,
    pub(super) url_citation: Option<WireNestedCitation<'a>>,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct WireNestedCitation<'a> {
    pub(super) url: OptStr<'a>,
    pub(super) title: OptStr<'a>,
}

pub(super) fn absorb_wire_annotation(grounding: &mut GroundingCollector, ann: &WireAnnotation<'_>) {
    if !matches!(
        ann.kind.as_deref(),
        Some("url_citation" | "web_search_result" | "web_search_result_location")
    ) {
        return;
    }
    let url = ann
        .url_citation
        .as_ref()
        .and_then(|n| n.url.as_deref())
        .or(ann.url.as_deref())
        .unwrap_or("");
    let title = ann
        .url_citation
        .as_ref()
        .and_then(|n| n.title.as_deref())
        .or(ann.title.as_deref())
        .unwrap_or("");
    grounding.push(url, title, ann.cited_text.as_deref());
}

#[derive(Default, MapDeserialize)]
#[serde(default)]
pub(super) struct WireCacheWriteDetails {
    pub(super) ttl_12h_tokens: OptU64,
}

#[derive(Default, MapDeserialize)]
#[serde(default)]
pub(super) struct WireInputTokenDetails {
    pub(super) cached_tokens: OptU64,
    pub(super) cache_write_tokens: OptU64,
    pub(super) cache_write_tokens_details: Option<WireCacheWriteDetails>,
}

#[derive(Default, MapDeserialize)]
#[serde(default)]
pub(super) struct WireOutputTokenDetails {
    #[serde(rename = "reasoning_tokens")]
    pub(super) reasoning: OptU64,
    #[serde(rename = "image_tokens")]
    pub(super) image: OptU64,
    #[serde(rename = "audio_tokens")]
    pub(super) audio: OptU64,
}

#[derive(Default, MapDeserialize)]
#[serde(default)]
pub(super) struct WireAnthropicCacheCreation {
    pub(super) ephemeral_1h_input_tokens: OptU64,
}

#[derive(Default, MapDeserialize)]
#[serde(default)]
pub(super) struct WireAnthropicServerToolUse {
    pub(super) web_search_requests: OptU64,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct WireGeminiModalityToken<'a> {
    pub(super) modality: OptStr<'a>,
    #[serde(rename = "tokenCount")]
    pub(super) token_count_camel: OptU64,
    pub(super) token_count: OptU64,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct WireUsage<'a> {
    pub(super) input_tokens: OptU64,
    pub(super) prompt_tokens: OptU64,
    pub(super) output_tokens: OptU64,
    pub(super) completion_tokens: OptU64,
    pub(super) input_tokens_details: Option<WireInputTokenDetails>,
    pub(super) prompt_tokens_details: Option<WireInputTokenDetails>,
    pub(super) output_tokens_details: Option<WireOutputTokenDetails>,
    pub(super) completion_tokens_details: Option<WireOutputTokenDetails>,
    pub(super) cache_read_input_tokens: OptU64,
    pub(super) cache_creation_input_tokens: OptU64,
    pub(super) cache_creation: Option<WireAnthropicCacheCreation>,
    pub(super) server_tool_use: Option<WireAnthropicServerToolUse>,
    pub(super) speed: OptStr<'a>,
    pub(super) service_tier: OptStr<'a>,
    #[serde(rename = "promptTokenCount")]
    pub(super) prompt_token_count: OptU64,
    pub(super) total_input_tokens: OptU64,
    #[serde(rename = "candidatesTokenCount")]
    pub(super) candidates_token_count: OptU64,
    pub(super) total_output_tokens: OptU64,
    #[serde(rename = "cachedContentTokenCount")]
    pub(super) cached_content_token_count: OptU64,
    pub(super) total_cached_tokens: OptU64,
    #[serde(rename = "thoughtsTokenCount")]
    pub(super) thoughts_token_count: OptU64,
    pub(super) total_thought_tokens: OptU64,
    pub(super) initial_input_tokens: OptU64,
    #[serde(rename = "candidatesTokensDetails")]
    pub(super) candidates_tokens_details_camel: Option<Vec<WireGeminiModalityToken<'a>>>,
    pub(super) candidates_tokens_details: Option<Vec<WireGeminiModalityToken<'a>>>,
}

pub(super) fn merge_service_tier_str(tier: Option<&str>, usage: &mut UsageMetrics) {
    if let Some(tier) = tier {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
}

pub(super) fn merge_media_output_tokens(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
    if let Some(d) = u
        .completion_tokens_details
        .as_ref()
        .or(u.output_tokens_details.as_ref())
    {
        if let Some(v) = d.image.get() {
            usage.output_image_tokens = v;
        }
        if let Some(v) = d.audio.get() {
            usage.output_audio_tokens = v;
        }
    }
    if let Some(list) = u
        .candidates_tokens_details_camel
        .as_deref()
        .or(u.candidates_tokens_details.as_deref())
    {
        let count = |m: &str| -> u64 {
            list.iter()
                .filter(|e| e.modality.as_deref() == Some(m))
                .filter_map(|e| e.token_count_camel.get().or(e.token_count.get()))
                .sum()
        };
        usage.output_image_tokens = count("IMAGE");
        usage.output_audio_tokens = count("AUDIO");
    }
}

pub(super) fn merge_openai_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
    merge_media_output_tokens(u, usage);
    if let Some(v) = u.input_tokens.get().or(u.prompt_tokens.get()) {
        usage.input_tokens = v;
    }
    if let Some(v) = u.output_tokens.get().or(u.completion_tokens.get()) {
        usage.output_tokens = v;
    }
    if let Some(d) = u
        .input_tokens_details
        .as_ref()
        .or(u.prompt_tokens_details.as_ref())
    {
        if let Some(v) = d.cached_tokens.get() {
            usage.cached_input_tokens = v;
        }
        if let Some(v) = d.cache_write_tokens.get() {
            usage.cache_creation_input_tokens = v;
        }
        if let Some(v) = d
            .cache_write_tokens_details
            .as_ref()
            .and_then(|w| w.ttl_12h_tokens.get())
        {
            usage.cache_creation_1h_input_tokens = v;
        }
    }
    if let Some(d) = u
        .output_tokens_details
        .as_ref()
        .or(u.completion_tokens_details.as_ref())
        && let Some(v) = d.reasoning.get()
    {
        usage.reasoning_tokens = v;
    }
}

pub(super) fn merge_anthropic_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
    if let Some(v) = u.input_tokens.get() {
        usage.input_tokens = v;
    }
    if let Some(v) = u.output_tokens.get() {
        usage.output_tokens = v;
    }
    if let Some(v) = u.cache_read_input_tokens.get() {
        usage.cached_input_tokens = v;
    }
    if let Some(v) = u.cache_creation_input_tokens.get() {
        usage.cache_creation_input_tokens = v;
    }
    if let Some(v) = u
        .cache_creation
        .as_ref()
        .and_then(|c| c.ephemeral_1h_input_tokens.get())
    {
        usage.cache_creation_1h_input_tokens = v;
    }
    if let Some(v) = u
        .server_tool_use
        .as_ref()
        .and_then(|s| s.web_search_requests.get())
    {
        usage.web_searches = v;
    }
    if u.speed
        .as_deref()
        .is_some_and(|s| s.eq_ignore_ascii_case("fast"))
    {
        usage.fast_speed = true;
    }
    merge_service_tier_str(u.service_tier.as_deref(), usage);
}

pub(super) fn merge_gemini_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
    merge_media_output_tokens(u, usage);
    if let Some(v) = u
        .prompt_token_count
        .get()
        .or(u.total_input_tokens.get())
        .or(u.input_tokens.get())
    {
        usage.input_tokens = v;
    }
    if let Some(v) = u
        .candidates_token_count
        .get()
        .or(u.total_output_tokens.get())
        .or(u.output_tokens.get())
    {
        usage.output_tokens = v;
    }
    if let Some(v) = u
        .cached_content_token_count
        .get()
        .or(u.total_cached_tokens.get())
    {
        usage.cached_input_tokens = v;
    }
    if let Some(v) = u
        .thoughts_token_count
        .get()
        .or(u.total_thought_tokens.get())
    {
        usage.reasoning_tokens = v;
    }
    if let Some(v) = u.initial_input_tokens.get() {
        usage.initial_input_tokens = v;
    }
}

/// Returns `true` when `raw` is a JSON object with at least one member (zero-DOM).
pub(super) fn is_non_empty_json_object(raw: &str) -> bool {
    let trimmed = raw.trim();
    let Some(rest) = trimmed.strip_prefix('{') else {
        return false;
    };
    !rest.trim_start().starts_with('}')
}

/// Converts an optional `u64` wire index into `usize`, falling back to `default`.
pub(super) fn opt_usize_index(v: Option<u64>, default: usize) -> usize {
    v.and_then(|n| crate::ok_opt(usize::try_from(n)))
        .unwrap_or(default)
}

/// Extracts incremental text delta (or non-streaming plain-JSON reply text) across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_delta(dialect: ProviderDialect, json_str: &str) -> Option<String> {
    let mut state = StreamState::default();
    match state.decode_payload_once(dialect, false, json_str) {
        Ok(d) => d.text,
        Err(_) => None,
    }
}

/// Extracts incremental text delta on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn delta_of_frame(dialect: ProviderDialect, val: &serde_json::Value) -> Option<String> {
    extract_sse_delta(dialect, &val.to_string())
}

/// Extracts incremental reasoning/thinking deltas across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_thinking_delta(
    dialect: ProviderDialect,
    json_str: &str,
) -> Option<String> {
    let mut state = StreamState::default();
    match state.decode_payload_once(dialect, false, json_str) {
        Ok(d) => d.thinking,
        Err(_) => None,
    }
}

/// Extracts incremental reasoning/thinking delta on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn thinking_delta_of_frame(
    dialect: ProviderDialect,
    val: &serde_json::Value,
) -> Option<String> {
    extract_sse_thinking_delta(dialect, &val.to_string())
}

/// Extracts exact integer token counts from SSE lifecycle frames across all 4 supported dialects.
#[cfg(test)]
pub(crate) fn merge_sse_usage(dialect: ProviderDialect, json_str: &str, usage: &mut UsageMetrics) {
    let mut state = StreamState::default();
    core::mem::swap(&mut state.out.usage, usage);
    let _decoded = state.decode_payload_once(dialect, false, json_str);
    core::mem::swap(&mut state.out.usage, usage);
}

/// Merges usage metrics on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn merge_usage_of_frame(
    dialect: ProviderDialect,
    val: &serde_json::Value,
    usage: &mut UsageMetrics,
) {
    merge_sse_usage(dialect, &val.to_string(), usage);
}

/// Returns `true` when `payload` is the dialect's end-of-reply marker.
#[cfg(test)]
pub(crate) fn is_terminal_event(dialect: ProviderDialect, payload: &str) -> bool {
    if payload.trim() == "[DONE]" {
        return true;
    }
    let mut state = StreamState::default();
    state
        .decode_payload_once(dialect, false, payload)
        .is_ok_and(|d| d.soft_terminal)
}

/// Returns `true` when a frame is a soft or hard terminal frame for `dialect`.
#[cfg(test)]
pub(crate) fn is_terminal_frame(dialect: ProviderDialect, val: &serde_json::Value) -> bool {
    is_terminal_event(dialect, &val.to_string())
}

/// Returns `true` for unambiguous end-of-stream frames after which no further SSE frames
/// (including trailing usage frames) can arrive, so keep-alive proxies cannot stall EOF reads.
#[cfg(test)]
pub(crate) fn is_hard_terminal_frame(dialect: ProviderDialect, val: &serde_json::Value) -> bool {
    let mut state = StreamState::default();
    state
        .decode_payload_once(dialect, false, &val.to_string())
        .is_ok_and(|d| d.hard_terminal)
}
