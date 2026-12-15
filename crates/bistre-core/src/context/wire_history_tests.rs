//! Unit tests for `wire_history.rs`.

use super::*;
use crate::replay_policy::{TurnOriginMeta, blake3_short_hash};
use bistre_protocol::ProviderDialect;
use std::collections::HashMap;

fn rec(id: &str, role: NodeRole, content: &str, meta: Option<Value>, at: i64) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta.map(|m| m.to_string()),
        created_at_ms: at,
    }
}

/// Null fields in a stored reasoning item are never sent back.
#[test]
fn replayed_reasoning_items_carry_no_null_fields() {
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::OpenAi,
        provider_id: "p1".to_owned(),
        model_id: "m".to_owned(),
        system_hash: blake3_short_hash(""),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [{
            "kind": "open_ai_reasoning",
            "id": "rs_1",
            "summary": [{ "type": "summary_text", "text": "x", "status": null }],
            "encrypted_content": "enc"
        }]
    });
    let history = vec![
        rec("u1", NodeRole::User, "Hi", None, 1),
        rec("a1", NodeRole::Assistant, "Hello", Some(meta), 2),
        rec("u2", NodeRole::User, "Next", None, 3),
    ];
    let ctx = ReplayContext::new(ProviderDialect::OpenAi, "p1", "m", "", "", Some("t1"));
    let items = build_openai_responses_input_with_ctx(&history, None, Some(&ctx));
    let text = Value::Array(items).to_string();
    assert!(text.contains("\"encrypted_content\":\"enc\""), "{text}");
    assert!(!text.contains("null"), "{text}");
}

#[test]
fn replays_anthropic_thinking_signature_only_when_prefix_matches_and_drops_on_switch() {
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::Anthropic,
        provider_id: "p1".to_owned(),
        model_id: "claude-x".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [
            { "kind": "anthropic_thinking", "thinking": "chain", "signature": "sig_123" },
            { "kind": "anthropic_redacted_thinking", "data": "redacted_9" }
        ],
        "thinking_text": "chain"
    })
    .to_string();
    let history = vec![
        NodeRecord {
            id: "u1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Hi".to_owned(),
            provider_meta_json: None,
            created_at_ms: 1,
        },
        NodeRecord {
            id: "a1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("u1".to_owned()),
            role: NodeRole::Assistant,
            content: "Hello".to_owned(),
            provider_meta_json: Some(meta),
            created_at_ms: 2,
        },
        NodeRecord {
            id: "u2".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("a1".to_owned()),
            role: NodeRole::User,
            content: "Next".to_owned(),
            provider_meta_json: None,
            created_at_ms: 3,
        },
    ];

    // Exact same Anthropic context -> verbatim thinking + redacted_thinking replayed!
    let same = ReplayContext::new(
        ProviderDialect::Anthropic,
        "p1",
        "claude-x",
        "sys",
        "",
        Some("t1"),
    );
    let msgs = build_anthropic_messages_with_ctx(&history, None, Some(&same));
    assert_eq!(msgs[1]["content"][0]["type"], "thinking");
    assert_eq!(msgs[1]["content"][0]["signature"], "sig_123");
    assert_eq!(msgs[1]["content"][1]["type"], "redacted_thinking");
    assert_eq!(msgs[1]["content"][1]["data"], "redacted_9");

    // System prompt mutated mid-chat -> thinking blocks stripped cleanly (zero prefix 400)!
    let changed_sys = ReplayContext::new(
        ProviderDialect::Anthropic,
        "p1",
        "claude-x",
        "new-sys",
        "",
        Some("t1"),
    );
    let msgs_mut = build_anthropic_messages_with_ctx(&history, None, Some(&changed_sys));
    assert_eq!(msgs_mut[1]["content"], "Hello");

    // Switched to OpenAI mid-chat -> zero Anthropic signatures leaked; 8k handoff included!
    let oai_ctx = ReplayContext::new(
        ProviderDialect::OpenAi,
        "p2",
        "oai-x",
        "sys",
        "",
        Some("t1"),
    );
    let oai_in = build_openai_responses_input_with_ctx(&history, None, Some(&oai_ctx));
    let serialized = Value::Array(oai_in).to_string();
    assert!(!serialized.contains("sig_123"));
    assert!(!serialized.contains("redacted_9"));
    assert!(serialized.contains("Prior reasoning summary"));
}

#[test]
fn orphan_tool_call_without_result_is_pruned_before_wire_serialization() {
    let meta = json!({
        "tool_calls": [{ "call_id": "call_orphan", "name": "read", "arguments_json": "{}" }]
    })
    .to_string();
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
            content: "Checking".to_owned(),
            provider_meta_json: Some(meta),
            created_at_ms: 2,
        },
        NodeRecord {
            id: "u2".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: Some("a1".to_owned()),
            role: NodeRole::User,
            content: "Never mind".to_owned(),
            provider_meta_json: None,
            created_at_ms: 3,
        },
    ];
    let anth = build_anthropic_messages_with_ctx(&history, None, None);
    assert!(!Value::Array(anth).to_string().contains("call_orphan"));
    let oai = build_openai_responses_input_with_ctx(&history, None, None);
    assert!(!Value::Array(oai).to_string().contains("call_orphan"));
}

#[test]
fn image_retention_evicts_oldest_images_past_window_to_text_notes() {
    let history: Vec<NodeRecord> = (0..10)
        .map(|i| NodeRecord {
            id: format!("u{i}"),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: format!("Turn {i}"),
            provider_meta_json: Some(
                json!({
                    "attachments": [{
                        "id": format!("att_{i}"),
                        "name": format!("img_{i}.png"),
                        "mime_type": "image/png",
                        "blob_rel_path": format!("attachments/img_{i}.png"),
                        "size_bytes": 128,
                        "blake3_hex": "00"
                    }]
                })
                .to_string(),
            ),
            created_at_ms: i,
        })
        .collect();
    let oai = build_openai_responses_input_with_ctx(&history, None, None);
    let first_text = oai[0]["content"].as_str().unwrap_or("");
    let second_text = oai[1]["content"].as_str().unwrap_or("");
    let third_text = oai[2]["content"].as_str().unwrap_or("");
    assert!(first_text.contains("[Earlier image omitted: img_0.png]"));
    assert!(second_text.contains("[Earlier image omitted: img_1.png]"));
    assert!(!third_text.contains("Earlier image omitted"));
}

fn no_uris() -> HashMap<String, String> {
    HashMap::new()
}

/// Arguments the model sent as broken JSON go back raw, next to the error result, never as a
/// call it made with no arguments.
#[test]
fn invalid_tool_arguments_are_replayed_raw_never_as_empty_objects() {
    let raw = r#"{"path": "#;
    let calls = json!({"tool_calls":[{"call_id":"c1","name":"read","arguments_json":raw}]});
    let result = json!({"tool_result":{"call_id":"c1","name":"read","is_error":true}});
    let history = vec![
        rec("u1", NodeRole::User, "Go", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(calls), 2),
        rec("r1", NodeRole::Tool, "invalid arguments", Some(result), 3),
    ];
    let want = json!({ "INVALID_JSON": raw });
    let anth = build_anthropic_messages_with_ctx(&history, None, None);
    assert_eq!(anth[1]["content"][0]["input"], want);
    let generate = build_gemini_generate_contents_with_ctx(&history, None, &no_uris(), None);
    assert_eq!(generate[1]["parts"][0]["functionCall"]["args"], want);
    let interactions =
        build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), None, 0);
    assert_eq!(interactions[1]["type"], "function_call");
    assert_eq!(interactions[1]["arguments"], want);
}

/// Providers that send no call id leave `call_0` on every turn; replayed to a target that
/// needs unique ids, each call and its result get the same new id, distinct per turn. A
/// unique valid id is sent as stored.
#[test]
fn reused_call_ids_across_turns_are_remapped_as_pairs() {
    let call =
        |id: &str| json!({"tool_calls":[{"call_id":id,"name":"read","arguments_json":"{}"}]});
    let res = |id: &str| json!({"tool_result":{"call_id":id,"name":"read"}});
    let history = vec![
        rec("u1", NodeRole::User, "a", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(call("call_0")), 2),
        rec("r1", NodeRole::Tool, "one", Some(res("call_0")), 3),
        rec("a2", NodeRole::Assistant, "", Some(call("call_0")), 4),
        rec("r2", NodeRole::Tool, "two", Some(res("call_0")), 5),
        rec("a3", NodeRole::Assistant, "", Some(call("toolu_01")), 6),
        rec("r3", NodeRole::Tool, "three", Some(res("toolu_01")), 7),
        rec("u2", NodeRole::User, "b", None, 8),
    ];
    let msgs = build_anthropic_messages_with_ctx(&history, None, None);
    let use_id = |i: usize| {
        msgs[i]["content"][0]["id"]
            .as_str()
            .unwrap_or("")
            .to_owned()
    };
    let res_id = |i: usize| {
        msgs[i]["content"][0]["tool_use_id"]
            .as_str()
            .unwrap_or("")
            .to_owned()
    };
    assert_eq!(use_id(1), res_id(2));
    assert_eq!(use_id(3), res_id(4));
    assert_ne!(use_id(1), use_id(3));
    assert_eq!(use_id(5), "toolu_01");
    assert_eq!(res_id(6), "toolu_01");
    let again = build_anthropic_messages_with_ctx(&history, None, None);
    assert_eq!(again, msgs, "the remap is deterministic");
}

/// `OpenRouter` `reasoning_details` go back unmodified on a tool-call turn to the model that
/// made them; after a model switch only the unsigned, unencrypted entries go; and no other
/// target ever receives the field.
#[test]
fn openrouter_reasoning_details_replay_only_to_openrouter() {
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::CustomOpenAi,
        provider_id: "openrouter".to_owned(),
        model_id: "v/m1".to_owned(),
        system_hash: blake3_short_hash(""),
        tools_hash: blake3_short_hash(""),
    };
    let details = json!([
        {"type":"reasoning.text","text":"t","signature":"s","format":"anthropic-claude-v1"},
        {"type":"reasoning.encrypted","id":"c1","data":"E"},
        {"type":"reasoning.summary","summary":"sum"}
    ]);
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [{"kind": "open_router_details", "details": details}],
        "tool_calls": [{"call_id":"c1","name":"read","arguments_json":"{}"}]
    });
    let result = json!({"tool_result":{"call_id":"c1","name":"read"}});
    let history = vec![
        rec("u1", NodeRole::User, "Go", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(meta), 2),
        rec("r1", NodeRole::Tool, "ok", Some(result), 3),
    ];
    let ctx = |model: &str| {
        ReplayContext::new(
            ProviderDialect::CustomOpenAi,
            "openrouter",
            model,
            "",
            "",
            Some("t1"),
        )
    };
    let same =
        build_openai_compat_messages_with_ctx(&history, None, Some(&ctx("v/m1")), true, None);
    assert_eq!(same[1]["reasoning_details"], details);
    assert_eq!(same[1]["tool_calls"][0]["id"], "c1", "linked ids are kept");
    let switched =
        build_openai_compat_messages_with_ctx(&history, None, Some(&ctx("v/m2")), true, None);
    assert_eq!(
        switched[1]["reasoning_details"],
        json!([{"type":"reasoning.summary","summary":"sum"}])
    );
    let elsewhere =
        build_openai_compat_messages_with_ctx(&history, None, Some(&ctx("v/m1")), false, None);
    assert!(elsewhere[1].get("reasoning_details").is_none());
    let anth = ReplayContext::new(ProviderDialect::Anthropic, "a", "m", "", "", Some("t1"));
    let text = Value::Array(build_anthropic_messages_with_ctx(
        &history,
        None,
        Some(&anth),
    ));
    assert!(!text.to_string().contains("reasoning.encrypted"), "{text}");
}

/// Prompt caches match byte for byte, so a replayed tool call must serialize the same way
/// every turn whatever key order the model streamed: `serde_json` maps are sorted, and this
/// pins it (no `preserve_order`).
#[test]
fn a_replayed_tool_call_serializes_the_same_bytes_every_turn() {
    let call = |args: &str| json!({ "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": args }] });
    let result = json!({ "tool_result": { "call_id": "c1", "name": "read" } });
    let turn = |args: &str| {
        vec![
            rec("u1", NodeRole::User, "Hi", None, 1),
            rec("a1", NodeRole::Assistant, "", Some(call(args)), 2),
            rec("r1", NodeRole::Tool, "ok", Some(result.clone()), 3),
        ]
    };
    let anthropic = |history: &[NodeRecord]| {
        Value::Array(build_anthropic_messages_with_ctx(history, None, None)).to_string()
    };
    let streamed = anthropic(&turn(r#"{"path":"a.md","limit":5}"#));
    assert_eq!(streamed, anthropic(&turn(r#"{"limit":5,"path":"a.md"}"#)));
    assert!(
        streamed.contains(r#""input":{"limit":5,"path":"a.md"}"#),
        "{streamed}"
    );
}

#[test]
fn transient_screenshots_attach_to_all_provider_dialects() {
    let imgs = vec!["iVBORw0KGgo=".to_owned()];

    let mut compat = Vec::new();
    append_transient_images(ProviderDialect::CustomOpenAi, &mut compat, &imgs);
    assert_eq!(compat.len(), 1);
    assert_eq!(
        compat[0]["content"][1]["image_url"]["url"],
        "data:image/png;base64,iVBORw0KGgo="
    );

    let mut responses = Vec::new();
    append_transient_images(ProviderDialect::OpenAi, &mut responses, &imgs);
    assert_eq!(responses.len(), 1);
    assert_eq!(
        responses[0]["content"][1]["image_url"],
        "data:image/png;base64,iVBORw0KGgo="
    );

    let mut anthropic = Vec::new();
    append_transient_images(ProviderDialect::Anthropic, &mut anthropic, &imgs);
    assert_eq!(anthropic.len(), 1);
    assert_eq!(anthropic[0]["content"][1]["source"]["data"], "iVBORw0KGgo=");

    let mut gemini_ix = Vec::new();
    append_transient_images(ProviderDialect::GoogleGemini, &mut gemini_ix, &imgs);
    assert_eq!(gemini_ix.len(), 1);
    assert_eq!(gemini_ix[0]["content"][1]["data"], "iVBORw0KGgo=");

    let mut gemini_gc = Vec::new();
    append_transient_images_gemini_gc(&mut gemini_gc, &imgs);
    assert_eq!(gemini_gc.len(), 1);
    assert_eq!(
        gemini_gc[0]["parts"][1]["inlineData"]["data"],
        "iVBORw0KGgo="
    );
}

#[test]
fn gemini_interactions_function_call_omits_thought_signature_and_converts_to_step_list() {
    use crate::error_policy::{
        FailureKind, Http400Heal, apply_next_heal_for_dialect, classify_http_failure,
    };
    use crate::replay_policy::{ReplayContext, TurnOriginMeta, blake3_short_hash};

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::GoogleGemini,
        provider_id: "g".to_owned(),
        model_id: "m".to_owned(),
        system_hash: blake3_short_hash(""),
        tools_hash: blake3_short_hash(""),
    };
    let calls = json!({
        "origin": origin,
        "tool_calls": [{
            "call_id": "call_1",
            "name": "web_search",
            "arguments_json": r#"{"query":"bistre"}"#,
            "thought_signature": "sig_live_1"
        }]
    });
    let result = json!({
        "tool_result": { "call_id": "call_1", "name": "web_search", "is_error": false }
    });
    let history = vec![
        rec("u1", NodeRole::User, "Search bistre", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(calls), 2),
        rec("t1", NodeRole::Tool, "Result line", Some(result), 3),
    ];
    let ctx = ReplayContext::new(ProviderDialect::GoogleGemini, "g", "m", "", "", Some("t"));
    let steps = build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), Some(&ctx), 0);
    // Native step_list: verified signature goes on a preceding `thought` step, never on `function_call`.
    let types: Vec<&str> = steps
        .iter()
        .filter_map(|s| s.get("type").and_then(Value::as_str))
        .collect();
    assert_eq!(
        types,
        ["user_input", "thought", "function_call", "function_result"]
    );
    assert_eq!(steps[1]["signature"], "sig_live_1");
    assert!(steps[2].get("thought_signature").is_none());

    // Without replay_ctx (or without a signature), never emit the generateContent bypass sentinel.
    let no_ctx_steps =
        build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), None, 0);
    assert_eq!(no_ctx_steps[1]["type"], "function_call");
    assert!(no_ctx_steps[1].get("thought_signature").is_none());

    // Deterministic 400 errors ending in "then try again." must stay BadRequest (never Transient).
    let err_sig = "A selected setting isn't available for this model. Unknown parameter 'thought_signature' at 'input[3].content[0]'. Change the model settings or choose another model, then try again.";
    assert_eq!(classify_http_failure(400, err_sig), FailureKind::BadRequest);
    let err_steps = "The model couldn't process this request. When using the steps-based API version, use step_list input format instead of turn_list. Change the request as described, then try again.";
    assert_eq!(
        classify_http_failure(400, err_steps),
        FailureKind::BadRequest
    );

    // Reverse heal converts step_list to turn_list only if an older proxy explicitly asks for turn_list,
    // and forward heal converts turn_list back to step_list cleanly.
    let mut body = json!({ "model": "m", "input": steps });
    let mut cursor = 0;
    let rev_heal = apply_next_heal_for_dialect(
        ProviderDialect::GoogleGemini,
        &mut body,
        &mut cursor,
        "Invalid input: this legacy endpoint expects turn_list format.",
    );
    assert_eq!(rev_heal, Some(Http400Heal::ConvertGeminiStepsToTurns));
    assert_eq!(body["input"][0]["role"], "user");
    assert_eq!(body["input"][1]["role"], "model");

    let mut fwd_cursor = 0;
    let fwd_heal = apply_next_heal_for_dialect(
        ProviderDialect::GoogleGemini,
        &mut body,
        &mut fwd_cursor,
        err_steps,
    );
    assert_eq!(fwd_heal, Some(Http400Heal::ConvertGeminiTurnsToSteps));
    let healed_steps = body["input"].as_array().map_or(&[][..], Vec::as_slice);
    let healed_types: Vec<&str> = healed_steps
        .iter()
        .filter_map(|s| s.get("type").and_then(Value::as_str))
        .collect();
    assert_eq!(
        healed_types,
        ["user_input", "thought", "function_call", "function_result"]
    );
}

#[tokio::test]
async fn gemini_interactions_sends_native_step_list_and_exits_on_keep_alive_terminal_frame()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::AtomicBool;
    use std::time::{Duration, Instant};

    use bistre_protocol::GenerationParams;

    use crate::providers::{build_http_client, stream_completion};
    use crate::test_support::{MockServer, Scripted, ScriptedBody, keys, provider, user_turn};

    let terminal_sse = "data: {\"event_type\":\"interaction.complete\",\"interaction\":{\"id\":\"i_steps_1\",\"steps\":[{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":\"Native steps reply\"}]}]}}\n\n";
    let server = MockServer::start(vec![
        // Hold the socket open after the hard terminal SSE frame to prove streaming exits
        // immediately instead of stalling until the 90 s idle timeout.
        Scripted {
            status: 200,
            headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
            body: ScriptedBody::PartialThenHang(terminal_sse.as_bytes().to_vec()),
        },
    ])
    .await?;

    let profile = provider(ProviderDialect::GoogleGemini, server.base());
    let http = build_http_client()?;
    let cancel = AtomicBool::new(false);
    let started = Instant::now();
    let out = tokio::time::timeout(
        Duration::from_secs(5),
        stream_completion(
            &http,
            &profile,
            &keys(&["test-key"]),
            "models/gemini-test",
            "",
            &user_turn("Hello steps"),
            GenerationParams::default(),
            false,
            &cancel,
            |_| {},
        ),
    )
    .await??;
    let elapsed = started.elapsed();
    assert_eq!(out.full_text, "Native steps reply");
    assert!(
        elapsed < Duration::from_secs(3),
        "stream should exit immediately on interaction.complete, took {elapsed:?}"
    );
    assert_eq!(out.applied_heals, Vec::<String>::new());
    assert_eq!(out.notices, Vec::new());

    let recorded = server.finish().await;
    assert_eq!(recorded.len(), 1);
    assert_eq!(recorded[0].path, "/v1beta/interactions");
    let first_body = recorded[0].body_json()?;
    assert_eq!(first_body["model"], "gemini-test");
    assert_eq!(first_body["input"][0]["type"], "user_input");
    assert_eq!(first_body["input"][0]["content"][0]["text"], "Hello steps");
    Ok(())
}

#[tokio::test]
async fn gemini_step_list_400_never_silently_downgrades_while_404_falls_back_and_exits_cleanly()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::AtomicBool;
    use std::time::{Duration, Instant};

    use bistre_protocol::GenerationParams;

    use crate::providers::{build_http_client, stream_completion};
    use crate::test_support::{MockServer, Scripted, ScriptedBody, keys, provider, user_turn};

    // Case 1: A step_list/turn_list 400 must fail directly and NEVER silently downgrade to generateContent.
    let err_400 = json!({
        "error": {
            "message": "The model couldn't process this request. When using the steps-based API version, use step_list input format instead of turn_list."
        }
    });
    let no_fallback_server = MockServer::start(vec![Scripted::json(400, &err_400)]).await?;
    let http = build_http_client()?;
    let cancel = AtomicBool::new(false);
    let err = stream_completion(
        &http,
        &provider(ProviderDialect::GoogleGemini, no_fallback_server.base()),
        &keys(&["test-key"]),
        "gemini-test",
        "",
        &user_turn("Check no downgrade"),
        GenerationParams::default(),
        false,
        &cancel,
        |_| {},
    )
    .await
    .err()
    .ok_or("expected HTTP 400 error without fallback")?;
    assert!(
        err.detail_code
            .as_deref()
            .is_some_and(|d| d.contains("step_list")),
        "expected provider reason preserved, got {:?}",
        err.detail_code
    );
    let no_fb_reqs = no_fallback_server.finish().await;
    assert_eq!(no_fb_reqs.len(), 1);
    assert_eq!(no_fb_reqs[0].path, "/v1beta/interactions");

    // Case 2: HTTP 404 on /v1beta/interactions falls back to streamGenerateContent, records the
    // fallback in applied_heals, and exits immediately on finishReason + usageMetadata even when
    // the keep-alive socket stays open.
    let gc_sse = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Fallback reply\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":12,\"candidatesTokenCount\":4}}\n\n";
    let fallback_server = MockServer::start(vec![
        Scripted::json(404, &json!({"error": {"message": "Not Found"}})),
        Scripted {
            status: 200,
            headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
            body: ScriptedBody::PartialThenHang(gc_sse.as_bytes().to_vec()),
        },
    ])
    .await?;
    let started = Instant::now();
    let out = tokio::time::timeout(
        Duration::from_secs(5),
        stream_completion(
            &http,
            &provider(ProviderDialect::GoogleGemini, fallback_server.base()),
            &keys(&["test-key"]),
            "gemini-test",
            "",
            &user_turn("Fallback check"),
            GenerationParams::default(),
            false,
            &cancel,
            |_| {},
        ),
    )
    .await??;
    assert_eq!(out.full_text, "Fallback reply");
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "streamGenerateContent should exit immediately on finishReason + usageMetadata"
    );
    assert!(
        out.applied_heals
            .iter()
            .any(|h| h == "fallback_gemini_generate_content"),
        "expected fallback_gemini_generate_content in applied_heals, got {:?}",
        out.applied_heals
    );
    let fb_reqs = fallback_server.finish().await;
    assert_eq!(fb_reqs.len(), 2);
    assert_eq!(fb_reqs[0].path, "/v1beta/interactions");
    assert!(fb_reqs[1].path.contains(":streamGenerateContent"));
    Ok(())
}
