//! Verification tests for provider wire integrity, tool-call promotion, parallel IDs,
//! XML fence handling, Gemini summary deduplication, protocol dates, and HTTP 400 heals.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect, UsageMetrics};
use reqwest::header::{HeaderMap, HeaderValue};
use serde_json::{Value, json};

use crate::engine::background_resume::{
    build_background_cancel_request, build_background_resume_request,
};
use crate::error_policy::{Http400Heal, try_apply_wire_heal};
use crate::finish::FinishKind;
use crate::providers::{AuthMode, WireRequest};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, TurnOriginMeta, blake3_short_hash,
    safe_reasoning_blocks_for_target,
};
use crate::request_body::{
    ANTHROPIC_CODE_EXECUTION, ANTHROPIC_WEB_FETCH, is_verified_protocol_date,
    validate_protocol_version_headers,
};
use crate::tool_call_ids::{OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN, heal_and_dedup_tool_calls_filtered};
use crate::wire_history::build_openai_compat_messages_with_opts;
use crate::wire_parse::{merge_usage_of_frame, thinking_delta_of_frame};
use crate::wire_stream::StreamState;

#[test]
fn incomplete_tool_calls_are_dropped_while_completed_siblings_survive() {
    // OpenAI Responses: one completed function_call, one unclosed sibling dropped at EOF.
    let mut oai = StreamState::default();
    for frame in [
        r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_0","call_id":"call_ok","name":"read"}}"#,
        r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"a.rs\"}"}"#,
        r#"{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_0","status":"completed","call_id":"call_ok","name":"read","arguments":"{\"path\":\"a.rs\"}"}}"#,
        r#"{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_trunc","name":"edit"}}"#,
        r#"{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"path\":\"b.r"}"#,
    ] {
        oai.handle_payload(ProviderDialect::OpenAi, frame, &mut |_| {}, &mut |_| {});
    }
    oai.finalize(ProviderDialect::OpenAi);
    assert_eq!(oai.out.tool_calls.len(), 1);
    assert_eq!(
        oai.out.tool_calls.first().map(|c| c.call_id.as_str()),
        Some("call_ok")
    );
    assert!(oai.out.dropped_incomplete_tool_calls);

    // Anthropic: empty input tool_use normalizes "" -> "{}" on content_block_stop, while unclosed drops.
    let mut anth = StreamState::default();
    for frame in [
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"list_dir","input":{}}}"#,
        r#"{"type":"content_block_stop","index":0}"#,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_2","name":"read"}}"#,
        r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#,
    ] {
        anth.handle_payload(ProviderDialect::Anthropic, frame, &mut |_| {}, &mut |_| {});
    }
    anth.finalize(ProviderDialect::Anthropic);
    assert_eq!(anth.out.tool_calls.len(), 1);
    assert_eq!(
        anth.out
            .tool_calls
            .first()
            .map(|c| c.arguments_json.as_str()),
        Some("{}")
    );
    assert!(anth.out.dropped_incomplete_tool_calls);

    // Gemini classic partialArgs with willContinue: true -> false promotes only once finished.
    let mut gem = StreamState::default();
    for frame in [
        r#"{"candidates":[{"content":{"parts":[{"functionCall":{"id":"g1","name":"read","partialArgs":[{"jsonPath":"$.path","stringValue":"src/"}],"willContinue":true}}]}}]}"#,
        r#"{"candidates":[{"content":{"parts":[{"functionCall":{"partialArgs":[{"jsonPath":"$.path","stringValue":"lib.rs"}],"willContinue":false}}]},"finishReason":"STOP"}]}"#,
    ] {
        gem.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |_| {},
            &mut |_| {},
        );
    }
    gem.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(gem.out.tool_calls.len(), 1);
    assert_eq!(
        gem.out
            .tool_calls
            .first()
            .map(|c| c.arguments_json.as_str()),
        Some(r#"{"path":"src/lib.rs"}"#)
    );
}

#[test]
fn parallel_tool_call_slots_sort_numerically_and_dedup_colliding_ids() {
    let mut gem = StreamState::default();
    for frame in [
        r#"{"event_type":"step.start","index":10,"step":{"type":"function_call","id":"dup_id","name":"glob","arguments":{"pattern":"*.rs"}}}"#,
        r#"{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"dup_id","name":"read","arguments":{"path":"a.rs"}}}"#,
        r#"{"event_type":"interaction.completed","interaction":{"id":"i1","status":"requires_action"}}"#,
    ] {
        gem.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |_| {},
            &mut |_| {},
        );
    }
    gem.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(gem.out.tool_calls.len(), 2);
    // Numeric slot 2 precedes numeric slot 10, and colliding IDs are made distinct.
    assert_eq!(
        gem.out.tool_calls.first().map(|c| c.name.as_str()),
        Some("read")
    );
    assert_eq!(
        gem.out.tool_calls.get(1).map(|c| c.name.as_str()),
        Some("glob")
    );
    assert_ne!(
        gem.out.tool_calls.first().map(|c| c.call_id.as_str()),
        gem.out.tool_calls.get(1).map(|c| c.call_id.as_str())
    );

    // Anthropic content_block_start non-empty input seeds the tool buffer cleanly.
    let mut anth = StreamState::default();
    for frame in [
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_seed","name":"read","input":{"path":"main.rs"}}}"#,
        r#"{"type":"content_block_stop","index":0}"#,
    ] {
        anth.handle_payload(ProviderDialect::Anthropic, frame, &mut |_| {}, &mut |_| {});
    }
    anth.finalize(ProviderDialect::Anthropic);
    assert_eq!(
        anth.out
            .tool_calls
            .first()
            .map(|c| c.arguments_json.as_str()),
        Some(r#"{"path":"main.rs"}"#)
    );
}

#[test]
fn openai_chat_tool_call_ids_over_40_chars_remap_deterministically() {
    let long_id = "call_very_long_provider_identifier_exceeding_forty_characters_12345";
    assert!(long_id.len() > OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN);
    let history = vec![
        NodeRecord {
            id: "u1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Check file".to_owned(),
            provider_meta_json: None,
            created_at_ms: 1,
        },
        NodeRecord {
            id: "a1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("u1".to_owned()),
            role: NodeRole::Assistant,
            content: String::new(),
            provider_meta_json: Some(
                json!({
                    "tool_calls": [{
                        "call_id": long_id,
                        "name": "read",
                        "arguments_json": "{}"
                    }]
                })
                .to_string(),
            ),
            created_at_ms: 2,
        },
        NodeRecord {
            id: "r1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("a1".to_owned()),
            role: NodeRole::Tool,
            content: "ok".to_owned(),
            provider_meta_json: Some(
                json!({ "tool_result": { "call_id": long_id, "name": "read" } }).to_string(),
            ),
            created_at_ms: 3,
        },
    ];
    let msgs = build_openai_compat_messages_with_opts(&history, None, None, false, None, true);
    let asst_id = msgs
        .get(1)
        .and_then(|m| m.pointer("/tool_calls/0/id"))
        .and_then(Value::as_str);
    let tool_id = msgs
        .get(2)
        .and_then(|m| m.get("tool_call_id"))
        .and_then(Value::as_str);
    assert!(asst_id.is_some());
    assert_eq!(asst_id, tool_id);
    assert!(asst_id.is_some_and(|id| id.len() <= OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN));
}

#[test]
fn xml_tool_healing_skips_markdown_fences_and_checks_exact_tool_names() {
    let allowed: HashSet<String> = ["read".to_owned()].into_iter().collect();
    let text = concat!(
        "Example inside code fence:\n",
        "```xml\n<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"ignored.rs\"}}</tool_call>\n```\n",
        "<function_call>{\"name\":\"read_extra\",\"arguments\":{\"path\":\"wrong.rs\"}}</function_call>\n",
        "<function_call>{\"name\":\"read\",\"arguments\":{\"path\":\"real.rs\"}}</function_call>"
    );
    let (calls, cleaned) = heal_and_dedup_tool_calls_filtered(Vec::new(), text, Some(&allowed));
    assert_eq!(calls.len(), 1);
    assert_eq!(calls.first().map(|c| c.name.as_str()), Some("read"));
    assert_eq!(
        calls.first().and_then(|c| c.arguments.get("path")),
        Some(&json!("real.rs"))
    );
    assert!(cleaned.contains("ignored.rs"));
    assert!(!cleaned.contains("real.rs"));
}

#[test]
fn gemini_interactions_summary_frame_never_doubles_streamed_text_or_search_count() {
    let mut st = StreamState::default();
    let mut deltas = Vec::new();
    for frame in [
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Hello "}}"#,
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"world!"}}"#,
        r#"{"event_type":"interaction.completed","interaction":{"id":"i_sum","status":"completed","outputs":[{"type":"text","text":"Hello world!"}],"usage":{"total_input_tokens":50,"total_output_tokens":10,"total_tool_use_tokens":0,"tool_use_tokens_by_modality":[],"grounding_metadata":{"web_search_queries":["q1","q2"]},"search_queries":["q1","q2"]}}}"#,
    ] {
        st.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |d| deltas.push(d.to_owned()),
            &mut |_| {},
        );
    }
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.full_text, "Hello world!");
    assert_eq!(deltas.concat(), "Hello world!");

    let mut usage = UsageMetrics::default();
    let search_frame = json!({
        "event_type": "interaction.completed",
        "interaction": {
            "usage": {
                "total_input_tokens": 100,
                "total_output_tokens": 20,
                "tool_call_counts": { "google_search": 2 }
            },
            "outputs": [
                { "type": "google_search_call", "id": "s1" },
                { "type": "google_search_call", "id": "s2" }
            ]
        }
    });
    merge_usage_of_frame(ProviderDialect::GoogleGemini, &search_frame, &mut usage);
    assert_eq!(usage.web_searches, 2);
}

#[test]
fn openai_and_gemini_stream_dedup_enforces_monotonic_sequence_and_event_ids() {
    let mut oai = StreamState::default();
    for frame in [
        r#"{"type":"response.output_text.delta","sequence_number":1,"delta":"A"}"#,
        r#"{"type":"response.output_text.delta","sequence_number":2,"delta":"B"}"#,
        r#"{"type":"response.output_text.delta","sequence_number":2,"delta":"B"}"#,
        r#"{"type":"response.output_text.delta","sequence_number":1,"delta":"A"}"#,
        r#"{"type":"response.output_text.delta","sequence_number":3,"delta":"C"}"#,
    ] {
        oai.handle_payload(ProviderDialect::OpenAi, frame, &mut |_| {}, &mut |_| {});
    }
    assert_eq!(oai.out.full_text, "ABC");
    assert_eq!(oai.out.last_sequence_number, Some(3));

    let mut gem = StreamState::default();
    for frame in [
        r#"{"event_type":"step.delta","event_id":"ev_1","delta":{"type":"text","text":"X"}}"#,
        r#"{"event_type":"step.delta","event_id":"ev_1","delta":{"type":"text","text":"X"}}"#,
        r#"{"event_type":"step.delta","event_id":"ev_2","delta":{"type":"text","text":"Y"}}"#,
    ] {
        gem.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |_| {},
            &mut |_| {},
        );
    }
    assert_eq!(gem.out.full_text, "XY");
    assert_eq!(gem.out.last_event_id.as_deref(), Some("ev_2"));

    let cancel = build_background_cancel_request(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        AuthMode::Native,
        "resp_42",
        false,
        false,
    );
    assert_eq!(
        cancel.map(|r| (r.method, r.url)),
        Some((
            reqwest::Method::POST,
            "https://api.openai.com/v1/responses/resp_42/cancel".to_owned()
        ))
    );
    let resume = build_background_resume_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        AuthMode::Native,
        "int_9",
        Some("ev/1+2"),
        None,
        false,
        true,
    );
    assert!(resume.is_some_and(|r| r.url.contains("last_event_id=ev%2F1%2B2")));
}

#[test]
fn anthropic_protocol_states_ordering_and_version_validation() {
    let mut ctx_over = StreamState::default();
    for frame in [
        r#"{"type":"message_start","message":{"id":"m1"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial"}}"#,
        r#"{"type":"message_delta","delta":{"stop_reason":"model_context_window_exceeded"}}"#,
        r#"{"type":"message_stop"}"#,
    ] {
        ctx_over.handle_payload(ProviderDialect::Anthropic, frame, &mut |_| {}, &mut |_| {});
    }
    ctx_over.finalize(ProviderDialect::Anthropic);
    assert_eq!(ctx_over.out.finish, Some(FinishKind::ContextWindowExceeded));
    assert!(!ctx_over.out.interrupted);

    // message_stop without preceding message_delta marks stream interrupted.
    let mut unordered = StreamState::default();
    for frame in [
        r#"{"type":"message_start","message":{"id":"m2"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"cut"}}"#,
        r#"{"type":"message_stop"}"#,
    ] {
        unordered.handle_payload(ProviderDialect::Anthropic, frame, &mut |_| {}, &mut |_| {});
    }
    unordered.finalize(ProviderDialect::Anthropic);
    assert!(unordered.out.interrupted);

    assert!(is_verified_protocol_date("2023-06-01"));
    assert!(!is_verified_protocol_date("2099-01-01"));
    assert!(!is_verified_protocol_date("not-a-date"));
    let mut bad_headers = HeaderMap::new();
    bad_headers.insert("anthropic-version", HeaderValue::from_static("2099-01-01"));
    assert!(validate_protocol_version_headers(&bad_headers).is_err());
    assert_eq!(ANTHROPIC_WEB_FETCH, "web_fetch_20250910");
    assert_eq!(ANTHROPIC_CODE_EXECUTION, "code_execution_20250825");
}

#[test]
fn http_400_heals_clamp_budget_rewrite_gemini_level_strip_beta_and_drop_empty_blocks() {
    // 1. budget_tokens clamped strictly below max_tokens.
    let mut budget_body = json!({
        "max_tokens": 8_000,
        "thinking": { "type": "enabled", "budget_tokens": 16_000 }
    });
    assert!(Http400Heal::StripAnthropicAdaptiveThinking.apply(&mut budget_body));
    assert_eq!(
        budget_body.pointer("/thinking/budget_tokens"),
        Some(&json!(7_999))
    );

    // 2. Gemini thinking_level rewritten in both Interactions and generateContent shapes.
    let mut gem_ix = json!({ "generation_config": { "thinking_level": "xhigh" } });
    assert!(Http400Heal::GeminiThinkingLevelToBudget.apply(&mut gem_ix));
    assert_eq!(
        gem_ix.pointer("/generation_config/thinking_budget"),
        Some(&json!(24_576))
    );

    // 3. Stripping signatures disables thinking and drops empty assistant content blocks.
    let mut sig_body = json!({
        "thinking": { "type": "adaptive" },
        "messages": [
            { "role": "user", "content": "hi" },
            { "role": "assistant", "content": [
                { "type": "thinking", "thinking": "t", "signature": "bad_sig" }
            ]}
        ]
    });
    assert!(Http400Heal::StripOpaqueThoughtSignatures.apply(&mut sig_body));
    assert!(sig_body.get("thinking").is_none());
    assert_eq!(
        sig_body
            .get("messages")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );

    // 4. Stripping compaction/builtin tools strips matching anthropic-beta tokens.
    let mut headers = HeaderMap::new();
    headers.insert(
        "anthropic-beta",
        HeaderValue::from_static("context-management-2025-06-27,files-api-2025-04-14"),
    );
    let mut wire = WireRequest {
        dialect: ProviderDialect::Anthropic,
        method: reqwest::Method::POST,
        url: "https://api.anthropic.com/v1/messages".to_owned(),
        headers,
        body: Some(json!({ "context_management": { "edits": [] } })),
        auth: AuthMode::Native,
        allow_insecure_http: false,
        fallback: None,
    };
    let mut cursor = 0;
    let mut heals = Vec::new();
    let mut notices = Vec::new();
    assert!(try_apply_wire_heal(
        &mut wire,
        &mut cursor,
        "context_management is not supported",
        &HashMap::new(),
        &mut heals,
        &mut notices,
    ));
    let beta = wire
        .headers
        .get("anthropic-beta")
        .and_then(|v| match v.to_str() {
            Ok(s) => Some(s),
            Err(_) => None,
        });
    assert_eq!(beta, Some("files-api-2025-04-14"));
}

#[test]
fn replay_policy_preserves_anthropic_compaction_and_plain_json_extracts_thinking() {
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::Anthropic,
        provider_id: "anth".to_owned(),
        model_id: "test-reasoning-model".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    };
    let blocks = vec![ReasoningBlock::AnthropicCompaction {
        content: "Server summary".to_owned(),
    }];
    let ctx = ReplayContext::new(
        ProviderDialect::Anthropic,
        "anth",
        "test-reasoning-model",
        "sys",
        "",
        Some("t1"),
    );
    let meta = crate::replay_policy::ParsedTurnWireMeta {
        origin: Some(origin),
        reasoning_blocks: blocks.clone(),
        ..crate::replay_policy::ParsedTurnWireMeta::default()
    };
    let kept = safe_reasoning_blocks_for_target(&meta, &ctx, true);
    assert_eq!(kept, blocks);

    // Plain JSON thinking extraction across all 4 dialects.
    assert_eq!(
        thinking_delta_of_frame(
            ProviderDialect::OpenAi,
            &json!({"output":[{"type":"reasoning","summary":[{"type":"summary_text","text":"oai plan"}]}]})
        )
        .as_deref(),
        Some("oai plan")
    );
    assert_eq!(
        thinking_delta_of_frame(
            ProviderDialect::Anthropic,
            &json!({"type":"message","content":[{"type":"thinking","thinking":"anth plan"}]})
        )
        .as_deref(),
        Some("anth plan")
    );
    assert_eq!(
        thinking_delta_of_frame(
            ProviderDialect::CustomOpenAi,
            &json!({"choices":[{"message":{"reasoning_content":"compat plan","content":"ok"}}]})
        )
        .as_deref(),
        Some("compat plan")
    );
}

#[tokio::test]
async fn openai_responses_fallback_to_chat_completions_propagates_dialect_without_done()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::providers::stream_completion;
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    use bistre_protocol::GenerationParams;
    use std::sync::atomic::AtomicBool;

    let server = MockServer::start(vec![
        Scripted::json(404, &json!({"error": "responses endpoint not supported"})),
        Scripted::sse(concat!(
            "data: {\"choices\":[{\"delta\":{\"content\":\"Checking <tool_call>{\\\"name\\\":\\\"read\\\",\\\"arguments\\\":{\\\"path\\\":\\\"a.rs\\\"}}</tool_call>\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
        )),
    ])
    .await?;
    let http = crate::providers::build_http_client()?;
    let profile = provider(ProviderDialect::OpenAi, &format!("{}/v1", server.base()));
    let ring = keys(&["test-key"]);
    let cancel = AtomicBool::new(false);
    let outcome = stream_completion(
        &http,
        &profile,
        &ring,
        "test-chat-model",
        "",
        &user_turn("read a.rs"),
        GenerationParams::default(),
        true,
        &cancel,
        |_| {},
    )
    .await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 2);
    assert!(!outcome.interrupted);
    assert_eq!(outcome.tool_calls.len(), 1);
    assert_eq!(
        outcome.tool_calls.first().map(|c| c.name.as_str()),
        Some("read")
    );
    Ok(())
}

#[tokio::test]
async fn speculative_compat_ladder_caches_only_confirmed_winning_heal()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::providers::stream_completion;
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    use bistre_protocol::GenerationParams;
    use std::sync::atomic::AtomicBool;

    let server = MockServer::start(vec![
        Scripted::json(400, &json!({"error": {"message": "bad request"}})),
        Scripted::json(400, &json!({"error": {"message": "still bad"}})),
        Scripted::sse(
            "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n",
        ),
    ])
    .await?;
    let http = crate::providers::build_http_client()?;
    let profile = provider(
        ProviderDialect::CustomOpenAi,
        &format!("{}/v1", server.base()),
    );
    let ring = keys(&["test-key"]);
    let cancel = AtomicBool::new(false);
    let params = GenerationParams {
        max_output_tokens: Some(256),
        ..GenerationParams::default()
    };
    let outcome = stream_completion(
        &http,
        &profile,
        &ring,
        "test-chat-model",
        "",
        &user_turn("hi"),
        params,
        true,
        &cancel,
        |_| {},
    )
    .await?;
    let _seen = server.finish().await;
    assert_eq!(outcome.full_text, "ok");
    // Step 1 (StripStreamOptions) failed with 400; step 2 (ToggleMaxTokensField -> max_completion_tokens) won.
    assert_eq!(outcome.applied_heals, ["heal_use_max_completion_tokens"]);
    Ok(())
}
