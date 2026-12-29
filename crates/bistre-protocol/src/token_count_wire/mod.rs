//! Pure wire-formatting, response-parsing, proportional calibration, and bounded TTL/LRU caching
//! for exact pre-send provider token counting across Anthropic, Google Gemini, and `OpenAI`.

mod cache;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::value::RawValue;

use crate::ProviderDialect;

pub use cache::{
    DEFAULT_CACHE_MAX_ENTRIES, DEFAULT_CACHE_TTL, ExactTokenCountCache, TokenCountCacheKey,
    calibrate_category_tokens,
};

/// Resolves the official pre-send token counting URL for `dialect`, or `None` when the dialect
/// or configured endpoint path does not support an official token counting endpoint.
#[must_use]
pub fn count_tokens_url(
    dialect: ProviderDialect,
    base_url: &str,
    model: &str,
    endpoint_path: Option<&str>,
) -> Option<String> {
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return None;
    }
    let root = dialect.api_root(base_url.trim().trim_end_matches('/'));
    if root.is_empty() {
        return None;
    }
    match dialect {
        ProviderDialect::Anthropic => Some(format!("{root}/messages/count_tokens")),
        ProviderDialect::GoogleGemini => {
            let model_id = clean_model.strip_prefix("models/").unwrap_or(clean_model);
            if model_id.is_empty() {
                return None;
            }
            Some(format!("{root}/v1beta/models/{model_id}:countTokens"))
        }
        ProviderDialect::OpenAi => {
            let is_responses = endpoint_path.is_none_or(|p| {
                let trimmed = p.trim().trim_end_matches('/');
                trimmed.is_empty() || trimmed.ends_with("/responses")
            });
            is_responses.then(|| format!("{root}/responses/input_tokens"))
        }
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => None,
    }
}

/// Adapts a serialized provider streaming request JSON body into canonical count-request JSON
/// bytes accepted by that provider's official token-counting endpoint without building an
/// intermediate `serde_json::Value` DOM. Returns `None` when the dialect is unsupported or the
/// request contains no countable messages/contents/input.
#[must_use]
pub fn build_count_tokens_body(
    dialect: ProviderDialect,
    model: &str,
    stream_body: &[u8],
) -> Option<Vec<u8>> {
    let Ok(stream_text) = std::str::from_utf8(stream_body) else {
        return None;
    };
    match dialect {
        ProviderDialect::Anthropic => build_anthropic_count_body(stream_text),
        ProviderDialect::GoogleGemini => build_gemini_count_body(model, stream_text),
        ProviderDialect::OpenAi => build_openai_count_body(stream_text),
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => None,
    }
}

fn is_non_empty_json_array(raw: Option<&RawValue>) -> bool {
    let Some(raw) = raw else {
        return false;
    };
    let Some(rest) = raw.get().trim().strip_prefix('[') else {
        return false;
    };
    !rest.trim_start().starts_with(']')
}

#[derive(Deserialize, Serialize)]
struct AnthropicCountBody<'a> {
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    context_management: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    messages: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    model: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    output_config: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    system: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    thinking: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    tool_choice: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    tools: Option<&'a RawValue>,
}

fn build_anthropic_count_body(stream_body: &str) -> Option<Vec<u8>> {
    let Ok(projected) = serde_json::from_str::<AnthropicCountBody<'_>>(stream_body) else {
        return None;
    };
    if !is_non_empty_json_array(projected.messages) {
        return None;
    }
    match serde_json::to_vec(&projected) {
        Ok(bytes) => Some(bytes),
        Err(_) => None,
    }
}

#[derive(Deserialize)]
struct GeminiStreamFields<'a> {
    #[serde(default, borrow, rename = "cachedContent")]
    cached_content: Option<&'a RawValue>,
    #[serde(default, borrow)]
    contents: Option<&'a RawValue>,
    #[serde(default, borrow, rename = "generationConfig")]
    generation_config: Option<&'a RawValue>,
    #[serde(default, borrow, rename = "systemInstruction")]
    system_instruction: Option<&'a RawValue>,
    #[serde(default, borrow)]
    tools: Option<&'a RawValue>,
}

#[derive(Serialize)]
struct GeminiCountInner<'a> {
    #[serde(rename = "cachedContent", skip_serializing_if = "Option::is_none")]
    cached_content: Option<&'a RawValue>,
    #[serde(skip_serializing_if = "Option::is_none")]
    contents: Option<&'a RawValue>,
    #[serde(rename = "generationConfig", skip_serializing_if = "Option::is_none")]
    generation_config: Option<&'a RawValue>,
    model: String,
    #[serde(rename = "systemInstruction", skip_serializing_if = "Option::is_none")]
    system_instruction: Option<&'a RawValue>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<&'a RawValue>,
}

#[derive(Serialize)]
struct GeminiCountEnvelope<'a> {
    #[serde(rename = "generateContentRequest")]
    generate_content_request: GeminiCountInner<'a>,
}

fn build_gemini_count_body(model: &str, stream_body: &str) -> Option<Vec<u8>> {
    let Ok(fields) = serde_json::from_str::<GeminiStreamFields<'_>>(stream_body) else {
        return None;
    };
    if !is_non_empty_json_array(fields.contents) {
        return None;
    }
    let clean = model.trim().strip_prefix("models/").unwrap_or(model.trim());
    if clean.is_empty() {
        return None;
    }
    let envelope = GeminiCountEnvelope {
        generate_content_request: GeminiCountInner {
            cached_content: fields.cached_content,
            contents: fields.contents,
            generation_config: fields.generation_config,
            model: format!("models/{clean}"),
            system_instruction: fields.system_instruction,
            tools: fields.tools,
        },
    };
    match serde_json::to_vec(&envelope) {
        Ok(bytes) => Some(bytes),
        Err(_) => None,
    }
}

#[derive(Deserialize, Serialize)]
struct OpenAiCountBody<'a> {
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    input: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    instructions: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    model: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    parallel_tool_calls: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    previous_response_id: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    reasoning: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    text: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    tool_choice: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    tools: Option<&'a RawValue>,
    #[serde(default, borrow, skip_serializing_if = "Option::is_none")]
    truncation: Option<&'a RawValue>,
}

fn build_openai_count_body(stream_body: &str) -> Option<Vec<u8>> {
    let Ok(projected) = serde_json::from_str::<OpenAiCountBody<'_>>(stream_body) else {
        return None;
    };
    if !is_non_empty_json_array(projected.input) {
        return None;
    }
    match serde_json::to_vec(&projected) {
        Ok(bytes) => Some(bytes),
        Err(_) => None,
    }
}

#[derive(Deserialize)]
struct InputTokensResponse {
    input_tokens: Option<u64>,
}

#[derive(Deserialize)]
struct GeminiTotalTokensResponse {
    #[serde(rename = "totalTokens")]
    total_tokens: Option<u64>,
}

/// Parses the exact input token count directly from a provider's bounded JSON response bytes.
#[must_use]
pub fn parse_count_tokens_response(dialect: ProviderDialect, body: &[u8]) -> Option<u64> {
    let Ok(text) = std::str::from_utf8(body) else {
        return None;
    };
    match dialect {
        ProviderDialect::Anthropic | ProviderDialect::OpenAi => {
            match serde_json::from_str::<InputTokensResponse>(text) {
                Ok(parsed) => parsed.input_tokens,
                Err(_) => None,
            }
        }
        ProviderDialect::GoogleGemini => {
            match serde_json::from_str::<GeminiTotalTokensResponse>(text) {
                Ok(parsed) => parsed.total_tokens,
                Err(_) => None,
            }
        }
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => None,
    }
}

/// Shared non-generic comparator for sorting `(&String, &Value)` pairs by key without
/// duplicating closure-monomorphized sort implementations across crates.
#[must_use]
pub fn cmp_str_key_value_ref(a: &(&String, &Value), b: &(&String, &Value)) -> std::cmp::Ordering {
    a.0.cmp(b.0)
}
