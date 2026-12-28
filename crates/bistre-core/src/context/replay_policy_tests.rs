use super::*;

/// The app gets the usage and thinking it shows, never the opaque reasoning payload.
#[test]
fn the_app_gets_slim_node_metadata() {
    use serde_json::json;
    let raw = json!({
        "model_id": "m", "input_tokens": 12, "thinking_text": "because",
        "reasoning_blocks": [{ "kind": "anthropic_thinking", "thinking": "x", "signature": "s".repeat(4096) }],
        "server_state": { "response_id": "resp_1" }, "attachments": [],
    })
    .to_string();
    let slim = ui_node_meta(Some(&raw)).unwrap_or_default();
    let val: Value = serde_json::from_str(&slim).unwrap_or(Value::Null);
    assert_eq!(val.get("model_id"), Some(&json!("m")));
    assert_eq!(val.get("input_tokens"), Some(&json!(12)));
    assert_eq!(val.get("thinking_text"), Some(&json!("because")));
    assert!(val.get("reasoning_blocks").is_none());
    assert!(val.get("server_state").is_none());
    assert!(slim.len() < raw.len() / 4);
    assert_eq!(ui_node_meta(None), None);
}

/// A tool call left without a result (a stopped or crashed run) gets a "did not run" result
/// right after its turn, so the next request is valid and the model knows.
#[test]
fn a_dangling_tool_call_gets_a_did_not_run_result() {
    let rec = |id: &str, role, meta: Option<Value>| NodeRecord {
        id: id.to_owned(),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: "x".to_owned(),
        provider_meta_json: meta.map(|m| m.to_string()),
        created_at_ms: 1,
    };
    let calls = serde_json::json!({ "tool_calls": [
        { "call_id": "c1", "name": "read", "arguments_json": "{}" },
        { "call_id": "c2", "name": "grep", "arguments_json": "{}" }
    ]});
    let answered = serde_json::json!({ "tool_result": { "call_id": "c1", "name": "read" } });
    let history = vec![
        rec("u", NodeRole::User, None),
        rec("a", NodeRole::Assistant, Some(calls)),
        rec("r1", NodeRole::Tool, Some(answered)),
        rec("u2", NodeRole::User, None),
    ];
    let fixed = answer_dangling_tool_calls(history);
    let roles: Vec<NodeRole> = fixed.iter().map(|n| n.role).collect();
    assert_eq!(
        roles,
        [
            NodeRole::User,
            NodeRole::Assistant,
            NodeRole::Tool,
            NodeRole::Tool,
            NodeRole::User
        ]
    );
    let synth_node = fixed.get(3);
    let synthetic = parse_turn_wire_meta(synth_node.and_then(|n| n.provider_meta_json.as_deref()));
    let res = synthetic.tool_result.unwrap_or_else(|| StoredToolResult {
        call_id: String::new(),
        name: String::new(),
        is_error: false,
        media_attachments: Vec::new(),
    });
    assert_eq!(
        (res.call_id.as_str(), res.name.as_str(), res.is_error),
        ("c2", "grep", true)
    );
    assert_eq!(
        synth_node.map(|n| n.content.as_str()),
        Some(TOOL_CALL_DID_NOT_RUN)
    );
}

/// A compaction only invalidates reasoning made before it; a turn made after the
/// newest summary keeps its blocks.
#[test]
fn reasoning_made_after_the_compaction_is_still_replayable() {
    let node = |role, at: i64| NodeRecord {
        id: format!("n{at}"),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: "x".to_owned(),
        provider_meta_json: None,
        created_at_ms: at,
    };
    let mut summary_marker = node(NodeRole::User, 20);
    summary_marker.content = "[Earlier conversation summary]\nsum".to_owned();
    let history = vec![
        node(NodeRole::Assistant, 10),
        summary_marker,
        node(NodeRole::Assistant, 30),
    ];
    let at = latest_compaction_ms(&history);
    let [h0, _, h2] = history.as_slice() else {
        assert_eq!(history.len(), 3);
        return;
    };
    assert!(made_before_compaction(at, h0));
    assert!(!made_before_compaction(at, h2));
    assert!(!made_before_compaction(None, h0));
}

fn ctx(dialect: ProviderDialect, model: &str, sys: &str, tools: &str) -> ReplayContext {
    ReplayContext::new(dialect, "prov-1", model, sys, tools, Some("thread-1"))
}

fn origin(dialect: ProviderDialect, model: &str, sys: &str, tools: &str) -> TurnOriginMeta {
    TurnOriginMeta {
        dialect,
        provider_id: "prov-1".to_owned(),
        model_id: model.to_owned(),
        system_hash: blake3_short_hash(sys),
        tools_hash: blake3_short_hash(tools),
    }
}

/// Chaining happens when storing is on and the history is uncompacted, and then only
/// the items after the chained reply are sent.
#[test]
fn chaining_needs_storing_and_sends_only_the_new_items() {
    let target = ctx(ProviderDialect::OpenAi, "m", "sys", "tools");
    let meta = serde_json::json!({
        "origin": origin(ProviderDialect::OpenAi, "m", "sys", "tools"),
        "server_state": { "response_id": "resp_1", "store_enabled": true }
    });
    let rec = |id: &str, role, content: &str, meta: Option<String>| NodeRecord {
        id: id.to_owned(),
        thread_id: "thread-1".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta,
        created_at_ms: 1,
    };
    let history = vec![
        rec("u1", NodeRole::User, "one", None),
        rec("a1", NodeRole::Assistant, "reply", Some(meta.to_string())),
        rec("u2", NodeRole::User, "two", None),
    ];
    let plan = chain_plan(&history, &target, true);
    assert_eq!(
        plan.as_ref()
            .map(|p| (p.previous_id.as_str(), p.first_new_index)),
        Some(("resp_1", 2))
    );
    assert_eq!(chain_plan(&history, &target, false), None, "storing is off");
    let mut compacted = history.clone();
    compacted.insert(
        0,
        rec(
            "s",
            NodeRole::User,
            "[Earlier conversation summary]\nsum",
            None,
        ),
    );
    assert_eq!(chain_plan(&compacted, &target, true), None, "compacted");
}

#[test]
fn opaque_reasoning_replays_only_on_exact_same_origin_and_unchanged_prefix() {
    let target = ctx(ProviderDialect::Anthropic, "m-a", "sys-1", "tools-1");
    let meta = ParsedTurnWireMeta {
        origin: Some(origin(
            ProviderDialect::Anthropic,
            "m-a",
            "sys-1",
            "tools-1",
        )),
        reasoning_blocks: vec![
            ReasoningBlock::AnthropicThinking {
                thinking: "deep thought".to_owned(),
                signature: "sig_abc".to_owned(),
            },
            ReasoningBlock::AnthropicRedactedThinking {
                data: "redacted_xyz".to_owned(),
            },
        ],
        ..ParsedTurnWireMeta::default()
    };
    let kept: Vec<&ReasoningBlock> = safe_reasoning_blocks_iter(&meta, &target, false).collect();
    assert_eq!(kept.len(), 2);
    assert!(matches!(
        (kept.first(), meta.reasoning_blocks.first()),
        (Some(b), Some(src)) if std::ptr::eq(*b, src)
    ));
    assert!(matches!(
        (kept.get(1), meta.reasoning_blocks.get(1)),
        (Some(b), Some(src)) if std::ptr::eq(*b, src)
    ));
    assert_eq!(safe_reasoning_blocks_iter(&meta, &target, true).count(), 0);
    let changed_sys = ctx(ProviderDialect::Anthropic, "m-a", "sys-2", "tools-1");
    assert_eq!(
        safe_reasoning_blocks_iter(&meta, &changed_sys, false).count(),
        0
    );
    let changed_tools = ctx(ProviderDialect::Anthropic, "m-a", "sys-1", "tools-2");
    assert_eq!(
        safe_reasoning_blocks_iter(&meta, &changed_tools, false).count(),
        0
    );
    let other_model = ctx(ProviderDialect::Anthropic, "m-b", "sys-1", "tools-1");
    assert_eq!(
        safe_reasoning_blocks_iter(&meta, &other_model, false).count(),
        0
    );
    let other_dialect = ctx(ProviderDialect::OpenAi, "m-a", "sys-1", "tools-1");
    assert_eq!(
        safe_reasoning_blocks_iter(&meta, &other_dialect, false).count(),
        0
    );
}

#[test]
fn gemini_function_call_signature_falls_back_to_official_bypass_sentinel() {
    let target = ctx(ProviderDialect::GoogleGemini, "g-1", "sys", "tools");
    let call = StoredToolCall {
        call_id: "call_1".to_owned(),
        name: "read".to_owned(),
        arguments_json: r#"{"path":"a.rs"}"#.to_owned(),
        thought_signature: Some("real_gem_sig".to_owned()),
    };
    let same = origin(ProviderDialect::GoogleGemini, "g-1", "sys", "tools");
    assert_eq!(
        gemini_function_call_signature(&call, Some(&same), &target, false),
        "real_gem_sig"
    );
    let from_oai = origin(ProviderDialect::OpenAi, "o-1", "sys", "tools");
    assert_eq!(
        gemini_function_call_signature(&call, Some(&from_oai), &target, false),
        GEMINI_THOUGHT_SIGNATURE_BYPASS
    );
}

#[test]
fn cross_provider_handoff_activates_only_on_switch_and_bounds_length() {
    let meta = ParsedTurnWireMeta {
        origin: Some(origin(ProviderDialect::Anthropic, "m-a", "sys", "tools")),
        thinking_text: Some("A".repeat(10_000)),
        ..ParsedTurnWireMeta::default()
    };
    let same = ctx(ProviderDialect::Anthropic, "m-a", "sys", "tools");
    assert!(cross_provider_reasoning_handoff_for_node(&meta, &same, true).is_none());
    let switched = ctx(ProviderDialect::OpenAi, "m-b", "sys", "tools");
    let handoff = cross_provider_reasoning_handoff_for_node(&meta, &switched, true);
    assert!(handoff.is_some_and(|h| h.contains("chars omitted")));
}

#[test]
fn a_provider_switch_with_the_same_model_id_gets_the_handoff() {
    let meta = ParsedTurnWireMeta {
        origin: Some(origin(ProviderDialect::CustomOpenAi, "v/m", "sys", "tools")),
        thinking_text: Some("because".to_owned()),
        ..ParsedTurnWireMeta::default()
    };
    let other = ReplayContext::new(
        ProviderDialect::CustomOpenAi,
        "prov-2",
        "v/m",
        "sys",
        "tools",
        Some("thread-1"),
    );
    assert!(cross_provider_reasoning_handoff_for_node(&meta, &other, true).is_some());
}

#[test]
fn streaming_bool_flag_matches_dom_for_valid_escaped_nested_and_malformed_json() {
    let cases = [
        (r#"{"branch_fold": true}"#, true),
        (
            r#"{"other": [1, {"branch_fold": true}], "branch_fold": false}"#,
            false,
        ),
        (r#"{"nested": {"branch_fold": true}}"#, false),
        (r#"{"\u0062ranch_fold": true}"#, true),
        (r#"{"branch_fold": "true"}"#, false),
        (r#"{"branch_fold": 1}"#, false),
        (r#"{"branch_fold": null}"#, false),
        (r#"{"branch_fold": true, "branch_fold": false}"#, false),
        (r#"{"branch_fold": false, "branch_fold": true}"#, true),
        (r#"{"branch_fold": "no", "branch_fold": true}"#, true),
        (r#"{"branch_fold": true, "broken""#, false),
        (r#"{"branch_fold": true} trailing"#, false),
        (r#"[{"branch_fold": true}]"#, false),
        ("true", false),
    ];
    for (raw, expected) in cases {
        let dom = serde_json::from_str::<Value>(raw)
            .is_ok_and(|v| v.get("branch_fold") == Some(&Value::Bool(true)));
        let streaming = crate::context::parsed_history::json_has_true_bool_flag(raw, "branch_fold");
        assert_eq!(dom, expected, "DOM baseline mismatch for {raw}");
        assert_eq!(streaming, dom, "streaming mismatch for {raw}");
    }
}

#[test]
fn is_branch_fold_record_requires_system_role_and_top_level_true_flag() {
    let rec = |role, meta: Option<&str>| NodeRecord {
        id: "n1".to_owned(),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: String::new(),
        provider_meta_json: meta.map(str::to_owned),
        created_at_ms: 1,
    };
    assert!(is_branch_fold_record(&rec(
        NodeRole::System,
        Some(r#"{"branch_fold":true}"#)
    )));
    assert!(is_branch_fold_record(&rec(
        NodeRole::System,
        Some(r#"{"\u0062ranch_fold":true}"#)
    )));
    assert!(!is_branch_fold_record(&rec(
        NodeRole::User,
        Some(r#"{"branch_fold":true}"#)
    )));
    assert!(!is_branch_fold_record(&rec(
        NodeRole::System,
        Some(r#"{"nested":{"branch_fold":true}}"#)
    )));
    assert!(!is_branch_fold_record(&rec(
        NodeRole::System,
        Some(r#"{"branch_fold":true, broken"#)
    )));
}

#[test]
fn without_null_fields_and_strip_null_fields_respect_depth_and_arrays() {
    use serde_json::json;
    let clean = json!({"a": 1, "b": ["x", null, {"c": 2}]});
    assert_eq!(without_null_fields(&clean), clean);

    let mut dirty = json!({"a": null, "b": [null, {"c": null, "d": 3}], "e": "ok"});
    let expected = json!({"b": [null, {"d": 3}], "e": "ok"});
    assert_eq!(without_null_fields(&dirty), expected);
    strip_null_fields(&mut dirty);
    assert_eq!(dirty, expected);

    // Depth 32 object has its null stripped; depth 33 object is preserved untouched.
    let mut deep_33 = json!({"keep": 1, "drop_at_33": null});
    for _ in 0..32 {
        deep_33 = json!({"next": deep_33});
    }
    let stripped = without_null_fields(&deep_33);
    let mut cursor = &stripped;
    for _ in 0..32 {
        cursor = cursor.get("next").unwrap_or(&Value::Null);
    }
    assert_eq!(cursor.get("drop_at_33"), Some(&Value::Null));
}
