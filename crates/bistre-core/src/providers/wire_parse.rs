//! Provider `/models` catalog parsing, shared JSON/usage helpers, and thin stateless frame
//! inspection entry points backed by the single-pass dialect decoders.

use std::fmt;
use std::marker::PhantomData;

use bistre_protocol::{ProviderDialect, ProviderModelInfo, UsageMetrics};
use serde::Deserialize;
use serde::de::{Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

#[cfg(test)]
use crate::wire_stream::StreamState;

#[derive(Default)]
struct LenientOptStr(Option<String>);

impl<'de> Deserialize<'de> for LenientOptStr {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StrVisitor;
        impl<'de> Visitor<'de> for StrVisitor {
            type Value = LenientOptStr;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(v)))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientOptStr(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientOptStr(None))
            }
        }
        deserializer.deserialize_any(StrVisitor)
    }
}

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

#[derive(Deserialize)]
struct GeminiModelsEnvelope {
    #[serde(default)]
    models: LenientObjectArray<GeminiModelItem>,
}

#[derive(Deserialize)]
struct GeminiModelItem {
    #[serde(default)]
    name: LenientOptStr,
    #[serde(default, rename = "displayName")]
    display_name: LenientOptStr,
}

#[derive(Deserialize)]
struct StandardModelsEnvelope {
    #[serde(default)]
    data: LenientObjectArray<DataModelItem>,
    #[serde(default)]
    models: LenientObjectArray<FallbackModelItem>,
}

#[derive(Deserialize)]
struct DataModelItem {
    #[serde(default)]
    id: LenientOptStr,
    #[serde(default)]
    display_name: LenientOptStr,
}

#[derive(Deserialize)]
struct FallbackModelItem {
    #[serde(default)]
    name: LenientOptStr,
    #[serde(default)]
    id: LenientOptStr,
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
                serde_json::from_str::<LenientObject<GeminiModelsEnvelope>>(raw)?
                && let Some(items) = env.models.0
            {
                for item in items {
                    let Some(raw_name) = item.name.0 else {
                        continue;
                    };
                    let id = raw_name.strip_prefix("models/").unwrap_or(&raw_name);
                    let display = item.display_name.0.unwrap_or_else(|| id.to_owned());
                    out.push(ProviderModelInfo::basic(id.to_owned(), display));
                }
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {
            if let LenientObject(Some(env)) =
                serde_json::from_str::<LenientObject<StandardModelsEnvelope>>(raw)?
            {
                if let Some(items) = env.data.0 {
                    for item in items {
                        let Some(id) = item.id.0 else {
                            continue;
                        };
                        let display = item.display_name.0.unwrap_or_else(|| id.clone());
                        out.push(ProviderModelInfo::basic(id, display));
                    }
                } else if let Some(items) = env.models.0 {
                    for item in items {
                        let Some(id) = item.name.0.or(item.id.0) else {
                            continue;
                        };
                        out.push(ProviderModelInfo::basic(id.clone(), id));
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
    body: &Value,
) -> Vec<ProviderModelInfo> {
    let raw = body.to_string();
    let Ok(models) = parse_models_payload_str(dialect, &raw) else {
        return Vec::new();
    };
    models
}

pub(super) fn opt_str<'a>(val: &'a Value, key: &str) -> Option<&'a str> {
    val.get(key).and_then(Value::as_str)
}

pub(super) fn push_opt(dst: &mut String, val: &Value, key: &str) {
    if let Some(s) = opt_str(val, key) {
        dst.push_str(s);
    }
}

pub(super) fn first_non_empty_str<'a>(val: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| opt_str(val, k).filter(|s| !s.is_empty()))
}

pub(super) fn json_index(val: &Value, default: usize) -> usize {
    val.get("index")
        .and_then(Value::as_u64)
        .and_then(|v| crate::ok_opt(usize::try_from(v)))
        .unwrap_or(default)
}

pub(super) fn is_generic_error_frame(val: &Value) -> bool {
    val.get("error").is_some_and(Value::is_object)
        && opt_str(val, "type").is_none_or(|t| t == "error")
}

pub(super) fn merge_service_tier(val: Option<&Value>, usage: &mut UsageMetrics) {
    if let Some(tier) = val.and_then(Value::as_str) {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
}

pub(super) fn merge_media_output_tokens(u: &Value, usage: &mut UsageMetrics) {
    if let Some(d) = u
        .get("completion_tokens_details")
        .or_else(|| u.get("output_tokens_details"))
    {
        if let Some(v) = d.get("image_tokens").and_then(Value::as_u64) {
            usage.output_image_tokens = v;
        }
        if let Some(v) = d.get("audio_tokens").and_then(Value::as_u64) {
            usage.output_audio_tokens = v;
        }
    }
    if let Some(list) = u
        .get("candidatesTokensDetails")
        .or_else(|| u.get("candidates_tokens_details"))
        .and_then(Value::as_array)
    {
        let count = |m: &str| -> u64 {
            list.iter()
                .filter(|e| e["modality"] == m)
                .filter_map(|e| {
                    e["tokenCount"]
                        .as_u64()
                        .or_else(|| e["token_count"].as_u64())
                })
                .sum()
        };
        usage.output_image_tokens = count("IMAGE");
        usage.output_audio_tokens = count("AUDIO");
    }
}

fn set_u64(dst: &mut u64, val: &Value, keys: &[&str]) {
    if let Some(v) = keys
        .iter()
        .find_map(|k| val.get(*k).and_then(Value::as_u64))
    {
        *dst = v;
    }
}

pub(super) fn merge_openai_usage_block(u: &Value, usage: &mut UsageMetrics) {
    merge_media_output_tokens(u, usage);
    set_u64(
        &mut usage.input_tokens,
        u,
        &["input_tokens", "prompt_tokens"],
    );
    set_u64(
        &mut usage.output_tokens,
        u,
        &["output_tokens", "completion_tokens"],
    );
    if let Some(d) = u
        .get("input_tokens_details")
        .or_else(|| u.get("prompt_tokens_details"))
    {
        set_u64(&mut usage.cached_input_tokens, d, &["cached_tokens"]);
        set_u64(
            &mut usage.cache_creation_input_tokens,
            d,
            &["cache_write_tokens"],
        );
        if let Some(w) = d.get("cache_write_tokens_details") {
            set_u64(
                &mut usage.cache_creation_1h_input_tokens,
                w,
                &["ttl_12h_tokens"],
            );
        }
    }
    if let Some(d) = u
        .get("output_tokens_details")
        .or_else(|| u.get("completion_tokens_details"))
    {
        set_u64(&mut usage.reasoning_tokens, d, &["reasoning_tokens"]);
    }
}

pub(super) fn merge_anthropic_usage_block(u: &Value, usage: &mut UsageMetrics) {
    set_u64(&mut usage.input_tokens, u, &["input_tokens"]);
    set_u64(&mut usage.output_tokens, u, &["output_tokens"]);
    set_u64(
        &mut usage.cached_input_tokens,
        u,
        &["cache_read_input_tokens"],
    );
    set_u64(
        &mut usage.cache_creation_input_tokens,
        u,
        &["cache_creation_input_tokens"],
    );
    if let Some(c) = u.get("cache_creation") {
        set_u64(
            &mut usage.cache_creation_1h_input_tokens,
            c,
            &["ephemeral_1h_input_tokens"],
        );
    }
    if let Some(v) = u
        .pointer("/server_tool_use/web_search_requests")
        .and_then(Value::as_u64)
    {
        usage.web_searches = v;
    }
    if opt_str(u, "speed").is_some_and(|s| s.eq_ignore_ascii_case("fast")) {
        usage.fast_speed = true;
    }
    merge_service_tier(u.get("service_tier"), usage);
}

pub(super) fn merge_gemini_usage_block(u: &Value, usage: &mut UsageMetrics) {
    merge_media_output_tokens(u, usage);
    set_u64(
        &mut usage.input_tokens,
        u,
        &["promptTokenCount", "total_input_tokens", "input_tokens"],
    );
    set_u64(
        &mut usage.output_tokens,
        u,
        &[
            "candidatesTokenCount",
            "total_output_tokens",
            "output_tokens",
        ],
    );
    set_u64(
        &mut usage.cached_input_tokens,
        u,
        &["cachedContentTokenCount", "total_cached_tokens"],
    );
    set_u64(
        &mut usage.reasoning_tokens,
        u,
        &["thoughtsTokenCount", "total_thought_tokens"],
    );
    set_u64(
        &mut usage.initial_input_tokens,
        u,
        &["initial_input_tokens"],
    );
}

/// Extracts incremental text delta (or non-streaming plain-JSON reply text) across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_delta(dialect: ProviderDialect, json_str: &str) -> Option<String> {
    serde_json::from_str::<Value>(json_str).map_or(None, |val| delta_of_frame(dialect, &val))
}

/// Extracts incremental text delta on a frame already parsed once.
#[cfg(test)]
pub(crate) fn delta_of_frame(dialect: ProviderDialect, val: &Value) -> Option<String> {
    let mut state = StreamState::default();
    state.decode_frame_once(dialect, val).text
}

/// Extracts incremental reasoning/thinking deltas across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_thinking_delta(
    dialect: ProviderDialect,
    json_str: &str,
) -> Option<String> {
    serde_json::from_str::<Value>(json_str)
        .map_or(None, |val| thinking_delta_of_frame(dialect, &val))
}

/// Extracts incremental reasoning/thinking delta on a frame already parsed once.
#[cfg(test)]
pub(crate) fn thinking_delta_of_frame(dialect: ProviderDialect, val: &Value) -> Option<String> {
    let mut state = StreamState::default();
    state.decode_frame_once(dialect, val).thinking
}

/// Extracts exact integer token counts from SSE lifecycle frames across all 4 supported dialects.
#[cfg(test)]
pub(crate) fn merge_sse_usage(dialect: ProviderDialect, json_str: &str, usage: &mut UsageMetrics) {
    if let Ok(val) = serde_json::from_str::<Value>(json_str) {
        merge_usage_of_frame(dialect, &val, usage);
    }
}

/// Merges usage metrics on a frame already parsed once.
#[cfg(test)]
pub(crate) fn merge_usage_of_frame(
    dialect: ProviderDialect,
    val: &Value,
    usage: &mut UsageMetrics,
) {
    let mut state = StreamState::default();
    core::mem::swap(&mut state.out.usage, usage);
    let _decoded = state.decode_frame_once(dialect, val);
    core::mem::swap(&mut state.out.usage, usage);
}

/// Returns `true` when `payload` is the dialect's end-of-reply marker.
#[cfg(test)]
pub(crate) fn is_terminal_event(dialect: ProviderDialect, payload: &str) -> bool {
    if payload.trim() == "[DONE]" {
        return true;
    }
    serde_json::from_str::<Value>(payload).is_ok_and(|val| is_terminal_frame(dialect, &val))
}

/// Returns `true` when a parsed frame is a soft or hard terminal frame for `dialect`.
#[cfg(test)]
pub(crate) fn is_terminal_frame(dialect: ProviderDialect, val: &Value) -> bool {
    let mut state = StreamState::default();
    state.decode_frame_once(dialect, val).soft_terminal
}

/// Returns `true` for unambiguous end-of-stream frames after which no further SSE frames
/// (including trailing usage frames) can arrive, so keep-alive proxies cannot stall EOF reads.
#[cfg(test)]
pub(crate) fn is_hard_terminal_frame(dialect: ProviderDialect, val: &Value) -> bool {
    let mut state = StreamState::default();
    state.decode_frame_once(dialect, val).hard_terminal
}
