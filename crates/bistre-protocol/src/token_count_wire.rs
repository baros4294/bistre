//! Pure wire-formatting, response-parsing, proportional calibration, and bounded TTL/LRU caching
//! for exact pre-send provider token counting across Anthropic, Google Gemini, and `OpenAI`.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::Value;
use serde_json::value::RawValue;

use crate::{ProviderDialect, lock_or_recover};

/// Default maximum entries held in [`ExactTokenCountCache`].
pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 256;
/// Default time-to-live for cached exact provider token counts.
pub const DEFAULT_CACHE_TTL: Duration = Duration::from_secs(300);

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

#[derive(bistre_protocol_macros::MapDeserialize, Serialize)]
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

#[derive(bistre_protocol_macros::MapDeserialize)]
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

#[derive(bistre_protocol_macros::MapDeserialize, Serialize)]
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

#[derive(bistre_protocol_macros::MapDeserialize)]
struct InputTokensResponse {
    input_tokens: Option<u64>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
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

/// Canonical cache key combining provider dialect, provider ID, model ID, and a BLAKE3 digest of
/// the deterministic serialized token-counting JSON payload bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TokenCountCacheKey {
    pub dialect: ProviderDialect,
    pub provider_id: String,
    pub model_id: String,
    pub content_hash: [u8; 32],
}

impl TokenCountCacheKey {
    /// Builds a deterministic cache key from the provider identity and canonical count-request bytes.
    #[must_use]
    pub fn from_request(
        dialect: ProviderDialect,
        provider_id: &str,
        model_id: &str,
        body: &[u8],
    ) -> Self {
        Self {
            dialect,
            provider_id: provider_id.trim().to_owned(),
            model_id: model_id.trim().to_owned(),
            content_hash: *blake3::hash(body).as_bytes(),
        }
    }
}

/// Shared non-generic comparator for sorting `(&String, &Value)` pairs by key without
/// duplicating closure-monomorphized sort implementations across crates.
#[must_use]
pub fn cmp_str_key_value_ref(a: &(&String, &Value), b: &(&String, &Value)) -> std::cmp::Ordering {
    a.0.cmp(b.0)
}

#[derive(Debug, Clone, Copy)]
struct CacheEntry {
    tokens: u64,
    inserted_at: Instant,
    last_used_seq: u64,
}

#[derive(Debug)]
struct CacheState {
    entries: HashMap<TokenCountCacheKey, CacheEntry>,
    max_entries: usize,
    ttl: Duration,
    seq: u64,
}

/// Thread-safe bounded TTL/LRU cache for exact provider token counts.
#[derive(Debug, Clone)]
pub struct ExactTokenCountCache {
    state: Arc<Mutex<CacheState>>,
}

impl Default for ExactTokenCountCache {
    fn default() -> Self {
        Self::with_limits(DEFAULT_CACHE_MAX_ENTRIES, DEFAULT_CACHE_TTL)
    }
}

impl ExactTokenCountCache {
    /// Creates a cache with explicit entry capacity (clamped to at least 1) and TTL.
    #[must_use]
    pub fn with_limits(max_entries: usize, ttl: Duration) -> Self {
        Self {
            state: Arc::new(Mutex::new(CacheState {
                entries: HashMap::new(),
                max_entries: max_entries.max(1),
                ttl,
                seq: 0,
            })),
        }
    }

    /// Looks up a cached exact token count using `Instant::now()`.
    #[must_use]
    pub fn get(&self, key: &TokenCountCacheKey) -> Option<u64> {
        self.get_at(key, Instant::now())
    }

    /// Looks up a cached exact token count at an explicit monotonic timestamp.
    #[must_use]
    pub fn get_at(&self, key: &TokenCountCacheKey, now: Instant) -> Option<u64> {
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        let ttl = st.ttl;
        let expired = st
            .entries
            .get(key)
            .is_some_and(|e| now.saturating_duration_since(e.inserted_at) >= ttl);
        if expired {
            st.entries.remove(key);
            return None;
        }
        st.seq = st.seq.saturating_add(1);
        let next_seq = st.seq;
        if let Some(entry) = st.entries.get_mut(key) {
            entry.last_used_seq = next_seq;
            return Some(entry.tokens);
        }
        None
    }

    /// Inserts or updates a cached exact token count using `Instant::now()`.
    pub fn insert(&self, key: TokenCountCacheKey, tokens: u64) {
        self.insert_at(key, tokens, Instant::now());
    }

    /// Inserts or updates a cached exact token count at an explicit monotonic timestamp.
    pub fn insert_at(&self, key: TokenCountCacheKey, tokens: u64, now: Instant) {
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        let ttl = st.ttl;
        st.entries
            .retain(|_, e| now.saturating_duration_since(e.inserted_at) < ttl);
        if !st.entries.contains_key(&key)
            && st.entries.len() >= st.max_entries
            && let Some(lru_key) = st
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used_seq)
                .map(|(k, _)| k.clone())
        {
            st.entries.remove(&lru_key);
        }
        st.seq = st.seq.saturating_add(1);
        let seq = st.seq;
        st.entries.insert(
            key,
            CacheEntry {
                tokens,
                inserted_at: now,
                last_used_seq: seq,
            },
        );
    }

    /// Evicts all cached counts associated with `provider_id`.
    pub fn invalidate_provider(&self, provider_id: &str) {
        let trimmed = provider_id.trim();
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        st.entries.retain(|k, _| k.provider_id != trimmed);
    }

    /// Removes all cached entries.
    pub fn clear(&self) {
        lock_or_recover(&self.state, "exact_token_cache")
            .entries
            .clear();
    }

    /// Returns the number of entries currently stored in the cache.
    #[must_use]
    pub fn len(&self) -> usize {
        lock_or_recover(&self.state, "exact_token_cache")
            .entries
            .len()
    }

    /// Returns `true` when the cache holds no entries.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// Scales heuristic category token weights proportionally using largest-remainder integer math
/// so that the returned values sum exactly to `exact_total`.
#[must_use]
pub fn calibrate_category_tokens(weights: &[u64], exact_total: u64) -> Vec<u64> {
    let total_weight = weights.iter().copied().fold(0_u64, u64::saturating_add);
    if weights.is_empty() || total_weight == 0 {
        return weights.to_vec();
    }
    let denom = u128::from(total_weight);
    let target = u128::from(exact_total);
    let mut scaled = Vec::with_capacity(weights.len());
    let mut remainders: Vec<(usize, u128)> = Vec::with_capacity(weights.len());
    let mut floor_sum = 0_u64;
    for (idx, &w) in weights.iter().enumerate() {
        let num = u128::from(w) * target;
        let q = u64::try_from(num / denom).unwrap_or(u64::MAX);
        let rem = num % denom;
        floor_sum = floor_sum.saturating_add(q);
        scaled.push(q);
        remainders.push((idx, rem));
    }
    let mut deficit = exact_total.saturating_sub(floor_sum);
    crate::sort_by_thin(&mut remainders, &mut |a, b| {
        b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0))
    });
    for (idx, _) in remainders {
        if deficit == 0 {
            break;
        }
        if let Some(slot) = scaled.get_mut(idx) {
            *slot = slot.saturating_add(1);
            deficit = deficit.saturating_sub(1);
        }
    }
    scaled
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_count_tokens_urls_for_major_providers_and_rejects_custom() {
        assert_eq!(
            count_tokens_url(
                ProviderDialect::Anthropic,
                "https://api.anthropic.com/v1",
                "test-chat-model",
                None
            ),
            Some("https://api.anthropic.com/v1/messages/count_tokens".to_owned())
        );
        assert_eq!(
            count_tokens_url(
                ProviderDialect::GoogleGemini,
                "https://generativelanguage.googleapis.com",
                "models/test-chat-model",
                None
            ),
            Some(
                "https://generativelanguage.googleapis.com/v1beta/models/test-chat-model:countTokens"
                    .to_owned()
            )
        );
        assert_eq!(
            count_tokens_url(
                ProviderDialect::OpenAi,
                "https://api.openai.com/v1",
                "test-chat-model",
                None
            ),
            Some("https://api.openai.com/v1/responses/input_tokens".to_owned())
        );
        assert_eq!(
            count_tokens_url(
                ProviderDialect::OpenAi,
                "https://api.openai.com/v1",
                "test-chat-model",
                Some("/chat/completions")
            ),
            None
        );
        assert_eq!(
            count_tokens_url(
                ProviderDialect::CustomOpenAi,
                "http://127.0.0.1:11434/v1",
                "test-local-model",
                None
            ),
            None
        );
    }

    #[test]
    fn builds_provider_specific_count_bodies_and_strips_streaming_fields()
    -> Result<(), Box<dyn std::error::Error>> {
        let anth_stream = br#"{
            "model": "test-chat-model",
            "max_tokens": 4096,
            "stream": true,
            "temperature": 0.5,
            "system": [{ "type": "text", "text": "Be concise." }],
            "tools": [{ "name": "read_file" }],
            "thinking": { "type": "enabled", "budget_tokens": 2048 },
            "messages": [{ "role": "user", "content": "hi" }]
        }"#;
        let anth_bytes =
            build_count_tokens_body(ProviderDialect::Anthropic, "test-chat-model", anth_stream)
                .ok_or("expected anthropic count body")?;
        let anth: Value = serde_json::from_str(std::str::from_utf8(&anth_bytes)?)?;
        assert!(anth.get("stream").is_none());
        assert!(anth.get("max_tokens").is_none());
        assert!(anth.get("temperature").is_none());
        assert!(anth.get("system").is_some());
        assert!(anth.get("tools").is_some());
        assert!(anth.get("thinking").is_some());
        assert!(anth.get("messages").is_some());

        let gem_stream = br#"{
            "systemInstruction": { "parts": [{ "text": "System." }] },
            "tools": [{ "functionDeclarations": [{ "name": "search" }] }],
            "contents": [{ "role": "user", "parts": [{ "text": "hello" }] }],
            "serviceTier": "standard"
        }"#;
        let gem_bytes =
            build_count_tokens_body(ProviderDialect::GoogleGemini, "test-chat-model", gem_stream)
                .ok_or("expected gemini count body")?;
        let gem: Value = serde_json::from_str(std::str::from_utf8(&gem_bytes)?)?;
        let inner = gem
            .get("generateContentRequest")
            .ok_or("missing generateContentRequest")?;
        assert_eq!(
            inner.get("model").and_then(Value::as_str),
            Some("models/test-chat-model")
        );
        assert!(inner.get("serviceTier").is_none());
        assert!(inner.get("systemInstruction").is_some());
        assert!(inner.get("tools").is_some());

        let oai_stream = br#"{
            "model": "test-chat-model",
            "input": [{ "role": "user", "content": "hello" }],
            "tools": [{ "type": "function", "name": "calc" }],
            "reasoning": { "effort": "high" },
            "stream": true,
            "store": false,
            "max_output_tokens": 1024
        }"#;
        let oai_bytes =
            build_count_tokens_body(ProviderDialect::OpenAi, "test-chat-model", oai_stream)
                .ok_or("expected openai count body")?;
        let oai: Value = serde_json::from_str(std::str::from_utf8(&oai_bytes)?)?;
        assert!(oai.get("stream").is_none());
        assert!(oai.get("store").is_none());
        assert!(oai.get("max_output_tokens").is_none());
        assert!(oai.get("input").is_some());
        assert!(oai.get("tools").is_some());
        assert!(oai.get("reasoning").is_some());
        Ok(())
    }

    #[test]
    fn parses_provider_responses_and_rejects_empty_or_non_array_requests() {
        assert_eq!(
            parse_count_tokens_response(ProviderDialect::Anthropic, br#"{"input_tokens":321}"#),
            Some(321)
        );
        assert_eq!(
            parse_count_tokens_response(ProviderDialect::GoogleGemini, br#"{"totalTokens":654}"#),
            Some(654)
        );
        assert_eq!(
            parse_count_tokens_response(
                ProviderDialect::OpenAi,
                br#"{"object":"response.input_tokens","input_tokens":987}"#
            ),
            Some(987)
        );
        assert_eq!(
            parse_count_tokens_response(ProviderDialect::CustomOpenAi, br#"{"input_tokens":1}"#),
            None
        );
        assert_eq!(
            parse_count_tokens_response(ProviderDialect::Anthropic, b"not-json"),
            None
        );
        assert_eq!(
            build_count_tokens_body(
                ProviderDialect::Anthropic,
                "test-chat-model",
                br#"{"model":"test-chat-model","messages":[]}"#
            ),
            None
        );
        assert_eq!(
            build_count_tokens_body(
                ProviderDialect::GoogleGemini,
                "test-chat-model",
                br#"{"contents":[   ]}"#
            ),
            None
        );
        assert_eq!(
            build_count_tokens_body(
                ProviderDialect::OpenAi,
                "test-chat-model",
                br#"{"model":"test-chat-model","input":"not-an-array"}"#
            ),
            None
        );
    }

    #[test]
    fn cache_handles_hits_ttl_expiry_lru_eviction_and_provider_invalidation()
    -> Result<(), &'static str> {
        let cache = ExactTokenCountCache::with_limits(2, Duration::from_secs(60));
        let t0 = Instant::now();
        let body_a = build_count_tokens_body(
            ProviderDialect::Anthropic,
            "test-chat-model",
            br#"{"messages":[{"role":"user","content":"hi"}],"model":"test-chat-model","stream":true}"#,
        )
        .ok_or("projected body_a")?;
        let body_b = build_count_tokens_body(
            ProviderDialect::Anthropic,
            "test-chat-model",
            br#"{"model":"test-chat-model","stream":false,"messages":[{"role":"user","content":"hi"}]}"#,
        )
        .ok_or("projected body_b")?;
        assert_eq!(body_a, body_b);

        let k1 = TokenCountCacheKey::from_request(
            ProviderDialect::Anthropic,
            "prov-1",
            "test-chat-model",
            &body_a,
        );
        let k1_reordered = TokenCountCacheKey::from_request(
            ProviderDialect::Anthropic,
            "prov-1",
            "test-chat-model",
            &body_b,
        );
        assert_eq!(k1, k1_reordered);

        let k2 = TokenCountCacheKey::from_request(
            ProviderDialect::OpenAi,
            "prov-2",
            "test-chat-model",
            br#"{"input":"two"}"#,
        );
        let k3 = TokenCountCacheKey::from_request(
            ProviderDialect::GoogleGemini,
            "prov-1",
            "test-chat-model",
            br#"{"contents":"three"}"#,
        );

        cache.insert_at(k1.clone(), 111, t0);
        cache.insert_at(k2.clone(), 222, t0 + Duration::from_secs(1));
        // Touch k1 so k2 becomes least-recently-used.
        assert_eq!(cache.get_at(&k1, t0 + Duration::from_secs(2)), Some(111));
        cache.insert_at(k3.clone(), 333, t0 + Duration::from_secs(3));
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.get_at(&k2, t0 + Duration::from_secs(4)), None);
        assert_eq!(cache.get_at(&k1, t0 + Duration::from_secs(4)), Some(111));
        assert_eq!(cache.get_at(&k3, t0 + Duration::from_secs(4)), Some(333));

        // TTL expiry evicts k1 at t0 + 61s.
        assert_eq!(cache.get_at(&k1, t0 + Duration::from_secs(61)), None);

        // Provider invalidation drops remaining entries for prov-1.
        cache.invalidate_provider("prov-1");
        assert!(cache.is_empty());
        Ok(())
    }

    #[test]
    fn calibrates_category_tokens_to_exact_total_with_zero_error() {
        let calibrated = calibrate_category_tokens(&[100, 50, 25], 210);
        assert_eq!(calibrated.iter().sum::<u64>(), 210);
        assert_eq!(calibrated, vec![120, 60, 30]);

        let odd = calibrate_category_tokens(&[10, 10, 10], 100);
        assert_eq!(odd.iter().sum::<u64>(), 100);
        assert_eq!(odd, vec![34, 33, 33]);

        assert_eq!(calibrate_category_tokens(&[], 50), Vec::<u64>::new());
        assert_eq!(calibrate_category_tokens(&[0, 0], 50), vec![0, 0]);
    }
}
