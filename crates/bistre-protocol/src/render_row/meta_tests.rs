use std::time::Instant;

use serde_json::{Value, json};

use crate::{NodeRecord, NodeRole, UI_HIDDEN_META_KEYS, project_node_meta_single_pass};

use super::meta::{
    ParsedNodeMeta, ParsedToolCall, SingleUsage, ask_user_of, parse_node_meta, plan_approval_of,
    tool_call_summary,
};

fn node_with_meta(id: &str, role: NodeRole, raw: Option<&str>) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role,
        content: String::new(),
        provider_meta_json: raw.map(str::to_owned),
        created_at_ms: 1_000,
    }
}

fn reference_dom_parse(node: &NodeRecord) -> ParsedNodeMeta {
    let mut out = ParsedNodeMeta {
        risk_tier: "tier0_read_only".to_owned(),
        ..ParsedNodeMeta::default()
    };
    let projected = project_node_meta_single_pass(node.provider_meta_json.as_deref());
    out.interrupted = projected.interrupted;
    out.truncated = projected.truncated;
    out.attachments = projected.attachments;
    out.context_chips = projected.context_chips;
    out.slim_meta_json = projected.slim_meta_json;
    let Some(raw) = node.provider_meta_json.as_deref().filter(|s| !s.is_empty()) else {
        return out;
    };
    let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) else {
        return out;
    };
    if let Some(calls) = obj.get("tool_calls").and_then(Value::as_array) {
        for item in calls {
            let Some(m) = item.as_object() else { continue };
            let Some(id) = m
                .get("call_id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let Some(name) = m
                .get("name")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let arguments_json = m
                .get("arguments_json")
                .and_then(Value::as_str)
                .map_or_default(str::to_owned);
            let _dom_args = serde_json::from_str::<Value>(&arguments_json);
            out.calls.push(ParsedToolCall {
                id: id.to_owned(),
                name: name.to_owned(),
                arguments_json,
            });
        }
    }
    if let Some(res) = obj.get("tool_result").and_then(Value::as_object) {
        out.result_call_id = res
            .get("call_id")
            .and_then(Value::as_str)
            .map_or_default(str::to_owned);
        out.result_name = res
            .get("name")
            .and_then(Value::as_str)
            .map_or_default(str::to_owned);
        out.is_error = res.get("is_error").and_then(Value::as_bool) == Some(true);
    }
    if let Some(tier) = obj
        .get("risk_tier")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        out.risk_tier = tier.to_owned();
    }
    out.diff_text = obj
        .get("diff_text")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    out.checkpoint_id = obj
        .get("checkpoint_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    out.duration_ms = obj.get("duration_ms").and_then(Value::as_u64).unwrap_or(0);
    out.thinking_text = obj
        .get("thinking_text")
        .and_then(Value::as_str)
        .or_else(|| obj.get("reasoning_text").and_then(Value::as_str))
        .map_or_default(str::to_owned);
    out.thinking_duration_ms = obj
        .get("thinking_duration_ms")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let direct_sig = obj
        .get("thought_signature")
        .and_then(Value::as_str)
        .is_some_and(|s| !s.is_empty())
        || obj
            .get("reasoning_signature")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty());
    let block_sig = obj
        .get("reasoning_blocks")
        .and_then(Value::as_array)
        .is_some_and(|arr| {
            arr.iter().any(|b| {
                b.as_object()
                    .and_then(|m| m.get("signature").and_then(Value::as_str))
                    .is_some_and(|s| !s.is_empty())
            })
        });
    out.has_signature = direct_sig || block_sig;
    let src = obj.get("usage").and_then(Value::as_object).unwrap_or(&obj);
    let input_tokens = src.get("input_tokens").and_then(Value::as_u64).unwrap_or(0);
    let output_tokens = src
        .get("output_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_input_tokens = src
        .get("cached_input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_creation_input_tokens = src
        .get("cache_creation_input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let reasoning_tokens = src
        .get("reasoning_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cost_micros = src
        .get("estimated_cost_micros")
        .or_else(|| src.get("cost_micros"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if input_tokens > 0 || output_tokens > 0 || cost_micros > 0 || obj.get("usage").is_some() {
        let pick_u64 = |key: &str| {
            src.get(key)
                .and_then(Value::as_u64)
                .filter(|&v| v > 0)
                .or_else(|| obj.get(key).and_then(Value::as_u64))
                .unwrap_or(0)
        };
        out.usage = Some(SingleUsage {
            input_tokens,
            output_tokens,
            cached_input_tokens,
            cache_creation_input_tokens,
            reasoning_tokens,
            cost_micros,
            cost_known: src
                .get("cost_known")
                .and_then(Value::as_bool)
                .unwrap_or(cost_micros > 0),
            usage_estimated: src
                .get("usage_estimated")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            elapsed_ms: pick_u64("elapsed_ms"),
            decode_ms: pick_u64("decode_ms"),
            decode_tokens: pick_u64("decode_tokens"),
            decode_tokens_net: src
                .get("decode_tokens_net")
                .and_then(Value::as_bool)
                .or_else(|| obj.get("decode_tokens_net").and_then(Value::as_bool))
                .unwrap_or(false),
            output_chunks: pick_u64("output_chunks"),
            first_token_ms: pick_u64("first_token_ms"),
            first_visible_ms: pick_u64("first_visible_ms"),
        });
    }
    out.goal_check = obj.get("goal_check").and_then(Value::as_bool) == Some(true);
    out.bg_task_wakeup = obj.get("bg_task_wakeup").and_then(Value::as_bool) == Some(true);
    out.compacted_count = obj
        .get("compacted_count")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    out.model_id = obj
        .get("model_id")
        .and_then(Value::as_str)
        .or_else(|| obj.get("model").and_then(Value::as_str))
        .map_or_default(str::to_owned);
    out
}

#[test]
fn handles_none_empty_malformed_non_object_inputs() {
    let cases = [
        None,
        Some(""),
        Some("{}"),
        Some("{broken"),
        Some(r#"{"model_id":"a"} trailing"#),
        Some("[1,2,3]"),
        Some("42"),
        Some("null"),
        Some(r#""plain""#),
    ];
    for raw in cases {
        let node = node_with_meta("n1", NodeRole::Assistant, raw);
        let got = parse_node_meta(&node);
        let expected = reference_dom_parse(&node);
        assert_eq!(got, expected, "mismatch for raw={raw:?}");
    }
    let none_meta = parse_node_meta(&node_with_meta("n0", NodeRole::User, None));
    assert_eq!(none_meta.risk_tier, "tier0_read_only");
    assert!(none_meta.slim_meta_json.is_none());
}

#[test]
fn strips_hidden_keys_extracts_attachments_context_chips() {
    let raw = json!({
        "model_id": "test-chat-model",
        "interrupted": true,
        "truncated": true,
        "goal_check": true,
        "bg_task_wakeup": true,
        "compacted_count": 7,
        "risk_tier": "tier2_exec",
        "diff_text": "@@ -1 +1 @@",
        "checkpoint_id": "cp-9",
        "duration_ms": 250,
        "reasoning_blocks": [{"kind": "thinking", "signature": "sig-block"}],
        "server_state": {"chain": "opaque"},
        "grounding": {"sources": [1, 2, 3]},
        "origin": {"dialect": "test"},
        "attachments": [{
            "id": "att-1",
            "name": "doc.txt",
            "mime_type": "text/plain",
            "size_bytes": 12,
            "blake3_hex": "deadbeef",
            "blob_rel_path": "att/doc.txt"
        }],
        "context_attachments": [{
            "kind": "file",
            "target": "src/lib.rs",
            "label": "@file:src/lib.rs",
            "content": "pub fn x() {}",
            "truncated": false,
            "ok": true
        }]
    })
    .to_string();
    let node = node_with_meta("n1", NodeRole::Assistant, Some(&raw));
    let meta = parse_node_meta(&node);
    assert_eq!(meta, reference_dom_parse(&node));
    assert!(meta.has_signature);
    assert_eq!(meta.attachments.len(), 1);
    assert_eq!(meta.context_chips.len(), 1);
    let slim = meta.slim_meta_json.as_deref().unwrap_or("");
    for hidden in UI_HIDDEN_META_KEYS {
        assert!(!slim.contains(hidden), "hidden key leaked: {hidden}");
    }
    assert!(!slim.contains("context_attachments"));
}

#[test]
fn preserves_model_thinking_precedence_regardless_of_key_order() {
    let cases = [
        r#"{"model":"fallback","model_id":"primary","reasoning_text":"r","thinking_text":"t"}"#,
        r#"{"model_id":"primary","model":"fallback","thinking_text":"t","reasoning_text":"r"}"#,
        r#"{"model_id":"","model":"fallback","thinking_text":"","reasoning_text":"r"}"#,
        r#"{"model_id":123,"model":"fallback","thinking_text":null,"reasoning_text":"r"}"#,
        r#"{"model":"only-fallback","reasoning_text":"only-r"}"#,
    ];
    for raw in cases {
        let node = node_with_meta("n1", NodeRole::Assistant, Some(raw));
        assert_eq!(parse_node_meta(&node), reference_dom_parse(&node));
    }
    let empty_wins = parse_node_meta(&node_with_meta(
        "n2",
        NodeRole::Assistant,
        Some(r#"{"model_id":"","model":"fallback","thinking_text":"","reasoning_text":"r"}"#),
    ));
    assert_eq!(empty_wins.model_id, "");
    assert_eq!(empty_wins.thinking_text, "");
}

#[test]
fn detects_signatures_across_direct_reasoning_block_forms() {
    let cases = [
        (r#"{"thought_signature":"sig"}"#, true),
        (r#"{"reasoning_signature":"sig"}"#, true),
        (
            r#"{"thought_signature":"","reasoning_signature":""}"#,
            false,
        ),
        (
            r#"{"reasoning_blocks":[{"signature":""},{"signature":"ok"}]}"#,
            true,
        ),
        (
            r#"{"reasoning_blocks":[null,42,{"signature":123},{"signature":""}]}"#,
            false,
        ),
        (r#"{"reasoning_blocks":"not-an-array"}"#, false),
    ];
    for (raw, expected_sig) in cases {
        let node = node_with_meta("n1", NodeRole::Assistant, Some(raw));
        let meta = parse_node_meta(&node);
        assert_eq!(meta.has_signature, expected_sig, "raw={raw}");
        assert_eq!(meta, reference_dom_parse(&node), "raw={raw}");
    }
}

#[test]
fn preserves_nested_vs_top_level_usage_cost_precedence() {
    let cases = [
        r#"{"input_tokens":10,"output_tokens":20,"cost_micros":50}"#,
        r#"{"input_tokens":10,"estimated_cost_micros":99,"cost_micros":50}"#,
        r#"{"input_tokens":10,"estimated_cost_micros":null,"cost_micros":50}"#,
        r#"{"input_tokens":10,"estimated_cost_micros":-5,"cost_known":true,"usage_estimated":true}"#,
        r#"{"input_tokens":1,"usage":{"input_tokens":5,"output_tokens":6,"cost_known":false,"estimated_cost_micros":12}}"#,
        r#"{"input_tokens":7,"usage":null}"#,
        r#"{"usage":{}}"#,
        r#"{"cached_input_tokens":500,"reasoning_tokens":100}"#,
    ];
    for raw in cases {
        let node = node_with_meta("n1", NodeRole::Assistant, Some(raw));
        assert_eq!(
            parse_node_meta(&node),
            reference_dom_parse(&node),
            "raw={raw}"
        );
    }
}

#[test]
fn parses_tool_calls_tool_result_summary_priority() {
    let long_cmd = "x".repeat(150);
    let raw = json!({
        "tool_calls": [
            null,
            42,
            {"call_id": "", "name": "skip"},
            {"call_id": "c0", "name": ""},
            {"call_id": "c1", "name": "edit", "arguments_json": r#"{"command":"ls","path":"src/a.rs"}"#},
            {"call_id": "c2", "name": "grep", "arguments_json": r#"{"path":"   ","pattern":"foo\nbar","url":"https://x"}"#},
            {"call_id": "c3", "name": "bash", "arguments_json": json!({"command": long_cmd}).to_string()},
            {"call_id": "c4", "name": "read", "arguments_json": "{not-json"}
        ],
        "tool_result": {"call_id": "c1", "name": "edit", "is_error": true}
    })
    .to_string();
    let node = node_with_meta("n1", NodeRole::Assistant, Some(&raw));
    let meta = parse_node_meta(&node);
    assert_eq!(meta, reference_dom_parse(&node));
    assert_eq!(meta.calls.len(), 4);
    assert_eq!(
        meta.calls.first().map(tool_call_summary).as_deref(),
        Some("edit src/a.rs")
    );
    assert_eq!(
        meta.calls.get(1).map(tool_call_summary).as_deref(),
        Some("grep foo bar")
    );
    let expected_clipped = format!("bash {}", "x".repeat(120));
    assert_eq!(
        meta.calls.get(2).map(tool_call_summary).as_deref(),
        Some(expected_clipped.as_str())
    );
    assert_eq!(
        meta.calls.get(3).map(tool_call_summary).as_deref(),
        Some("read")
    );
}

#[test]
fn ask_user_plan_approval_parse_lazily_with_edge_cases() {
    let call_node = node_with_meta(
        "a1",
        NodeRole::Assistant,
        Some(
            &json!({
                "tool_calls": [
                    {
                        "call_id": "q1",
                        "name": "ask_user",
                        "arguments_json": r#"{"question":"  Proceed?  ","options":[" Yes ", 42, "   ", "No"]}"#
                    },
                    {
                        "call_id": "q2",
                        "name": "ask_user",
                        "arguments_json": r#"{"question":"No opts","options":"not-an-array"}"#
                    },
                    {
                        "call_id": "p1",
                        "name": "exit_plan_mode",
                        "arguments_json": r#"{"title":"  Plan A  ","summary":"  Step 1  "}"#
                    },
                    {
                        "call_id": "p2",
                        "name": "exit_plan_mode",
                        "arguments_json": r#"{"title":123,"summary":"Only summary"}"#
                    }
                ]
            })
            .to_string(),
        ),
    );
    let ask_tool_1 = node_with_meta(
        "t1",
        NodeRole::Tool,
        Some(r#"{"tool_result":{"call_id":"q1","name":"ask_user","is_error":false}}"#),
    );
    let ask_tool_2 = node_with_meta(
        "t2",
        NodeRole::Tool,
        Some(r#"{"tool_result":{"call_id":"q2","name":"ask_user","is_error":false}}"#),
    );
    let ask_tool_err = node_with_meta(
        "t3",
        NodeRole::Tool,
        Some(r#"{"tool_result":{"call_id":"q1","name":"ask_user","is_error":true}}"#),
    );
    let plan_tool_1 = node_with_meta(
        "t4",
        NodeRole::Tool,
        Some(r#"{"tool_result":{"call_id":"p1","name":"exit_plan_mode","is_error":false}}"#),
    );
    let plan_tool_2 = node_with_meta(
        "t5",
        NodeRole::Tool,
        Some(r#"{"tool_result":{"call_id":"p2","name":"exit_plan_mode","is_error":false}}"#),
    );
    let nodes = [
        &call_node,
        &ask_tool_1,
        &ask_tool_2,
        &ask_tool_err,
        &plan_tool_1,
        &plan_tool_2,
    ];
    let metas: Vec<ParsedNodeMeta> = nodes.iter().map(|n| parse_node_meta(n)).collect();

    let q1 = ask_user_of(&nodes, &metas, 1);
    assert_eq!(q1.as_ref().map(|p| p.question.as_str()), Some("Proceed?"));
    assert_eq!(
        q1.as_ref().map(|p| p.options.as_slice()),
        Some(&["Yes".to_owned(), "No".to_owned()][..])
    );
    assert_eq!(
        ask_user_of(&nodes, &metas, 2).map(|p| (p.question, p.options)),
        Some(("No opts".to_owned(), Vec::new()))
    );
    assert!(ask_user_of(&nodes, &metas, 3).is_none());
    let p1 = plan_approval_of(&nodes, &metas, 4);
    assert_eq!(p1.as_ref().and_then(|p| p.title.as_deref()), Some("Plan A"));
    assert_eq!(p1.as_ref().map(|p| p.summary.as_str()), Some("Step 1"));
    let p2 = plan_approval_of(&nodes, &metas, 5);
    assert_eq!(p2.as_ref().and_then(|p| p.title.as_deref()), None);
    assert_eq!(
        p2.as_ref().map(|p| p.summary.as_str()),
        Some("Only summary")
    );
}

#[test]
fn large_payload_single_pass_matches_dom_outperforms_double_parse() {
    const ITERS: usize = 5;
    let big_thinking = "thought-token ".repeat(64_000);
    let big_sig = "s".repeat(16_384);
    let big_content = "fn line() {}\n".repeat(16_000);
    let big_args = json!({
        "path": "crates/bistre-protocol/src/render_row/meta.rs",
        "content": big_content,
    })
    .to_string();
    let raw = json!({
        "model_id": "test-chat-model",
        "thinking_text": "short summary",
        "thinking_duration_ms": 420,
        "reasoning_blocks": [
            {"kind": "thinking", "thinking": big_thinking, "signature": ""},
            {"kind": "thinking", "thinking": "second", "signature": big_sig}
        ],
        "server_state": {"opaque": "x".repeat(65_536)},
        "grounding": {"sources": vec!["https://example.test/doc"; 512]},
        "usage": {
            "input_tokens": 12_000,
            "output_tokens": 3_400,
            "cached_input_tokens": 8_000,
            "estimated_cost_micros": 4_200
        },
        "tool_calls": [{
            "call_id": "call-big-1",
            "name": "write_file",
            "arguments_json": big_args
        }]
    })
    .to_string();
    let node = node_with_meta("big-1", NodeRole::Assistant, Some(&raw));

    let single = parse_node_meta(&node);
    let dom = reference_dom_parse(&node);
    assert_eq!(single, dom);
    assert!(single.has_signature);
    assert_eq!(
        single.calls.first().map(tool_call_summary).as_deref(),
        Some("write_file crates/bistre-protocol/src/render_row/meta.rs")
    );

    let t_dom = Instant::now();
    for _ in 0..ITERS {
        std::hint::black_box(reference_dom_parse(&node));
    }
    let dom_elapsed = t_dom.elapsed();

    let t_single = Instant::now();
    for _ in 0..ITERS {
        std::hint::black_box(parse_node_meta(&node));
    }
    let single_elapsed = t_single.elapsed();

    assert!(
        single_elapsed < dom_elapsed,
        "single-pass ({single_elapsed:?}) should beat double-parse DOM ({dom_elapsed:?})"
    );
}
