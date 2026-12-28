//! Unit tests for `error_policy` (split out to keep `error_policy.rs` <= 1,000 lines).

use super::*;
use crate::http_types::{HeaderValue, Method};
use serde_json::json;
use std::time::UNIX_EPOCH;

pub(crate) fn apply_next_heal_for_dialect(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
) -> Option<Http400Heal> {
    let empty: HashMap<String, String> = HashMap::new();
    apply_next_heal_with_extracted(dialect, body, cursor, error_body, &empty)
}

pub(crate) fn try_apply_wire_heal<S: BuildHasher>(
    wire: &mut WireRequest,
    heal_cursor: &mut usize,
    body_text: &str,
    extracted_files: &HashMap<String, String, S>,
    applied_heals: &mut Vec<HealEvent>,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> bool {
    let mut speculative = Vec::new();
    let applied = try_apply_wire_heal_step(
        wire,
        heal_cursor,
        body_text,
        extracted_files,
        applied_heals,
        &mut speculative,
        notices,
    );
    applied_heals.extend(speculative);
    applied
}

/// Only a 400 that says reasoning is unsupported marks the model as "no reasoning";
/// a signature, adaptive/disabled syntax rejection, or unrelated 400 does not.
#[test]
fn only_an_unsupported_reasoning_error_marks_the_model() {
    assert!(says_reasoning_unsupported(
        r#"{"error":{"message":"thinking is not supported for this model"}}"#
    ));
    assert!(says_reasoning_unsupported(
        "Unrecognized request argument supplied: reasoning_effort"
    ));
    assert!(!says_reasoning_unsupported(
        r#"{"error":{"message":"messages.1.content.0.thinking.signature: Invalid signature"}}"#
    ));
    assert!(!says_reasoning_unsupported(
        r#"{"error":{"message":"thinking.type=disabled is not supported on this model"}}"#
    ));
    assert!(!says_reasoning_unsupported(
        r#"{"error":{"message":"thinking.display is not supported"}}"#
    ));
    assert!(!says_reasoning_unsupported(
        "Invalid reasoning_effort value: max"
    ));
    assert!(!says_reasoning_unsupported(
        "thinking_level 'max' is not supported for this model"
    ));
    assert!(!says_reasoning_unsupported("max_tokens is too large"));
}

#[test]
fn classifies_quota_overflow_transient_and_auth() {
    assert_eq!(
        classify_http_failure(429, r#"{"error":{"code":"insufficient_quota"}}"#),
        FailureKind::QuotaExhausted
    );
    assert_eq!(
        classify_http_failure(
            429,
            r#"{"details":[{"quotaId":"GenerateRequestsPerDayPerProject"}]}"#
        ),
        FailureKind::QuotaExhausted
    );
    assert_eq!(
        classify_http_failure(429, "slow down"),
        FailureKind::RateLimited
    );
    assert_eq!(
        classify_http_failure(400, "This model's maximum context length is 128000"),
        FailureKind::ContextOverflow
    );
    assert_eq!(classify_http_failure(413, ""), FailureKind::ContextOverflow);
    assert_eq!(
        classify_http_failure(400, "Model is overloaded, please try again"),
        FailureKind::Transient
    );
    assert_eq!(
        classify_http_failure(400, "unknown field"),
        FailureKind::BadRequest
    );
    assert_eq!(classify_http_failure(401, ""), FailureKind::Auth);
    assert_eq!(classify_http_failure(503, ""), FailureKind::Transient);
}

#[test]
fn retry_hint_priority_and_formats() {
    let now = UNIX_EPOCH + std::time::Duration::from_secs(784_111_777);
    let mut h = HeaderMap::new();
    h.insert(
        "retry-after",
        HeaderValue::from_static("Sun, 06 Nov 1994 08:50:07 GMT"),
    );
    assert_eq!(parse_retry_hint(&h, "", now), Some(30_000));
    h.insert("retry-after-ms", HeaderValue::from_static("2500"));
    assert_eq!(parse_retry_hint(&h, "", now), Some(2_500));
    let empty = HeaderMap::new();
    let body = r#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"12.5s"}]}}"#;
    assert_eq!(parse_retry_hint(&empty, body, now), Some(12_500));
    let mut huge = HeaderMap::new();
    huge.insert("retry-after", HeaderValue::from_static("86400"));
    assert_eq!(parse_retry_hint(&huge, "", now), Some(120_000));
    let mut zero = HeaderMap::new();
    zero.insert("retry-after-ms", HeaderValue::from_static("0"));
    zero.insert("retry-after", HeaderValue::from_static("60"));
    assert_eq!(parse_retry_hint(&zero, "", now), Some(60_000));
    assert_eq!(
        parse_imf_fixdate("Sun, 06 Nov 1994 08:49:37 GMT"),
        Some(784_111_777)
    );
    let err = failure_error(FailureKind::RateLimited, 429, Some(4_000), None);
    assert_eq!(
        err.retry_meta.as_ref().and_then(|m| m.retry_after_ms),
        Some(4_000)
    );
}

/// Surgical self-healing: generic/unrelated 400s only try non-degrading compatibility
/// normalizations and NEVER blindly strip thought signatures, prompt cache controls,
/// `include`, reasoning, or built-in tools.
#[test]
fn unrelated_400_never_blindly_strips_quality_or_cache_fields() {
    let mut body = json!({
        "model": "m",
        "include": ["reasoning.encrypted_content"],
        "prompt_cache_key": "k",
        "reasoning": {"effort": "high", "summary": "auto"},
        "tools": [{"type": "web_search"}, {"type": "function", "name": "read"}],
        "stream_options": {"include_usage": true},
        "max_tokens": 100,
    });
    let mut cursor = 0;
    let mut applied = Vec::new();
    while let Some(h) = apply_next_heal_for_dialect(
        ProviderDialect::CustomOpenAi,
        &mut body,
        &mut cursor,
        "generic unrecognized bad request",
    ) {
        applied.push(h);
    }
    assert_eq!(
        applied,
        vec![
            Http400Heal::StripStreamOptions,
            Http400Heal::ToggleMaxTokensField,
        ]
    );
    // Quality-preserving fields remain untouched on unrelated 400s.
    assert!(body.get("include").is_some());
    assert!(body.get("prompt_cache_key").is_some());
    assert!(body.get("reasoning").is_some());
    assert_eq!(
        body.get("tools").and_then(Value::as_array).map(Vec::len),
        Some(2)
    );
}

/// Targeted error messages apply only the implicated heal (effort step-down, service tier,
/// ZDR, built-in tools, reasoning drop, and real extracted text for `input_file`).
#[test]
fn targeted_400_errors_apply_exact_surgical_heal() {
    let mut body = json!({
        "reasoning_effort": "max",
        "service_tier": "priority",
        "provider": {"data_collection": "deny", "zdr": true},
        "tools": [{"type": "web_search"}, {"type": "function", "name": "read"}],
    });
    let mut cursor = 0;
    assert_eq!(
        apply_next_heal_for_dialect(
            ProviderDialect::CustomOpenAi,
            &mut body,
            &mut cursor,
            "Invalid value for service_tier: priority",
        ),
        Some(Http400Heal::StripServiceTier)
    );
    assert!(body.get("service_tier").is_none());

    // Fail closed (D4-01): ZDR rejections NEVER auto-strip `provider.zdr` or `data_collection`.
    assert_eq!(
        apply_next_heal_for_dialect(
            ProviderDialect::CustomOpenAi,
            &mut body,
            &mut cursor,
            "No endpoints found matching ZDR data policy",
        ),
        None
    );
    assert_eq!(body.pointer("/provider/zdr"), Some(&json!(true)));
    assert_eq!(
        body.pointer("/provider/data_collection"),
        Some(&json!("deny"))
    );

    // An explicit effort-value rejection is never silently downgraded or dropped so the user sees it.
    assert_eq!(
        apply_next_heal_for_dialect(
            ProviderDialect::CustomOpenAi,
            &mut body,
            &mut cursor,
            "Invalid reasoning_effort value: max",
        ),
        None
    );
    assert_eq!(body.get("reasoning_effort"), Some(&json!("max")));

    assert_eq!(
        apply_next_heal_for_dialect(
            ProviderDialect::CustomOpenAi,
            &mut body,
            &mut cursor,
            "Tool type web_search is not supported",
        ),
        Some(Http400Heal::StripBuiltinTools)
    );
    assert_eq!(
        body.get("tools").and_then(Value::as_array).map(Vec::len),
        Some(1)
    );
}

#[test]
fn fallback_input_file_substitutes_real_extracted_text_when_available() {
    let mut body = json!({
        "input": [{
            "role": "user",
            "content": [
                {"type": "input_file", "filename": "report.pdf", "file_data": "data:application/pdf;base64,AA=="}
            ]
        }]
    });
    let mut extracted = HashMap::new();
    extracted.insert(
        "report.pdf".to_owned(),
        "Quarter revenue summary".to_owned(),
    );
    assert!(fallback_input_files_with_extracted(&mut body, &extracted));
    assert_eq!(
        body.pointer("/input/0/content/0/text"),
        Some(&json!("Quarter revenue summary"))
    );
}

#[test]
fn try_apply_wire_heal_injects_extracted_text_for_rejected_input_file() {
    let mut wire = WireRequest {
        dialect: ProviderDialect::OpenAi,
        url: "https://api.openai.com/v1/responses".to_owned(),
        method: Method::POST,
        headers: HeaderMap::new(),
        auth: crate::providers::AuthMode::Native,
        allow_insecure_http: false,
        body: Some(crate::privacy_policy::WireBody::JsonValue(json!({
            "input": [{
                "role": "user",
                "content": [
                    {"type": "input_file", "filename": "report.pdf", "file_data": "data:application/pdf;base64,AA=="}
                ]
            }]
        }))),
    };
    let mut extracted = HashMap::new();
    extracted.insert("report.pdf".to_owned(), "Extracted PDF body".to_owned());
    let mut cursor = 0;
    let mut heals = Vec::new();
    let mut notices = Vec::new();
    assert!(try_apply_wire_heal(
        &mut wire,
        &mut cursor,
        "Unsupported part type: input_file",
        &extracted,
        &mut heals,
        &mut notices,
    ));
    assert_eq!(heals, vec![HealEvent::FallbackInputFileToExtractedText]);
    let body = wire.body_value();
    let text = body
        .pointer("/input/0/content/0/text")
        .and_then(Value::as_str);
    assert_eq!(text, Some("Extracted PDF body"));
}

#[test]
fn effort_heals_cover_anthropic_and_gemini_interactions_fields() {
    let mut anthropic = json!({
        "thinking": {"type": "adaptive"},
        "output_config": {"effort": "max"}
    });
    assert!(Http400Heal::DropReasoning.apply(&mut anthropic));
    assert!(anthropic.get("output_config").is_none() && anthropic.get("thinking").is_none());

    let mut gemini = json!({
        "generation_config": {
            "thinking_level": "xhigh",
            "thinking_budget": 8192,
            "thinking_summaries": "auto",
            "temperature": 1
        }
    });
    assert!(Http400Heal::DropReasoning.apply(&mut gemini));
    assert!(
        gemini
            .pointer("/generation_config/thinking_level")
            .is_none()
    );
    assert!(
        gemini
            .pointer("/generation_config/thinking_budget")
            .is_none()
    );
    assert!(
        gemini
            .pointer("/generation_config/thinking_summaries")
            .is_none()
    );
    assert_eq!(
        gemini.pointer("/generation_config/temperature"),
        Some(&json!(1))
    );
}

#[test]
fn anthropic_400_never_renames_max_tokens_and_transient_400_is_tagged() {
    let mut body = json!({
        "model": crate::test_support::TEST_ANTHROPIC_MODEL,
        "max_tokens": 4096,
        "temperature": 0.7,
        "thinking": { "type": "adaptive" },
        "output_config": { "effort": "max" }
    });
    let mut cursor = 0;
    let h1 = apply_next_heal_for_dialect(
        ProviderDialect::Anthropic,
        &mut body,
        &mut cursor,
        "temperature may only be set to 1 when thinking is enabled",
    );
    assert_eq!(h1, Some(Http400Heal::StripSamplingParams));
    assert!(body.get("temperature").is_none());
    assert_eq!(body.get("max_tokens"), Some(&json!(4096)));

    while apply_next_heal_for_dialect(
        ProviderDialect::Anthropic,
        &mut body,
        &mut cursor,
        "generic bad request",
    )
    .is_some()
    {}
    assert_eq!(body.get("max_tokens"), Some(&json!(4096)));
    assert!(body.get("max_completion_tokens").is_none());

    let err = failure_error(FailureKind::Transient, 400, None, None);
    assert!(
        err.detail_code
            .as_deref()
            .is_some_and(|d| d.contains("transient"))
    );
}

#[test]
fn strips_opaque_thought_signatures_and_prompt_cache_controls_on_400() {
    let mut anth = json!({
        "model": crate::test_support::TEST_ANTHROPIC_MODEL,
        "max_tokens": 16384,
        "cache_control": { "type": "ephemeral" },
        "system": [{ "type": "text", "text": "sys", "cache_control": { "type": "ephemeral" } }],
        "messages": [
            { "role": "user", "content": "hi" },
            { "role": "assistant", "content": [
                { "type": "thinking", "thinking": "t", "signature": "stale_sig" },
                { "type": "text", "text": "ok" }
            ]}
        ]
    });
    let mut cursor = 0;
    let h1 = apply_next_heal_for_dialect(
        ProviderDialect::Anthropic,
        &mut anth,
        &mut cursor,
        "Invalid signature in thinking block",
    );
    assert_eq!(h1, Some(Http400Heal::StripOpaqueThoughtSignatures));
    assert_eq!(
        anth.pointer("/messages/1/content")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );

    let h2 = apply_next_heal_for_dialect(
        ProviderDialect::Anthropic,
        &mut anth,
        &mut cursor,
        "top-level cache_control is not supported on Bedrock",
    );
    assert_eq!(
        h2,
        Some(Http400Heal::DowngradeAnthropicTopLevelCacheToBlock)
    );
    assert!(anth.get("cache_control").is_none());
    assert!(anth.pointer("/system/0/cache_control").is_some());

    let h3 = apply_next_heal_for_dialect(
        ProviderDialect::Anthropic,
        &mut anth,
        &mut cursor,
        "cache_control is not supported by this proxy",
    );
    assert_eq!(h3, Some(Http400Heal::StripPromptCacheControl));
    assert!(anth.get("cache_control").is_none());
    assert!(anth.pointer("/system/0/cache_control").is_none());
}

#[test]
fn gemini_fallback_policy_blocks_schema_and_effort_errors_and_allows_unsupported_endpoints() {
    assert!(should_fallback_gemini_to_generate_content(404, "Not found"));
    assert!(should_fallback_gemini_to_generate_content(
        405,
        "Method not allowed"
    ));
    assert!(should_fallback_gemini_to_generate_content(
        501,
        "Not implemented"
    ));
    assert!(should_fallback_gemini_to_generate_content(
        400,
        "This model is not supported on the Interactions API."
    ));
    assert!(!should_fallback_gemini_to_generate_content(
        400,
        "When using the steps-based API version, use step_list input format instead of turn_list."
    ));
    assert!(!should_fallback_gemini_to_generate_content(
        400,
        "API key not valid. Please pass a valid API key."
    ));
    assert!(!should_fallback_gemini_to_generate_content(
        400,
        "Invalid thinking_level: must be one of low, medium, high"
    ));
    assert!(!should_fallback_gemini_to_generate_content(
        400,
        "Input is too long: maximum context length exceeded"
    ));
}

#[test]
fn parses_live_models_payloads_without_hardcoding() {
    use crate::test_support::{
        TEST_CHAT_MODEL, TEST_GEMINI_MODEL, TEST_GEMINI_MODEL_PATH, TEST_LOCAL_MODEL,
        TEST_REASONING_MODEL,
    };
    let openai = json!({ "data": [{ "id": TEST_CHAT_MODEL }, { "id": TEST_REASONING_MODEL }] });
    let parsed = crate::providers::parse_models_payload(ProviderDialect::OpenAi, &openai);
    assert_eq!(parsed.len(), 2);

    let gemini =
        json!({ "models": [{ "name": TEST_GEMINI_MODEL_PATH, "displayName": "Test Gemini" }] });
    let g = crate::providers::parse_models_payload(ProviderDialect::GoogleGemini, &gemini);
    assert_eq!(g.first().map(|m| m.id.as_str()), Some(TEST_GEMINI_MODEL));

    let ollama = json!({ "models": [{ "name": TEST_LOCAL_MODEL }] });
    let o = crate::providers::parse_models_payload(ProviderDialect::CustomOpenAi, &ollama);
    assert_eq!(o.first().map(|m| m.id.as_str()), Some(TEST_LOCAL_MODEL));

    let malformed = crate::wire_parse::parse_models_payload_str(ProviderDialect::OpenAi, "{bad");
    assert!(malformed.is_err());
    let fallback = crate::wire_parse::parse_models_payload_str(
        ProviderDialect::CustomOpenAi,
        r#"{"data":"not-array","models":["skip",{"id":"fallback-m"}]}"#,
    );
    assert!(
        fallback.is_ok_and(|v| v.first().map(|m| m.id.as_str()) == Some("fallback-m")),
        "expected fallback-m from Ollama models array"
    );
    let non_obj = crate::wire_parse::parse_models_payload_str(ProviderDialect::GoogleGemini, "[]");
    assert!(non_obj.is_ok_and(|v| v.is_empty()));
}

#[test]
fn user_visible_heal_codes_match_flutter_composer_notice() -> std::io::Result<()> {
    let composer_notice = std::fs::read_to_string(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../apps/bistre_app/lib/features/chat/composer/composer_notice.dart"),
    )?;

    let all_heals = [
        Http400Heal::ConvertGeminiTurnsToSteps,
        Http400Heal::ConvertGeminiStepsToTurns,
        Http400Heal::StripOpaqueThoughtSignatures,
        Http400Heal::StripContextManagement,
        Http400Heal::StripReplyPrefill,
        Http400Heal::DowngradeAnthropicTopLevelCacheToBlock,
        Http400Heal::StripPromptCacheControl,
        Http400Heal::StripGeminiApiRevision,
        Http400Heal::StripInclude,
        Http400Heal::FallbackInputFileToExtractedText,
        Http400Heal::StripAnthropicThinkingDisplay,
        Http400Heal::StripAnthropicAdaptiveThinking,
        Http400Heal::GeminiThinkingLevelToBudget,
        Http400Heal::StripStreamOptions,
        Http400Heal::ToggleMaxTokensField,
        Http400Heal::StripBuiltinTools,
        Http400Heal::StripSamplingParams,
        Http400Heal::StripServiceTier,
        Http400Heal::DropReasoning,
    ];

    // Compile-time exhaustiveness guard when new Http400Heal variants are added.
    let is_listed = |heal: Http400Heal| match heal {
        Http400Heal::ConvertGeminiTurnsToSteps
        | Http400Heal::ConvertGeminiStepsToTurns
        | Http400Heal::StripOpaqueThoughtSignatures
        | Http400Heal::StripContextManagement
        | Http400Heal::StripReplyPrefill
        | Http400Heal::DowngradeAnthropicTopLevelCacheToBlock
        | Http400Heal::StripPromptCacheControl
        | Http400Heal::StripGeminiApiRevision
        | Http400Heal::StripInclude
        | Http400Heal::FallbackInputFileToExtractedText
        | Http400Heal::StripAnthropicThinkingDisplay
        | Http400Heal::StripAnthropicAdaptiveThinking
        | Http400Heal::GeminiThinkingLevelToBudget
        | Http400Heal::StripStreamOptions
        | Http400Heal::ToggleMaxTokensField
        | Http400Heal::StripBuiltinTools
        | Http400Heal::StripSamplingParams
        | Http400Heal::StripServiceTier
        | Http400Heal::DropReasoning => all_heals.contains(&heal),
    };

    let empty_body = json!({});
    let mut expected_codes: Vec<&str> = all_heals
        .into_iter()
        .filter(|heal| {
            assert!(is_listed(*heal));
            heal.is_user_visible()
        })
        .map(|heal| heal_event_for_step(heal, &empty_body, "").code())
        .collect();
    expected_codes.extend(["heal_drop_reasoning_once", "heal_drop_server_chain"]);

    let missing: Vec<&str> = expected_codes
        .into_iter()
        .filter(|code| !composer_notice.contains(&format!("'{code}'")))
        .collect();
    assert!(
        missing.is_empty(),
        "user-visible heal codes missing from composer_notice.dart: {missing:?}"
    );
    Ok(())
}

#[test]
fn files_api_header_heal_and_toggle_max_tokens_direction_never_poison_cache() {
    use crate::capability_cache::CachedCapability;
    use crate::http_types::{HeaderMap, HeaderValue};

    let mut headers = HeaderMap::new();
    headers.insert(
        "anthropic-beta",
        HeaderValue::from_static("context-management-2025-06-27,files-api-2025-04-14"),
    );
    let mut wire = WireRequest {
        dialect: ProviderDialect::Anthropic,
        method: Method::POST,
        url: "https://api.anthropic.com/v1/messages".to_owned(),
        headers,
        body: Some(crate::privacy_policy::WireBody::JsonValue(
            json!({"model": "test-chat-model", "context_management": {"edits": []}}),
        )),
        auth: crate::providers::AuthMode::Native,
        allow_insecure_http: false,
    };
    let mut heals = Vec::new();
    assert!(try_heal_header_error(
        &mut wire,
        r#"{"error":{"message":"Unsupported beta header: files-api-2025-04-14"}}"#,
        &mut heals,
    ));
    assert_eq!(heals, [HealEvent::StripFilesApiBeta]);
    assert!(CachedCapability::from_heal_event(HealEvent::StripFilesApiBeta).is_none());
    assert!(wire.body_value().get("context_management").is_some());

    // Toggle max_completion_tokens -> max_tokens must not cache UseMaxCompletionTokens.
    let empty: HashMap<String, String> = HashMap::new();
    let mut notices = Vec::new();
    let mut cursor = 0;
    let mut pending = Vec::new();
    let mut wire_oai = WireRequest {
        dialect: ProviderDialect::CustomOpenAi,
        method: Method::POST,
        url: "https://example.invalid/v1/chat/completions".to_owned(),
        headers: HeaderMap::new(),
        body: Some(crate::privacy_policy::WireBody::JsonValue(
            json!({"model": "test-chat-model", "max_completion_tokens": 512}),
        )),
        auth: crate::providers::AuthMode::Native,
        allow_insecure_http: false,
    };
    let mut applied = Vec::new();
    assert!(try_apply_wire_heal_step(
        &mut wire_oai,
        &mut cursor,
        "bad request",
        &empty,
        &mut applied,
        &mut pending,
        &mut notices,
    ));
    assert_eq!(applied, Vec::new());
    assert_eq!(pending, [HealEvent::UseMaxTokens]);
    assert!(CachedCapability::from_heal_event(HealEvent::UseMaxTokens).is_none());
    assert_eq!(
        CachedCapability::from_heal_event(HealEvent::UseMaxCompletionTokens),
        Some(CachedCapability::UseMaxCompletionTokens)
    );
}

#[test]
fn failure_error_redacts_echoed_openai_api_key() {
    let secret = ["sk-", "proj-TestSecretKey1234567890"].concat();
    let body = format!(
        r#"{{"error":{{"message":"Incorrect API key provided: {secret}. You can find your API key in the dashboard."}}}}"#
    );
    let reason = crate::finish::provider_reason(&body);
    let err = failure_error(FailureKind::Auth, 401, None, reason.as_deref());
    let detail = err.detail_code.as_deref().unwrap_or("");
    assert!(detail.contains("[REDACTED]"), "{detail}");
    assert!(!detail.contains(&secret), "{detail}");
}
