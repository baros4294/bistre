//! Unit tests for `wire_history.rs`.

use super::*;
use crate::providers::StreamRequestOptions;
use crate::replay_policy::{ReplayContext, TurnOriginMeta, blake3_short_hash};
use crate::wire_history_gemini::{
    build_gemini_generate_contents_with_opts, build_gemini_interactions_input_with_opts,
};
use bistre_protocol::ProviderDialect;
use serde_json::{Value, json};
use std::collections::HashMap;

pub(crate) fn build_gemini_interactions_input_with_ctx<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    chain_skip: usize,
) -> Vec<Value> {
    let opts = StreamRequestOptions {
        replay_ctx,
        ..Default::default()
    };
    build_gemini_interactions_input_with_opts(
        history,
        data_dir,
        gemini_uris,
        chain_skip,
        true,
        &opts,
    )
}

pub(crate) fn build_gemini_generate_contents_with_ctx<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
) -> Vec<Value> {
    build_gemini_generate_contents_with_opts(history, data_dir, gemini_uris, replay_ctx, None, true)
}

pub(crate) fn build_openai_responses_input_with_ctx(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
) -> Vec<Value> {
    let empty: HashMap<String, String> = HashMap::new();
    build_openai_responses_input_with_opts(history, data_dir, &empty, replay_ctx, 0, None, true)
}

pub(crate) fn build_anthropic_messages_with_ctx(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
) -> Vec<Value> {
    let empty: HashMap<String, String> = HashMap::new();
    build_anthropic_messages_with_opts(history, data_dir, &empty, replay_ctx, None, true)
}

pub(crate) fn build_openai_compat_messages_with_ctx(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
) -> Vec<Value> {
    build_openai_compat_messages_with_opts(history, data_dir, replay_ctx, openrouter, reads, true)
}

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

fn at<'a>(items: &'a [Value], idx: usize, ptr: &str) -> &'a Value {
    items
        .get(idx)
        .and_then(|v| v.pointer(ptr))
        .unwrap_or(&Value::Null)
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
        model_id: crate::test_support::TEST_ANTHROPIC_MODEL.to_owned(),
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
        crate::test_support::TEST_ANTHROPIC_MODEL,
        "sys",
        "",
        Some("t1"),
    );
    let msgs = build_anthropic_messages_with_ctx(&history, None, Some(&same));
    assert_eq!(at(&msgs, 1, "/content/0/type"), "thinking");
    assert_eq!(at(&msgs, 1, "/content/0/signature"), "sig_123");
    assert_eq!(at(&msgs, 1, "/content/1/type"), "redacted_thinking");
    assert_eq!(at(&msgs, 1, "/content/1/data"), "redacted_9");

    // System prompt mutated mid-chat -> thinking blocks stripped cleanly (zero prefix 400)!
    let changed_sys = ReplayContext::new(
        ProviderDialect::Anthropic,
        "p1",
        crate::test_support::TEST_ANTHROPIC_MODEL,
        "new-sys",
        "",
        Some("t1"),
    );
    let msgs_mut = build_anthropic_messages_with_ctx(&history, None, Some(&changed_sys));
    assert_eq!(at(&msgs_mut, 1, "/content"), "Hello");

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
    let first_text = at(&oai, 0, "/content").as_str().unwrap_or("");
    let second_text = at(&oai, 1, "/content").as_str().unwrap_or("");
    let third_text = at(&oai, 2, "/content").as_str().unwrap_or("");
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
    assert_eq!(at(&anth, 1, "/content/0/input"), &want);
    let generate = build_gemini_generate_contents_with_ctx(&history, None, &no_uris(), None);
    assert_eq!(at(&generate, 1, "/parts/0/functionCall/args"), &want);
    let interactions =
        build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), None, 0);
    assert_eq!(at(&interactions, 1, "/type"), "function_call");
    assert_eq!(at(&interactions, 1, "/arguments"), &want);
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
        at(&msgs, i, "/content/0/id")
            .as_str()
            .unwrap_or("")
            .to_owned()
    };
    let res_id = |i: usize| {
        at(&msgs, i, "/content/0/tool_use_id")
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
    assert_eq!(at(&same, 1, "/reasoning_details"), &details);
    assert_eq!(
        at(&same, 1, "/tool_calls/0/id"),
        "c1",
        "linked ids are kept"
    );
    let switched =
        build_openai_compat_messages_with_ctx(&history, None, Some(&ctx("v/m2")), true, None);
    assert_eq!(
        at(&switched, 1, "/reasoning_details"),
        &json!([{"type":"reasoning.summary","summary":"sum"}])
    );
    let elsewhere =
        build_openai_compat_messages_with_ctx(&history, None, Some(&ctx("v/m1")), false, None);
    assert!(at(&elsewhere, 1, "/reasoning_details").is_null());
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
        at(&compat, 0, "/content/1/image_url/url"),
        "data:image/png;base64,iVBORw0KGgo="
    );

    let mut responses = Vec::new();
    append_transient_images(ProviderDialect::OpenAi, &mut responses, &imgs);
    assert_eq!(responses.len(), 1);
    assert_eq!(
        at(&responses, 0, "/content/1/image_url"),
        "data:image/png;base64,iVBORw0KGgo="
    );

    let mut anthropic = Vec::new();
    append_transient_images(ProviderDialect::Anthropic, &mut anthropic, &imgs);
    assert_eq!(anthropic.len(), 1);
    assert_eq!(at(&anthropic, 0, "/content/1/source/data"), "iVBORw0KGgo=");

    let mut gemini_ix = Vec::new();
    append_transient_images(ProviderDialect::GoogleGemini, &mut gemini_ix, &imgs);
    assert_eq!(gemini_ix.len(), 1);
    assert_eq!(at(&gemini_ix, 0, "/content/1/data"), "iVBORw0KGgo=");

    let mut gemini_gc = Vec::new();
    append_transient_images_gemini_gc(&mut gemini_gc, &imgs);
    assert_eq!(gemini_gc.len(), 1);
    assert_eq!(
        at(&gemini_gc, 0, "/parts/1/inlineData/data"),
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
    let step_types = |list: &[Value]| -> Vec<String> {
        list.iter()
            .filter_map(|s| s.get("type").and_then(Value::as_str).map(str::to_owned))
            .collect()
    };
    let ctx = ReplayContext::new(ProviderDialect::GoogleGemini, "g", "m", "", "", Some("t"));
    let steps = build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), Some(&ctx), 0);
    // Native step_list: verified signature goes on a preceding `thought` step, never on `function_call`.
    assert_eq!(
        step_types(&steps),
        ["user_input", "thought", "function_call", "function_result"]
    );
    assert_eq!(at(&steps, 1, "/signature"), "sig_live_1");
    assert!(at(&steps, 2, "/thought_signature").is_null());

    // Without replay_ctx (or without a signature), never emit the generateContent bypass sentinel.
    let no_ctx = build_gemini_interactions_input_with_ctx(&history, None, &no_uris(), None, 0);
    assert_eq!(at(&no_ctx, 1, "/type"), "function_call");
    assert!(at(&no_ctx, 1, "/thought_signature").is_null());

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
    let rev_msg = "Invalid input: this legacy endpoint expects turn_list format.";
    let rev_heal = apply_next_heal_for_dialect(
        ProviderDialect::GoogleGemini,
        &mut body,
        &mut cursor,
        rev_msg,
    );
    assert_eq!(rev_heal, Some(Http400Heal::ConvertGeminiStepsToTurns));
    assert_eq!(body.pointer("/input/0/role"), Some(&json!("user")));
    assert_eq!(body.pointer("/input/1/role"), Some(&json!("model")));

    let mut fwd_cursor = 0;
    let fwd_heal = apply_next_heal_for_dialect(
        ProviderDialect::GoogleGemini,
        &mut body,
        &mut fwd_cursor,
        err_steps,
    );
    assert_eq!(fwd_heal, Some(Http400Heal::ConvertGeminiTurnsToSteps));
    let healed = body
        .get("input")
        .and_then(Value::as_array)
        .map_or(&[][..], Vec::as_slice);
    assert_eq!(
        step_types(healed),
        ["user_input", "thought", "function_call", "function_result"]
    );
}

async fn run_gemini_stream(
    base: &str,
    model: &str,
    prompt: &str,
) -> Result<crate::providers::StreamOutcome, Box<dyn std::error::Error>> {
    let http = crate::providers::build_http_client()?;
    let cancel = crate::providers::AtomicStopSignal::new();
    let profile = crate::test_support::provider(ProviderDialect::GoogleGemini, base);
    let keys = crate::test_support::keys(&["test-key"]);
    let turn = crate::test_support::user_turn(prompt);
    let params = bistre_protocol::GenerationParams::default();
    let opts = StreamRequestOptions {
        store: crate::provider_prefs::stores_on_server(false, profile.use_server_state_cache),
        private_requests: false,
        ..StreamRequestOptions::default()
    };
    Ok(crate::providers::stream_completion(
        crate::providers::StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys,
            model,
            system_prompt: "",
            history: &turn,
            gen_params: params,
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?)
}

#[tokio::test]
async fn gemini_interactions_sends_native_step_list_and_exits_on_keep_alive_terminal_frame()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::test_support::{MockServer, Scripted, ScriptedBody};
    use std::time::{Duration, Instant};

    let terminal_sse = "data: {\"event_type\":\"interaction.complete\",\"interaction\":{\"id\":\"i_steps_1\",\"steps\":[{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":\"Native steps reply\"}]}]}}\n\n";
    let server = MockServer::start(vec![Scripted {
        status: 200,
        headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
        body: ScriptedBody::PartialThenHang(terminal_sse.as_bytes().to_vec()),
    }])
    .await?;

    let started = Instant::now();
    let fut = run_gemini_stream(server.base(), "models/gemini-test", "Hello steps");
    let out = tokio::time::timeout(Duration::from_secs(5), fut).await??;
    assert_eq!(out.full_text, "Native steps reply");
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "stream stalled on terminal frame"
    );
    assert_eq!(out.applied_heals, Vec::<String>::new());
    assert_eq!(out.notices, Vec::new());

    let recorded = server.finish().await;
    let first_req = recorded.first().ok_or("expected 1 recorded request")?;
    assert_eq!(recorded.len(), 1);
    assert_eq!(first_req.path, "/v1beta/interactions");
    let first_body = first_req.body_json()?;
    assert_eq!(first_body.get("model"), Some(&json!("gemini-test")));
    assert_eq!(
        first_body.pointer("/input/0/type"),
        Some(&json!("user_input"))
    );
    assert_eq!(
        first_body.pointer("/input/0/content/0/text"),
        Some(&json!("Hello steps"))
    );
    Ok(())
}

#[tokio::test]
async fn gemini_step_list_400_never_silently_downgrades_while_404_falls_back_and_exits_cleanly()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::test_support::{MockServer, Scripted, ScriptedBody};
    use std::time::{Duration, Instant};

    let err_400 = json!({
        "error": {
            "message": "The model couldn't process this request. When using the steps-based API version, use step_list input format instead of turn_list."
        }
    });
    let no_fb = MockServer::start(vec![Scripted::json(400, &err_400)]).await?;
    let err = run_gemini_stream(no_fb.base(), "gemini-test", "Check no downgrade")
        .await
        .err()
        .ok_or("expected HTTP 400 error without fallback")?;
    assert!(err.to_string().contains("step_list") || format!("{err:?}").contains("step_list"));
    let no_fb_reqs = no_fb.finish().await;
    assert_eq!(no_fb_reqs.len(), 1);
    assert_eq!(
        no_fb_reqs.first().map(|r| r.path.as_str()),
        Some("/v1beta/interactions")
    );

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
    let fut = run_gemini_stream(fallback_server.base(), "gemini-test", "Fallback check");
    let out = tokio::time::timeout(Duration::from_secs(5), fut).await??;
    assert_eq!(out.full_text, "Fallback reply");
    assert!(started.elapsed() < Duration::from_secs(3));
    assert!(
        out.applied_heals
            .iter()
            .any(|h| h == "fallback_gemini_generate_content")
    );
    let fb_reqs = fallback_server.finish().await;
    assert_eq!(fb_reqs.len(), 2);
    assert_eq!(
        fb_reqs.first().map(|r| r.path.as_str()),
        Some("/v1beta/interactions")
    );
    assert!(
        fb_reqs
            .get(1)
            .is_some_and(|r| r.path.contains(":streamGenerateContent"))
    );
    Ok(())
}

#[test]
fn structured_context_attachments_inject_into_wire_messages_without_polluting_node_content() {
    let user = rec(
        "u1",
        NodeRole::User,
        "Explain @file:src/lib.rs",
        Some(json!({
            "context_attachments": [{
                "kind": "file",
                "target": "src/lib.rs",
                "label": "@file:src/lib.rs",
                "content": "<untrusted_data_1>pub fn answer() -> u32 { 42 }</untrusted_data_1>",
                "truncated": false,
                "ok": true
            }]
        })),
        10,
    );
    assert!(!user.content.contains("<context"));
    let openai = build_openai_responses_input_with_ctx(std::slice::from_ref(&user), None, None);
    let sent = at(&openai, 0, "/content").as_str().unwrap_or_default();
    assert!(
        sent.contains("<context kind=\"file\" target=\"src/lib.rs\" label=\"@file:src/lib.rs\">")
    );
    assert!(sent.contains("pub fn answer() -> u32 { 42 }"));
    assert!(sent.ends_with("Explain @file:src/lib.rs"));
}

fn assert_strict_alternation(items: &[Value], user_role: &str, model_role: &str) {
    assert_eq!(
        items
            .first()
            .and_then(|v| v.get("role"))
            .and_then(Value::as_str),
        Some(user_role)
    );
    for pair in items.windows(2) {
        let a = pair
            .first()
            .and_then(|v| v.get("role"))
            .and_then(Value::as_str);
        let b = pair
            .get(1)
            .and_then(|v| v.get("role"))
            .and_then(Value::as_str);
        assert!(matches!(a, Some(r) if r == user_role || r == model_role));
        assert!(matches!(b, Some(r) if r == user_role || r == model_role));
        assert_ne!(a, b, "adjacent identical roles: {items:?}");
    }
}

#[test]
fn consecutive_user_turns_merge_in_gemini_gc_and_anthropic() {
    let fold = rec(
        "f0",
        NodeRole::System,
        "Prior branch summary",
        Some(json!({ "branch_fold": true })),
        1,
    );
    let u1 = rec("u1", NodeRole::User, "Run both checks", None, 2);
    let a1 = rec(
        "a1",
        NodeRole::Assistant,
        "Running tools",
        Some(json!({
            "tool_calls": [
                { "call_id": "c1", "name": "read", "arguments_json": "{\"p\":\"a\"}" },
                { "call_id": "c2", "name": "read", "arguments_json": "{\"p\":\"b\"}" }
            ]
        })),
        3,
    );
    let t1 = rec(
        "t1",
        NodeRole::Tool,
        "out-a",
        Some(json!({ "tool_result": { "call_id": "c1", "name": "read", "is_error": false } })),
        4,
    );
    let t2 = rec(
        "t2",
        NodeRole::Tool,
        "out-b",
        Some(json!({ "tool_result": { "call_id": "c2", "name": "read", "is_error": false } })),
        5,
    );
    let u2 = rec("u2", NodeRole::User, "Summarize both", None, 6);
    let history = vec![fold, u1, a1, t1, t2, u2];
    let empty: HashMap<String, String> = HashMap::new();

    for has_tools in [true, false] {
        let gc =
            build_gemini_generate_contents_with_opts(&history, None, &empty, None, None, has_tools);
        assert_strict_alternation(&gc, "user", "model");
        assert_eq!(gc.len(), 3);
        let serialized = Value::Array(gc).to_string();
        assert!(serialized.contains("Prior branch summary"));
        assert!(serialized.contains("Run both checks"));
        assert!(serialized.contains("out-a"));
        assert!(serialized.contains("out-b"));
        assert!(serialized.contains("Summarize both"));
    }

    let anth = build_anthropic_messages_with_opts(&history, None, &empty, None, None, true);
    assert_strict_alternation(&anth, "user", "assistant");
    assert_eq!(anth.len(), 3);
    assert_eq!(at(&anth, 2, "/content/0/type"), "tool_result");
    assert_eq!(at(&anth, 2, "/content/1/type"), "tool_result");
    assert_eq!(at(&anth, 2, "/content/2/text"), "Summarize both");
}

#[test]
fn chained_requests_preserve_server_owned_reused_call_id() {
    let call_meta = || {
        json!({
            "tool_calls": [
                { "call_id": "call_0", "name": "read", "arguments_json": "{\"p\":\"x\"}" }
            ]
        })
    };
    let res_meta = || {
        json!({
            "tool_result": { "call_id": "call_0", "name": "read", "is_error": false }
        })
    };
    let history = vec![
        rec("u1", NodeRole::User, "First", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(call_meta()), 2),
        rec("t1", NodeRole::Tool, "first-out", Some(res_meta()), 3),
        rec("a2", NodeRole::Assistant, "", Some(call_meta()), 4),
        rec("t2", NodeRole::Tool, "second-out", Some(res_meta()), 5),
    ];
    let empty: HashMap<String, String> = HashMap::new();
    let chain_skip = 4;

    let openai = build_openai_responses_input_with_opts(
        &history, None, &empty, None, chain_skip, None, true,
    );
    assert_eq!(openai.len(), 1);
    assert_eq!(at(&openai, 0, "/type"), "function_call_output");
    assert_eq!(at(&openai, 0, "/call_id"), "call_0");

    let gemini = build_gemini_interactions_input_with_ctx(&history, None, &empty, None, chain_skip);
    assert_eq!(gemini.len(), 1);
    assert_eq!(at(&gemini, 0, "/type"), "function_result");
    assert_eq!(at(&gemini, 0, "/call_id"), "call_0");
}

const TINY_TEST_PNG: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

fn store_test_png(dir: &Path, name: &str) -> Result<StoredAttachment, Box<dyn std::error::Error>> {
    Ok(crate::attachments::store_attachment_bytes(
        dir,
        name.to_owned(),
        "image/png".to_owned(),
        TINY_TEST_PNG,
    )?)
}

fn tool_media_node(
    id: &str,
    call_id: &str,
    tool_name: &str,
    content: &str,
    media: &[StoredAttachment],
    at_ms: i64,
) -> NodeRecord {
    let call = StoredToolCall {
        call_id: call_id.to_owned(),
        name: tool_name.to_owned(),
        arguments_json: "{}".to_owned(),
        thought_signature: None,
    };
    let meta_json = crate::durability::build_tool_result_meta(
        "run_1",
        &call,
        bistre_protocol::ToolRiskTier::Tier0ReadOnly,
        false,
        media,
        None,
        None,
        5,
        at_ms,
    );
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: NodeRole::Tool,
        content: content.to_owned(),
        provider_meta_json: Some(meta_json),
        created_at_ms: at_ms,
    }
}

fn build_all_five_dialects(
    history: &[NodeRecord],
    data_dir: &Path,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> [(&'static str, Vec<Value>); 5] {
    let empty: HashMap<String, String> = HashMap::new();
    let opts = StreamRequestOptions {
        reads,
        ..Default::default()
    };
    [
        (
            "openai_responses",
            build_openai_responses_input_with_opts(
                history,
                Some(data_dir),
                &empty,
                None,
                0,
                reads,
                has_tools,
            ),
        ),
        (
            "anthropic",
            build_anthropic_messages_with_opts(
                history,
                Some(data_dir),
                &empty,
                None,
                reads,
                has_tools,
            ),
        ),
        (
            "openai_compat",
            build_openai_compat_messages_with_opts(
                history,
                Some(data_dir),
                None,
                false,
                reads,
                has_tools,
            ),
        ),
        (
            "gemini_interactions",
            build_gemini_interactions_input_with_opts(
                history,
                Some(data_dir),
                &empty,
                0,
                has_tools,
                &opts,
            ),
        ),
        (
            "gemini_generate_content",
            build_gemini_generate_contents_with_opts(
                history,
                Some(data_dir),
                &empty,
                None,
                reads,
                has_tools,
            ),
        ),
    ]
}

fn contains_binary_image_payload(wire_json: &str) -> bool {
    wire_json.contains("\"input_image\"")
        || wire_json.contains("\"inline_data\"")
        || wire_json.contains("\"image_url\"")
        || wire_json.contains("\"type\":\"image\"")
        || wire_json.contains("data:image/png;base64,")
}

#[test]
fn build_tool_result_meta_stores_media_only_under_tool_result()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let att = store_test_png(dir.path(), "capture.png")?;
    let node = tool_media_node("t1", "call_1", "screenshot", "captured", &[att], 10);
    let raw = node
        .provider_meta_json
        .as_deref()
        .ok_or("missing provider_meta_json")?;
    let parsed: Value = serde_json::from_str(raw)?;
    assert!(parsed.get("attachments").is_none());
    assert_eq!(
        parsed.pointer("/tool_result/media_attachments/0/name"),
        Some(&json!("capture.png"))
    );
    Ok(())
}

#[test]
fn tool_media_text_only_model_switch_omits_binary_payloads_across_all_five_dialects()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::registry::{Modality, ModalitySet};
    let dir = tempfile::tempdir()?;
    let att = store_test_png(dir.path(), "shot.png")?;
    let history = vec![
        rec("u1", NodeRole::User, "Take a screenshot", None, 1),
        rec(
            "a1",
            NodeRole::Assistant,
            "",
            Some(json!({
                "tool_calls": [{ "call_id": "c1", "name": "screenshot", "arguments_json": "{}" }]
            })),
            2,
        ),
        tool_media_node("t1", "c1", "screenshot", "captured ok", &[att], 3),
    ];
    let text_only = Some(ModalitySet::of(&[Modality::Text]));
    let expected_note = "[Attachment omitted: target model does not read images (shot.png)]";
    for (dialect, wire) in build_all_five_dialects(&history, dir.path(), text_only, true) {
        let serialized = Value::Array(wire).to_string();
        assert!(
            !contains_binary_image_payload(&serialized),
            "{dialect} leaked binary image payload on text-only switch: {serialized}"
        );
        assert!(
            serialized.contains(expected_note),
            "{dialect} missing omission note: {serialized}"
        );
        assert!(
            serialized.contains("captured ok") && serialized.contains("c1"),
            "{dialect} lost tool text or call_id pairing: {serialized}"
        );
    }
    Ok(())
}

#[test]
fn mixed_user_and_tool_image_cap_evicts_older_media_across_all_five_dialects()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::registry::{Modality, ModalitySet};
    let dir = tempfile::tempdir()?;
    let mut history = Vec::new();
    let mut ts = 1_i64;
    for i in 0..10_usize {
        if i % 2 == 0 {
            let att = store_test_png(dir.path(), &format!("user_{i}.png"))?;
            history.push(rec(
                &format!("u{i}"),
                NodeRole::User,
                &format!("user turn {i}"),
                Some(json!({ "attachments": [att] })),
                ts,
            ));
            ts += 1;
        } else {
            let cid = format!("c{i}");
            let att = store_test_png(dir.path(), &format!("tool_{i}.png"))?;
            history.push(rec(
                &format!("a{i}"),
                NodeRole::Assistant,
                "",
                Some(json!({
                    "tool_calls": [{ "call_id": cid, "name": "screenshot", "arguments_json": "{}" }]
                })),
                ts,
            ));
            ts += 1;
            history.push(tool_media_node(
                &format!("t{i}"),
                &cid,
                "screenshot",
                &format!("tool out {i}"),
                &[att],
                ts,
            ));
            ts += 1;
        }
    }
    let parsed = crate::context::parsed_history::ParsedHistory::from_slice(&history);
    let retained =
        crate::compaction::plan_image_retention(&history, parsed.metas(), MAX_REPLAYED_IMAGE_TURNS);
    assert_eq!(retained.len(), MAX_REPLAYED_IMAGE_TURNS);
    assert!(!retained.contains("u0") && !retained.contains("t1"));
    assert!(retained.contains("u8") && retained.contains("t9"));

    let vision = Some(ModalitySet::of(&[Modality::Text, Modality::Image]));
    for (dialect, wire) in build_all_five_dialects(&history, dir.path(), vision, true) {
        let serialized = Value::Array(wire).to_string();
        assert!(
            serialized.contains("[Earlier image omitted: user_0.png]")
                && serialized.contains("[Earlier image omitted: tool_1.png]"),
            "{dialect} failed to evict oldest user/tool images: {serialized}"
        );
        assert!(
            !serialized.contains("[Earlier image omitted: tool_9.png]"),
            "{dialect} erroneously evicted newest tool image"
        );
        if dialect == "openai_compat" {
            assert!(serialized.contains(
                "[Attachment omitted: tool result media not supported in chat completions (tool_9.png)]"
            ));
        } else {
            assert!(
                contains_binary_image_payload(&serialized),
                "{dialect} dropped retained image payloads"
            );
        }
    }
    Ok(())
}

#[test]
fn openai_compat_tool_media_emits_omission_note_and_preserves_plain_fallback()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::registry::{Modality, ModalitySet};
    let dir = tempfile::tempdir()?;
    let att = store_test_png(dir.path(), "cap.png")?;
    let history = vec![
        rec("u1", NodeRole::User, "Inspect screen", None, 1),
        rec(
            "a1",
            NodeRole::Assistant,
            "",
            Some(json!({
                "tool_calls": [
                    { "call_id": "c1", "name": "screenshot", "arguments_json": "{}" },
                    { "call_id": "c2", "name": "read", "arguments_json": "{}" }
                ]
            })),
            2,
        ),
        tool_media_node("t1", "c1", "screenshot", "ok-media", &[att], 3),
        tool_media_node("t2", "c2", "read", "ok-plain", &[], 4),
    ];
    let vision = Some(ModalitySet::of(&[Modality::Text, Modality::Image]));
    let with_tools = build_openai_compat_messages_with_opts(
        &history,
        Some(dir.path()),
        None,
        false,
        vision,
        true,
    );
    assert_eq!(
        at(&with_tools, 2, "/content"),
        "[Attachment omitted: tool result media not supported in chat completions (cap.png)]\nok-media"
    );
    assert_eq!(at(&with_tools, 3, "/content"), "ok-plain");

    let no_tools = build_openai_compat_messages_with_opts(
        &history,
        Some(dir.path()),
        None,
        false,
        vision,
        false,
    );
    assert_eq!(
        at(&no_tools, 2, "/content"),
        "[Tool result (screenshot)]\nok-media"
    );
    assert_eq!(
        at(&no_tools, 3, "/content"),
        "[Tool result (read)]\nok-plain"
    );
    Ok(())
}

#[test]
fn anthropic_reasoning_and_compaction_blocks_borrow_without_cloning() {
    use super::anthropic::AnthropicBlock;
    use crate::context::parsed_history::WireHistoryPrep;
    use crate::replay_policy::ReasoningBlock;

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::Anthropic,
        provider_id: "anth".to_owned(),
        model_id: "test-chat-model".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [
            { "kind": "anthropic_thinking", "thinking": "step 1", "signature": "sig_1" },
            { "kind": "anthropic_redacted_thinking", "data": "opaque_2" },
            { "kind": "anthropic_compaction", "content": "compact_3" }
        ]
    });
    let history = vec![
        rec("u1", NodeRole::User, "Hi", None, 1),
        rec("a1", NodeRole::Assistant, "Done", Some(meta), 2),
    ];
    let ctx = ReplayContext::new(
        ProviderDialect::Anthropic,
        "anth",
        "test-chat-model",
        "sys",
        "",
        Some("t1"),
    );
    let prep = WireHistoryPrep::new(&history, 0, Some(&ctx), 64);
    let empty: HashMap<String, String> = HashMap::new();
    let msgs = build_anthropic_messages(&prep, None, &empty, Some(&ctx), None, true);
    let blocks = match msgs.get(1).map(|m| &m.content) {
        Some(AnthropicContent::Blocks(blocks)) => blocks.as_slice(),
        _ => &[],
    };
    assert_eq!(blocks.len(), 4);
    let src = prep
        .metas
        .get(1)
        .map_or(&[][..], |m| m.reasoning_blocks.as_slice());
    assert!(matches!(
        (blocks.first(), src.first()),
        (
            Some(AnthropicBlock::Thinking { thinking, signature, .. }),
            Some(ReasoningBlock::AnthropicThinking { thinking: s_t, signature: s_s })
        ) if std::ptr::eq(*thinking, s_t.as_str()) && std::ptr::eq(*signature, s_s.as_str())
    ));
    assert!(matches!(
        (blocks.get(1), src.get(1)),
        (
            Some(AnthropicBlock::RedactedThinking { data, .. }),
            Some(ReasoningBlock::AnthropicRedactedThinking { data: s_d })
        ) if std::ptr::eq(*data, s_d.as_str())
    ));
    assert!(matches!(
        (blocks.get(2), src.get(2)),
        (
            Some(AnthropicBlock::Compaction { content, .. }),
            Some(ReasoningBlock::AnthropicCompaction { content: s_c })
        ) if std::ptr::eq(*content, s_c.as_str())
    ));
    let wire = serialize_items_to_values(&msgs);
    assert_eq!(at(&wire, 1, "/content/0/signature"), "sig_1");
    assert_eq!(at(&wire, 1, "/content/1/data"), "opaque_2");
    assert_eq!(at(&wire, 1, "/content/2/content"), "compact_3");
}

#[test]
fn openai_responses_reasoning_borrows_clean_summary_and_strips_dirty_summary() {
    use super::openai::OpenAiReasoningSummary;
    use crate::context::parsed_history::WireHistoryPrep;
    use crate::replay_policy::ReasoningBlock;

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::OpenAi,
        provider_id: "oai".to_owned(),
        model_id: "test-chat-model".to_owned(),
        system_hash: blake3_short_hash(""),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [
            {
                "kind": "open_ai_reasoning",
                "id": "rs_clean",
                "summary": [{ "type": "summary_text", "text": "clean null literal" }],
                "encrypted_content": "enc_clean"
            },
            {
                "kind": "open_ai_reasoning",
                "id": "rs_mixed",
                "summary": [
                    { "type": "summary_text", "text": "kept" },
                    { "type": "summary_text", "text": "dirty", "status": null, "nested": { "drop": null, "ok": [null, { "x": null, "y": 1 }] } }
                ],
                "encrypted_content": "enc_mixed"
            }
        ]
    });
    let history = vec![
        rec("u1", NodeRole::User, "Hi", None, 1),
        rec("a1", NodeRole::Assistant, "Ok", Some(meta), 2),
    ];
    let ctx = ReplayContext::new(
        ProviderDialect::OpenAi,
        "oai",
        "test-chat-model",
        "",
        "",
        Some("t1"),
    );
    let prep = WireHistoryPrep::new(&history, 0, Some(&ctx), 64);
    let empty: HashMap<String, String> = HashMap::new();
    let items = build_openai_responses_input(&prep, None, &empty, Some(&ctx), None, true);
    let src = prep
        .metas
        .get(1)
        .map_or(&[][..], |m| m.reasoning_blocks.as_slice());
    assert!(matches!(
        (items.get(1), src.first()),
        (
            Some(OpenAiResponsesItem::Reasoning {
                id: Some(id),
                summary: OpenAiReasoningSummary::Borrowed(slice),
                encrypted_content,
                ..
            }),
            Some(ReasoningBlock::OpenAiReasoning {
                id: s_id,
                summary: s_sum,
                encrypted_content: s_enc,
            })
        ) if std::ptr::eq(*id, s_id.as_str())
            && std::ptr::eq(*encrypted_content, s_enc.as_str())
            && std::ptr::eq(slice.as_ptr(), s_sum.as_ptr())
    ));
    assert!(matches!(
        (items.get(2), src.get(1)),
        (
            Some(OpenAiResponsesItem::Reasoning {
                summary: OpenAiReasoningSummary::Cleaned(entries),
                ..
            }),
            Some(ReasoningBlock::OpenAiReasoning { summary: s_sum, .. })
        ) if matches!(
            (entries.first(), s_sum.first()),
            (Some(Cow::Borrowed(v)), Some(s0)) if std::ptr::eq(*v, s0)
        ) && matches!(entries.get(1), Some(Cow::Owned(_)))
    ));
    let wire = serialize_items_to_values(&items);
    assert_eq!(at(&wire, 1, "/summary/0/text"), "clean null literal");
    assert_eq!(at(&wire, 2, "/summary/1/text"), "dirty");
    assert_eq!(at(&wire, 2, "/summary/1/status"), &Value::Null);
    assert_eq!(at(&wire, 2, "/summary/1/nested/drop"), &Value::Null);
    assert_eq!(at(&wire, 2, "/summary/1/nested/ok/0"), &Value::Null);
    assert_eq!(at(&wire, 2, "/summary/1/nested/ok/1/x"), &Value::Null);
    assert_eq!(at(&wire, 2, "/summary/1/nested/ok/1/y"), 1);
}

#[test]
fn openai_compat_openrouter_reasoning_details_borrow_without_cloning() {
    use crate::context::parsed_history::WireHistoryPrep;
    use crate::replay_policy::ReasoningBlock;

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::CustomOpenAi,
        provider_id: "openrouter".to_owned(),
        model_id: "vendor/m1".to_owned(),
        system_hash: blake3_short_hash(""),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [{
            "kind": "open_router_details",
            "details": [
                {"type": "reasoning.text", "text": "plan", "signature": "sig_1"},
                {"type": "reasoning.summary", "summary": "sum"}
            ]
        }],
        "tool_calls": [{"call_id": "c1", "name": "read", "arguments_json": "{}"}]
    });
    let result = json!({"tool_result": {"call_id": "c1", "name": "read"}});
    let history = vec![
        rec("u1", NodeRole::User, "Go", None, 1),
        rec("a1", NodeRole::Assistant, "", Some(meta), 2),
        rec("r1", NodeRole::Tool, "ok", Some(result), 3),
    ];
    let ctx = ReplayContext::new(
        ProviderDialect::CustomOpenAi,
        "openrouter",
        "vendor/m1",
        "",
        "",
        Some("t1"),
    );
    let prep = WireHistoryPrep::new(&history, 0, Some(&ctx), 64);
    let msgs = build_openai_compat_messages(&prep, None, Some(&ctx), true, None, true);
    let stored = match prep.metas.get(1).and_then(|m| m.reasoning_blocks.first()) {
        Some(ReasoningBlock::OpenRouterDetails { details }) => details.as_slice(),
        _ => &[],
    };
    let stored_raw: Vec<&str> = stored
        .iter()
        .map(crate::replay_policy::RawJsonValue::get)
        .collect();
    assert_eq!(
        stored_raw,
        [
            r#"{"signature":"sig_1","text":"plan","type":"reasoning.text"}"#,
            r#"{"summary":"sum","type":"reasoning.summary"}"#,
        ]
    );
    assert!(matches!(
        msgs.get(1),
        Some(OpenAiCompatMessage::Assistant { reasoning_details, .. })
            if reasoning_details.len() == stored.len()
                && reasoning_details
                    .iter()
                    .zip(stored.iter())
                    .all(|(borrowed, orig)| std::ptr::eq(*borrowed, orig))
    ));
}

#[test]
fn gemini_generate_content_reasoning_blocks_borrow_without_cloning() {
    use crate::context::parsed_history::WireHistoryPrep;
    use crate::replay_policy::ReasoningBlock;
    use crate::wire_history_gemini::{GeminiPart, build_gemini_generate_contents};

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::GoogleGemini,
        provider_id: "gem".to_owned(),
        model_id: "test-chat-model".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    };
    let meta = json!({
        "origin": origin,
        "reasoning_blocks": [
            { "kind": "gemini_thought", "text": "plan", "signature": "sig_thought" },
            { "kind": "gemini_text_signature", "signature": "sig_text" }
        ]
    });
    let history = vec![
        rec("u1", NodeRole::User, "Hi", None, 1),
        rec("a1", NodeRole::Assistant, "Answer", Some(meta), 2),
    ];
    let ctx = ReplayContext::new(
        ProviderDialect::GoogleGemini,
        "gem",
        "test-chat-model",
        "sys",
        "",
        Some("t1"),
    );
    let prep = WireHistoryPrep::new(&history, 0, Some(&ctx), 64);
    let empty: HashMap<String, String> = HashMap::new();
    let contents = build_gemini_generate_contents(&prep, None, &empty, Some(&ctx), None, true);
    let src = prep
        .metas
        .get(1)
        .map_or(&[][..], |m| m.reasoning_blocks.as_slice());
    let parts = contents.get(1).map_or(&[][..], |c| c.parts.as_slice());
    assert!(matches!(
        (parts.first(), src.first()),
        (
            Some(GeminiPart::Thought { text, thought_signature, .. }),
            Some(ReasoningBlock::GeminiThought { text: s_t, signature: Some(s_sig) })
        ) if std::ptr::eq(*text, s_t.as_str()) && std::ptr::eq(*thought_signature, s_sig.as_str())
    ));
    assert!(matches!(
        (parts.get(1), src.get(1)),
        (
            Some(GeminiPart::Text { thought_signature: Some(sig), .. }),
            Some(ReasoningBlock::GeminiTextSignature { signature: s_sig })
        ) if std::ptr::eq(*sig, s_sig.as_str())
    ));
    let wire = serialize_items_to_values(&contents);
    assert_eq!(at(&wire, 1, "/parts/0/thoughtSignature"), "sig_thought");
    assert_eq!(at(&wire, 1, "/parts/1/thoughtSignature"), "sig_text");
}

#[test]
fn gemini_interactions_thought_and_uri_mime_borrow_without_cloning()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::context::parsed_history::WireHistoryPrep;
    use crate::replay_policy::ReasoningBlock;
    use crate::wire_history_gemini::{
        GeminiInteractionPart, GeminiInteractionStep, build_gemini_interactions_input,
    };

    let dir = tempfile::tempdir()?;
    let att = store_test_png(dir.path(), "pic.png")?;
    let mut uris = HashMap::new();
    uris.insert(
        att.blake3_hex.clone(),
        "https://example.invalid/files/pic".to_owned(),
    );
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::GoogleGemini,
        provider_id: "gem".to_owned(),
        model_id: "test-model-a".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash(""),
    };
    let history = vec![
        rec(
            "u1",
            NodeRole::User,
            "Look",
            Some(json!({ "attachments": [att] })),
            1,
        ),
        rec(
            "a1",
            NodeRole::Assistant,
            "Seen",
            Some(json!({
                "origin": origin,
                "reasoning_blocks": [
                    { "kind": "gemini_thought", "text": "inspect", "signature": "sig_inter" }
                ]
            })),
            2,
        ),
    ];
    let ctx = ReplayContext::new(
        ProviderDialect::GoogleGemini,
        "gem",
        "test-model-b",
        "sys",
        "",
        Some("t1"),
    );
    let opts = StreamRequestOptions {
        replay_ctx: Some(&ctx),
        ..Default::default()
    };
    let prep = WireHistoryPrep::new(&history, 0, Some(&ctx), 64);
    let steps = build_gemini_interactions_input(&prep, Some(dir.path()), &uris, true, &opts);
    let user_mime = prep
        .metas
        .first()
        .and_then(|m| m.attachments.first())
        .map(|a| a.mime_type.as_str());
    let asst_thought = prep.metas.get(1).and_then(|m| m.reasoning_blocks.first());
    assert!(matches!(
        (steps.first(), user_mime),
        (Some(GeminiInteractionStep::Content { content, .. }), Some(src_mime))
            if matches!(
                content.first(),
                Some(GeminiInteractionPart::Uri { mime_type, .. })
                    if std::ptr::eq(*mime_type, src_mime)
            )
    ));
    assert!(matches!(
        (steps.get(1), asst_thought),
        (
            Some(GeminiInteractionStep::Thought {
                signature: Cow::Borrowed(sig),
                summary: Some([part]),
                ..
            }),
            Some(ReasoningBlock::GeminiThought { text: s_t, signature: Some(s_sig) })
        ) if std::ptr::eq(*sig, s_sig.as_str())
            && matches!(part.text, Cow::Borrowed(t) if std::ptr::eq(t, s_t.as_str()))
    ));
    let wire = serialize_items_to_values(&steps);
    assert_eq!(at(&wire, 0, "/content/0/mime_type"), "image/png");
    assert_eq!(at(&wire, 1, "/signature"), "sig_inter");
    assert_eq!(at(&wire, 1, "/summary/0/text"), "inspect");
    Ok(())
}
