use std::time::{Duration, Instant};

use serde_json::Value;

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
    let oai_bytes = build_count_tokens_body(ProviderDialect::OpenAi, "test-chat-model", oai_stream)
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
fn cache_handles_hits_ttl_expiry_lru_eviction_and_provider_invalidation() -> Result<(), &'static str>
{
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
