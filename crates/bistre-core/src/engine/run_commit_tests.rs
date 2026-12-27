//! Wire-format JSON parity unit tests for typed zero-DOM `AssistantProviderMeta`.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    StoredAttachment, UsageMetrics,
};
use serde_json::{Value, json};

use super::{AssistantMetaContext, encode_assistant_meta_json, fallback_origin};
use crate::finish::FinishKind;
use crate::grounding::parse_grounding_source;
use crate::providers::StreamOutcome;
use crate::replay_policy::{ContinuationSegment, ReasoningBlock, StoredToolCall};

fn test_provider(dialect: ProviderDialect) -> ProviderProfile {
    ProviderProfile {
        id: "prov-test".to_owned(),
        name: "Test Provider".to_owned(),
        dialect,
        base_url: "https://api.example.test".to_owned(),
        default_model: "test-chat-model".to_owned(),
        key_hint: String::new(),
        has_api_key: true,
        is_enabled: true,
        is_builtin: false,
        use_server_state_cache: false,
        icon_slug: "test-icon".to_owned(),
        custom_icon_path: String::new(),
        created_at_ms: 0,
        updated_at_ms: 0,
    }
}

fn parse_json(raw: &str) -> BistreResult<Value> {
    serde_json::from_str(raw)
        .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))
}

fn encode_meta(
    ctx: &AssistantMetaContext<'_>,
    outcome: &mut StreamOutcome,
    attachments: Option<&[StoredAttachment]>,
    had_media: bool,
) -> BistreResult<Value> {
    let raw = encode_assistant_meta_json(ctx, outcome, attachments, had_media)
        .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))?;
    parse_json(&raw)
}

#[test]
fn minimal_assistant_meta_omits_optional_fields_and_emits_all_usage_keys() -> BistreResult<()> {
    let provider = test_provider(ProviderDialect::OpenAi);
    let origin = fallback_origin(
        &provider,
        "test-chat-model",
        "sys-h".into(),
        "tool-h".into(),
    );
    let ctx = AssistantMetaContext {
        provider: &provider,
        model: "test-chat-model",
        request_id: "req-1",
        run_id: "r1",
        origin: &origin,
        store_enabled: false,
        elapsed_ms: 320,
        cost_known: false,
    };
    let mut outcome = StreamOutcome {
        full_text: "hello world ".repeat(10),
        thinking_text: "   \n\t ".to_owned(),
        thinking_duration_ms: 42,
        usage: UsageMetrics {
            input_tokens: 100,
            output_tokens: 20,
            cached_input_tokens: 10,
            cache_creation_input_tokens: 5,
            reasoning_tokens: 0,
            first_token_ms: 50,
            first_visible_ms: 60,
            usage_estimated: true,
            estimated_cost_micros: MoneyMicros::from_micros(750),
            ..UsageMetrics::default()
        },
        decode_ms: 200,
        output_chunks: 4,
        first_chunk_tokens: 2,
        ..StreamOutcome::default()
    };

    let parsed = encode_meta(&ctx, &mut outcome, None, false)?;
    let expected = json!({
        "provider_id": "prov-test",
        "provider_name": "Test Provider",
        "icon_slug": "test-icon",
        "model_id": "test-chat-model",
        "request_id": "req-1",
        "cancelled": false,
        "interrupted": false,
        "truncated": false,
        "run_id": "r1",
        "origin": {
            "dialect": "open_ai",
            "provider_id": "prov-test",
            "model_id": "test-chat-model",
            "system_hash": "sys-h",
            "tools_hash": "tool-h"
        },
        "input_tokens": 100,
        "output_tokens": 20,
        "cached_input_tokens": 10,
        "cache_creation_input_tokens": 5,
        "reasoning_tokens": 0,
        "first_token_ms": 50,
        "first_visible_ms": 60,
        "usage_estimated": true,
        "cost_micros": 750,
        "cost_known": false,
        "elapsed_ms": 320,
        "decode_ms": 200,
        "decode_tokens": 18,
        "decode_tokens_net": true,
        "generated_output_tokens": 20,
        "output_chunks": 4
    });
    assert_eq!(parsed, expected);
    Ok(())
}

#[test]
fn full_assistant_meta_preserves_optional_fields_grounding_thinking_and_reasoning()
-> BistreResult<()> {
    let provider = test_provider(ProviderDialect::GoogleGemini);
    let origin = fallback_origin(&provider, "test-chat-model", "s2".into(), "t2".into());
    let ctx = AssistantMetaContext {
        provider: &provider,
        model: "test-chat-model",
        request_id: "req-2",
        run_id: "r2",
        origin: &origin,
        store_enabled: true,
        elapsed_ms: 999,
        cost_known: true,
    };
    let source = parse_grounding_source("https://example.test/doc", "Example", Some("quote"))
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InternalError, "bad url"))?;
    let mut outcome = StreamOutcome {
        full_text: "answer".to_owned(),
        thinking_text: "step by step".to_owned(),
        thinking_duration_ms: 150,
        provider_response_id: Some("inter_123".to_owned()),
        finish: Some(FinishKind::Length),
        elapsed_ms: 500,
        reasoning_blocks: vec![ReasoningBlock::GeminiThought {
            text: "step".to_owned(),
            signature: Some("sig-1".to_owned()),
        }],
        tool_calls: vec![StoredToolCall {
            call_id: "call-1".to_owned(),
            name: "read_file".to_owned(),
            arguments_json: r#"{"path":"a.rs"}"#.to_owned(),
            thought_signature: None,
        }],
        grounding: vec![source],
        ..StreamOutcome::default()
    };
    let atts = [StoredAttachment {
        id: "att-1".to_owned(),
        name: "out.png".to_owned(),
        mime_type: "image/png".to_owned(),
        size_bytes: 128,
        blob_rel_path: "blobs/att-1.png".to_owned(),
        blake3_hex: "deadbeef".to_owned(),
    }];

    let parsed = encode_meta(&ctx, &mut outcome, Some(&atts), true)?;
    assert_eq!(parsed.get("truncated"), Some(&json!(true)));
    assert_eq!(parsed.get("elapsed_ms"), Some(&json!(500)));
    assert_eq!(parsed.get("cost_known"), Some(&json!(true)));
    assert_eq!(parsed.get("decode_tokens_net"), Some(&json!(true)));
    assert_eq!(
        parsed.get("server_state"),
        Some(&json!({ "interaction_id": "inter_123", "store_enabled": true }))
    );
    assert!(parsed.get("continuation_segments").is_none());
    assert!(parsed.get("reasoning_blocks").is_some());
    assert!(parsed.get("tool_calls").is_some());
    assert_eq!(parsed.pointer("/attachments/0/id"), Some(&json!("att-1")));
    assert_eq!(parsed.pointer("/grounding/v"), Some(&json!(1)));
    assert_eq!(
        parsed.pointer("/grounding/sources/0/url"),
        Some(&json!("https://example.test/doc"))
    );
    assert_eq!(parsed.get("thinking_text"), Some(&json!("step by step")));
    assert_eq!(parsed.get("thinking_duration_ms"), Some(&json!(150)));
    Ok(())
}

#[test]
fn continuation_segments_take_precedence_over_reasoning_blocks_when_two_or_more() -> BistreResult<()>
{
    let provider = test_provider(ProviderDialect::Anthropic);
    let origin = fallback_origin(&provider, "test-chat-model", "s3".into(), "t3".into());
    let ctx = AssistantMetaContext {
        provider: &provider,
        model: "test-chat-model",
        request_id: "req-3",
        run_id: "r3",
        origin: &origin,
        store_enabled: false,
        elapsed_ms: 100,
        cost_known: true,
    };
    let segment = |text: &str| ContinuationSegment {
        raw_text: text.to_owned(),
        reasoning_blocks: Vec::new(),
        origin: None,
        resume_prompt: None,
        placeholder_assistant: None,
        thinking_text: None,
        replay_reasoning_content: false,
        prune_resume_on_commit: false,
        created_at_ms: 0,
    };
    let mut outcome = StreamOutcome {
        provider_response_id: Some("resp_456".to_owned()),
        thinking_text: "only thinking".to_owned(),
        thinking_duration_ms: 88,
        reasoning_blocks: vec![ReasoningBlock::AnthropicRedactedThinking {
            data: "redacted".to_owned(),
        }],
        continuation_segments: vec![segment("part 1"), segment("part 2")],
        ..StreamOutcome::default()
    };

    let parsed = encode_meta(&ctx, &mut outcome, None, false)?;
    assert_eq!(parsed.get("interrupted"), Some(&json!(true)));
    assert_eq!(
        parsed.get("server_state"),
        Some(&json!({ "response_id": "resp_456", "store_enabled": false }))
    );
    assert!(parsed.get("continuation_segments").is_some());
    assert!(parsed.get("reasoning_blocks").is_none());
    Ok(())
}
