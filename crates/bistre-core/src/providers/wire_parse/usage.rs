//! Shared zero-DOM grounding annotation and usage wire structs across all four dialects.

use bistre_protocol::ThinDeserialize;
use bistre_protocol::UsageMetrics;
use bistre_protocol::finish::{OptStr, OptU64};

use crate::grounding::GroundingCollector;

/// Shared zero-DOM grounding annotation / citation wire struct across all 4 dialects.
#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(in crate::providers) struct WireAnnotation<'a> {
    #[thin_serde(rename = "type")]
    pub(in crate::providers) kind: OptStr<'a>,
    pub(in crate::providers) url: OptStr<'a>,
    pub(in crate::providers) title: OptStr<'a>,
    pub(in crate::providers) cited_text: OptStr<'a>,
    pub(in crate::providers) url_citation: Option<WireNestedCitation<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(in crate::providers) struct WireNestedCitation<'a> {
    pub(in crate::providers) url: OptStr<'a>,
    pub(in crate::providers) title: OptStr<'a>,
}

pub(in crate::providers) fn absorb_wire_annotation(
    grounding: &mut GroundingCollector,
    ann: &WireAnnotation<'_>,
) {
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

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
pub(in crate::providers) struct WireCacheWriteDetails {
    pub(in crate::providers) ttl_12h_tokens: OptU64,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
pub(in crate::providers) struct WireInputTokenDetails {
    pub(in crate::providers) cached_tokens: OptU64,
    pub(in crate::providers) cache_write_tokens: OptU64,
    pub(in crate::providers) cache_write_tokens_details: Option<WireCacheWriteDetails>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
pub(in crate::providers) struct WireOutputTokenDetails {
    #[thin_serde(rename = "reasoning_tokens")]
    pub(in crate::providers) reasoning: OptU64,
    #[thin_serde(rename = "image_tokens")]
    pub(in crate::providers) image: OptU64,
    #[thin_serde(rename = "audio_tokens")]
    pub(in crate::providers) audio: OptU64,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
pub(in crate::providers) struct WireAnthropicCacheCreation {
    pub(in crate::providers) ephemeral_1h_input_tokens: OptU64,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
pub(in crate::providers) struct WireAnthropicServerToolUse {
    pub(in crate::providers) web_search_requests: OptU64,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(in crate::providers) struct WireGeminiModalityToken<'a> {
    pub(in crate::providers) modality: OptStr<'a>,
    #[thin_serde(rename = "tokenCount")]
    pub(in crate::providers) token_count_camel: OptU64,
    pub(in crate::providers) token_count: OptU64,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(in crate::providers) struct WireUsage<'a> {
    pub(in crate::providers) input_tokens: OptU64,
    pub(in crate::providers) prompt_tokens: OptU64,
    pub(in crate::providers) output_tokens: OptU64,
    pub(in crate::providers) completion_tokens: OptU64,
    pub(in crate::providers) input_tokens_details: Option<WireInputTokenDetails>,
    pub(in crate::providers) prompt_tokens_details: Option<WireInputTokenDetails>,
    pub(in crate::providers) output_tokens_details: Option<WireOutputTokenDetails>,
    pub(in crate::providers) completion_tokens_details: Option<WireOutputTokenDetails>,
    pub(in crate::providers) cache_read_input_tokens: OptU64,
    pub(in crate::providers) cache_creation_input_tokens: OptU64,
    pub(in crate::providers) cache_creation: Option<WireAnthropicCacheCreation>,
    pub(in crate::providers) server_tool_use: Option<WireAnthropicServerToolUse>,
    pub(in crate::providers) speed: OptStr<'a>,
    pub(in crate::providers) service_tier: OptStr<'a>,
    #[thin_serde(rename = "promptTokenCount")]
    pub(in crate::providers) prompt_token_count: OptU64,
    pub(in crate::providers) total_input_tokens: OptU64,
    #[thin_serde(rename = "candidatesTokenCount")]
    pub(in crate::providers) candidates_token_count: OptU64,
    pub(in crate::providers) total_output_tokens: OptU64,
    #[thin_serde(rename = "cachedContentTokenCount")]
    pub(in crate::providers) cached_content_token_count: OptU64,
    pub(in crate::providers) total_cached_tokens: OptU64,
    #[thin_serde(rename = "thoughtsTokenCount")]
    pub(in crate::providers) thoughts_token_count: OptU64,
    pub(in crate::providers) total_thought_tokens: OptU64,
    pub(in crate::providers) initial_input_tokens: OptU64,
    #[thin_serde(rename = "candidatesTokensDetails")]
    pub(in crate::providers) candidates_tokens_details_camel:
        Option<Vec<WireGeminiModalityToken<'a>>>,
    pub(in crate::providers) candidates_tokens_details: Option<Vec<WireGeminiModalityToken<'a>>>,
}

pub(in crate::providers) fn merge_service_tier_str(tier: Option<&str>, usage: &mut UsageMetrics) {
    if let Some(tier) = tier {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
}

pub(in crate::providers) fn merge_media_output_tokens(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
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
                .filter(|e| {
                    e.modality
                        .as_deref()
                        .is_some_and(|s| s.eq_ignore_ascii_case(m))
                })
                .filter_map(|e| e.token_count_camel.get().or(e.token_count.get()))
                .sum()
        };
        let img = count("IMAGE");
        if img > 0 {
            usage.output_image_tokens = img;
        }
        let aud = count("AUDIO");
        if aud > 0 {
            usage.output_audio_tokens = aud;
        }
    }
}

pub(in crate::providers) fn merge_openai_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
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

pub(in crate::providers) fn merge_anthropic_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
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

pub(in crate::providers) fn merge_gemini_usage(u: &WireUsage<'_>, usage: &mut UsageMetrics) {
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
