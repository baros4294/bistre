//! Unit tests for `request_body` (split out to keep `request_body.rs` <= 1,000 lines).

use super::*;
use bistre_protocol::ServiceTier;

fn body(dialect: ProviderDialect, base: &str) -> Value {
    let history = crate::test_support::user_turn("hi");
    build_stream_request(
        dialect,
        base,
        "m",
        "",
        &history,
        GenerationParams::default(),
        false,
    )
    .body
    .unwrap_or(Value::Null)
}

/// `OpenRouter` requests ask for providers that keep no data (plus `zdr: true` when private);
/// no other provider ever gets the `OpenRouter`-only `provider` field.
#[test]
fn openrouter_only_fields_go_to_openrouter_only() {
    let or = body(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
    );
    assert_eq!(
        or["provider"],
        json!({ "data_collection": "deny", "zdr": true })
    );
    for other in ["https://api.example.com/v1", "http://127.0.0.1:11434/v1"] {
        let b = body(ProviderDialect::CustomOpenAi, other);
        assert!(b.get("provider").is_none(), "{other}: {b}");
    }
    let native = body(ProviderDialect::OpenAi, "https://openrouter.ai/api/v1");
    assert!(native.get("provider").is_none());
}

/// Under default stateless settings (`store: false`, `ReasoningEffort::ModelDefault`),
/// `OpenAI` Responses requests `reasoning.encrypted_content` so multi-turn reasoning stays intact.
#[test]
fn openai_responses_requests_encrypted_reasoning_under_model_default_when_stateless() {
    let oai = body(ProviderDialect::OpenAi, "https://api.openai.com/v1");
    assert_eq!(oai["include"], json!(["reasoning.encrypted_content"]));

    let history = crate::test_support::user_turn("hi");
    let off = build_stream_request(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::Off,
            ..GenerationParams::default()
        },
        false,
    )
    .body
    .unwrap_or(Value::Null);
    assert!(off.get("include").is_none());
}

/// Anthropic `Off` omits `thinking` instead of sending `{"type":"disabled"}` (which 400s on
/// newer Claude models), and omits `temperature`/`top_p` proactively when thinking is enabled.
#[test]
fn anthropic_off_omits_thinking_and_active_thinking_omits_sampling() {
    let history = crate::test_support::user_turn("hi");
    let off = build_stream_request(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::Off,
            temperature_milli: Some(700),
            ..GenerationParams::default()
        },
        false,
    )
    .body
    .unwrap_or(Value::Null);
    assert!(off.get("thinking").is_none());
    // API version 2026-10-21 removes `temperature`/`top_p` on all models; legacy 2023-06-01 keeps them.
    assert!(off.get("temperature").is_none());
    let legacy_opts = StreamRequestOptions {
        cached_caps: vec![crate::capability_cache::CachedCapability::NoAnthropicApiVersion2026],
        ..StreamRequestOptions::default()
    };
    let legacy_off = build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::Off,
            temperature_milli: Some(700),
            ..GenerationParams::default()
        },
        false,
        None,
        &HashMap::<String, String>::new(),
        &legacy_opts,
    )
    .body
    .unwrap_or(Value::Null);
    assert!(legacy_off.get("temperature").is_some());

    let active = build_stream_request(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::High,
            temperature_milli: Some(700),
            top_p_milli: Some(900),
            ..GenerationParams::default()
        },
        false,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(
        active["thinking"],
        json!({"type": "adaptive", "display": "summarized"})
    );
    assert!(active.get("temperature").is_none());
    assert!(active.get("top_p").is_none());
}

/// Gemini `generateContent` keeps `XHIGH` and `MAX` verbatim and supports custom token budgets.
#[test]
fn gemini_and_anthropic_support_custom_thinking_levels_and_numeric_budgets() {
    let history = crate::test_support::user_turn("hi");
    let req = build_stream_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::ExtraHigh,
            ..GenerationParams::default()
        },
        false,
    );
    let gc = req.fallback.and_then(|f| f.body).unwrap_or(Value::Null);
    assert_eq!(
        gc["generationConfig"]["thinkingConfig"]["thinkingLevel"],
        json!("XHIGH")
    );

    // Positive numeric custom input maps to token budget on Anthropic and Gemini.
    let budget_params = GenerationParams {
        reasoning_effort: ReasoningEffort::parse("20000"),
        max_output_tokens: Some(4_096),
        ..GenerationParams::default()
    };
    let anth = build_stream_request(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        budget_params.clone(),
        false,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(
        anth["thinking"],
        json!({"type": "enabled", "budget_tokens": 20_000})
    );
    assert!(anth.get("output_config").is_none());
    assert_eq!(anth["max_tokens"], json!(21_024));

    let gem_budget = build_stream_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        budget_params,
        false,
    );
    let gem_primary = gem_budget.body.unwrap_or(Value::Null);
    assert_eq!(
        gem_primary["generation_config"]["thinking_budget"],
        json!(20_000)
    );
    assert!(
        gem_primary["generation_config"]
            .get("thinking_level")
            .is_none()
    );
    let gem_gc = gem_budget
        .fallback
        .and_then(|f| f.body)
        .unwrap_or(Value::Null);
    assert_eq!(
        gem_gc["generationConfig"]["thinkingConfig"]["thinkingBudget"],
        json!(20_000)
    );

    // Non-numeric custom strings pass verbatim (including `"none"` on OpenAI).
    let custom_params = GenerationParams {
        reasoning_effort: ReasoningEffort::parse("none"),
        ..GenerationParams::default()
    };
    let oai_custom = build_stream_request(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "",
        &history,
        custom_params,
        false,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(oai_custom["reasoning"]["effort"], json!("none"));
}

/// Service tiers and opt-in `background: true` wire cleanly and respect `store: false`.
#[test]
fn service_tiers_and_background_mode_wire_by_dialect() {
    let history = crate::test_support::user_turn("hi");
    let opts = StreamRequestOptions {
        service_tier: ServiceTier::Priority,
        background_long_decode: true,
        ..StreamRequestOptions::default()
    };
    let oai_private = build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &opts,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(oai_private["service_tier"], json!("priority"));
    assert!(
        oai_private.get("background").is_none(),
        "background must stay off under store: false"
    );

    let oai_stored = build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "",
        &history,
        GenerationParams::default(),
        true,
        None,
        &HashMap::<String, String>::new(),
        &opts,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(oai_stored["background"], json!(true));
}

#[test]
fn picture_settings_reach_chat_requests_for_models_that_draw() {
    let history = crate::test_support::user_turn("a fox");
    let options = StreamRequestOptions {
        media_out: crate::registry::ModalitySet::of(&[Modality::Text, Modality::Image]),
        media_pick: crate::media_wire::MediaPick {
            image: crate::media_wire::ImagePick {
                aspect_ratio: Some("16:9".to_owned()),
                resolution: Some("2K".to_owned()),
                ..crate::media_wire::ImagePick::default()
            },
            ..crate::media_wire::MediaPick::default()
        },
        ..StreamRequestOptions::default()
    };
    let send = |dialect, base: &str, options: &StreamRequestOptions<'_>| {
        build_stream_request_full(
            dialect,
            base,
            "m",
            "",
            &history,
            GenerationParams::default(),
            false,
            None,
            &HashMap::<String, String>::new(),
            options,
        )
        .body
        .unwrap_or(Value::Null)
    };
    let or = send(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
        &options,
    );
    assert_eq!(
        or["image_config"],
        json!({"aspect_ratio": "16:9", "image_size": "2K"})
    );
    let gemini = send(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &options,
    );
    assert_eq!(
        gemini["response_format"],
        json!({"type": "image", "aspect_ratio": "16:9", "image_size": "2K"})
    );
    let other = send(
        ProviderDialect::CustomOpenAi,
        "https://api.example.com/v1",
        &options,
    );
    assert!(other.get("image_config").is_none(), "{other}");
    let text_only = StreamRequestOptions {
        media_out: crate::registry::ModalitySet::default(),
        ..options
    };
    let plain = send(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &text_only,
    );
    assert!(plain.get("response_format").is_none(), "{plain}");
}

fn tool_body(dialect: ProviderDialect, provider_tools: bool) -> Value {
    let history = crate::test_support::user_turn("read https://example.com");
    let local = vec![
        json!({"name": "web_fetch", "description": "d", "input_schema": {"type": "object"}}),
        json!({"name": "web_search", "description": "d", "input_schema": {"type": "object"}}),
    ];
    let options = StreamRequestOptions {
        tools_wire: Some(&local),
        provider_tools,
        ..StreamRequestOptions::default()
    };
    let base = match dialect {
        ProviderDialect::GoogleGemini => "https://generativelanguage.googleapis.com",
        _ => "https://api.anthropic.com",
    };
    build_stream_request_full(
        dialect,
        base,
        "m",
        "",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &options,
    )
    .body
    .unwrap_or(Value::Null)
}

fn tool_ids(body: &Value) -> Vec<String> {
    body["tools"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|t| {
            t.get("name")
                .and_then(Value::as_str)
                .map_or_else(|| t["type"].to_string(), |n| format!("{}:{n}", t["type"]))
        })
        .collect()
}

#[test]
fn provider_tools_join_bistre_tools_only_where_free_and_turned_on() {
    let gemini = tool_body(ProviderDialect::GoogleGemini, true);
    let ids = tool_ids(&gemini);
    assert!(ids.contains(&"\"url_context\"".to_owned()), "{ids:?}");
    assert!(ids.contains(&"\"code_execution\"".to_owned()), "{ids:?}");
    assert_eq!(ids.len(), 4, "Bistre's two tools stay: {ids:?}");

    let anthropic = tool_body(ProviderDialect::Anthropic, true);
    assert_eq!(
        tool_ids(&anthropic),
        [
            format!("\"{ANTHROPIC_WEB_FETCH}\":web_fetch"),
            format!("\"{ANTHROPIC_CODE_EXECUTION}\":code_execution"),
            "null:web_search".to_owned(),
        ]
    );
    assert_eq!(
        anthropic["tools"][0]["max_uses"],
        json!(MAX_PROVIDER_FETCHES)
    );
    assert!(anthropic["tools"][2].get("cache_control").is_some());

    for dialect in [ProviderDialect::GoogleGemini, ProviderDialect::Anthropic] {
        assert_eq!(tool_ids(&tool_body(dialect, false)).len(), 2, "{dialect:?}");
    }
    assert_eq!(provider_tools(ProviderDialect::OpenAi), Vec::<Value>::new());
    assert_eq!(
        provider_tools(ProviderDialect::CustomOpenAi),
        Vec::<Value>::new()
    );
}

#[test]
fn the_400_heal_strips_provider_tools_and_keeps_bistres() {
    for dialect in [ProviderDialect::GoogleGemini, ProviderDialect::Anthropic] {
        let mut body = tool_body(dialect, true);
        assert!(crate::error_policy::Http400Heal::StripBuiltinTools.apply(&mut body));
        let ids = tool_ids(&body);
        assert!(
            ids.iter()
                .all(|id| id.contains("web_search") || id.contains("web_fetch")),
            "{dialect:?}: {ids:?}"
        );
        assert!(
            !ids.iter().any(|id| id.contains("code_execution")),
            "{ids:?}"
        );
    }
}

#[test]
fn reasoning_effort_reaches_each_dialect_in_its_own_wire_field() {
    let history: Vec<NodeRecord> = Vec::new();
    let body = |dialect: ProviderDialect, effort: ReasoningEffort| {
        let params = GenerationParams {
            reasoning_effort: effort,
            ..GenerationParams::default()
        };
        let req = build_stream_request(dialect, "https://x", "m", "", &history, params, false);
        req.body.unwrap_or(Value::Null)
    };

    let openai = body(ProviderDialect::OpenAi, ReasoningEffort::High);
    assert_eq!(openai["reasoning"]["effort"], "high");
    assert_eq!(openai["reasoning"]["summary"], "auto");
    for dialect in [
        ProviderDialect::OpenAi,
        ProviderDialect::CustomOpenAi,
        ProviderDialect::Anthropic,
        ProviderDialect::GoogleGemini,
    ] {
        let off = body(dialect, ReasoningEffort::Off);
        for field in ["reasoning", "reasoning_effort", "output_config", "thinking"] {
            assert!(off.get(field).is_none(), "{dialect:?} sent {field}: {off}");
        }
        assert!(off["generation_config"].get("thinking_level").is_none());
        assert!(off["generation_config"].get("thinking_summaries").is_none());
    }
    assert_eq!(
        body(ProviderDialect::OpenAi, ReasoningEffort::Max)["reasoning"]["effort"],
        "max"
    );
    assert_eq!(
        body(ProviderDialect::CustomOpenAi, ReasoningEffort::Max)["reasoning_effort"],
        "max"
    );

    let anthropic = body(ProviderDialect::Anthropic, ReasoningEffort::ExtraHigh);
    assert_eq!(anthropic["thinking"]["type"], "adaptive");
    assert_eq!(anthropic["output_config"]["effort"], "xhigh");

    let gemini = build_stream_request(
        ProviderDialect::GoogleGemini,
        "https://x",
        "m",
        "",
        &history,
        GenerationParams {
            reasoning_effort: ReasoningEffort::Max,
            ..GenerationParams::default()
        },
        false,
    );
    let primary = gemini.body.clone().unwrap_or(Value::Null);
    assert_eq!(primary["generation_config"]["thinking_level"], "max");
    assert_eq!(primary["generation_config"]["thinking_summaries"], "auto");
    let fallback = gemini.fallback.and_then(|f| f.body).unwrap_or(Value::Null);
    assert_eq!(
        fallback["generationConfig"]["thinkingConfig"]["thinkingLevel"],
        "MAX"
    );

    let oai_adaptive = body(ProviderDialect::OpenAi, ReasoningEffort::Adaptive);
    assert!(oai_adaptive.get("reasoning").is_none());
    let compat_adaptive = body(ProviderDialect::CustomOpenAi, ReasoningEffort::Adaptive);
    assert!(compat_adaptive.get("reasoning_effort").is_none());
    let anth_adaptive = body(ProviderDialect::Anthropic, ReasoningEffort::Adaptive);
    assert_eq!(
        anth_adaptive["thinking"],
        json!({"type": "adaptive", "display": "summarized"})
    );
    assert!(anth_adaptive.get("output_config").is_none());
    let gem_adaptive = body(ProviderDialect::GoogleGemini, ReasoningEffort::Adaptive);
    assert!(
        gem_adaptive["generation_config"]
            .get("thinking_level")
            .is_none()
    );
    assert_eq!(
        gem_adaptive["generation_config"]["thinking_summaries"],
        "auto"
    );
}

#[test]
fn prompt_caching_openrouter_sticky_session_utility_optout_and_gemini_headers() {
    let history = crate::test_support::user_turn("hi");
    let ctx = crate::replay_policy::ReplayContext::new(
        ProviderDialect::CustomOpenAi,
        "openrouter",
        "vendor/model-a",
        "sys",
        "",
        Some("thread_42"),
    );
    let opts = StreamRequestOptions {
        replay_ctx: Some(&ctx),
        ..StreamRequestOptions::default()
    };
    let or_req = build_stream_request_full(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
        "vendor/model-a",
        "sys",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &opts,
    );
    assert_eq!(
        or_req
            .headers
            .get("x-session-id")
            .and_then(|v| v.to_str().ok()),
        Some(ctx.openai_prompt_cache_key().as_str())
    );
    let or_body = or_req.body.unwrap_or(Value::Null);
    assert_eq!(or_body["session_id"], ctx.openai_prompt_cache_key());
    assert_eq!(or_body["cache_control"], json!({"type": "ephemeral"}));

    // Utility call disables prompt-cache writes across OpenAI, Anthropic, and OpenRouter.
    let util_opts = StreamRequestOptions {
        disable_prompt_cache: true,
        replay_ctx: Some(&ctx),
        ..StreamRequestOptions::default()
    };
    let oai_util = build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "sys",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &util_opts,
    )
    .body
    .unwrap_or(Value::Null);
    assert_eq!(
        oai_util["prompt_cache_options"],
        json!({"mode": "explicit"})
    );
    assert!(oai_util.get("prompt_cache_key").is_none());

    let anth_util = build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "sys",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &util_opts,
    );
    assert_eq!(
        anth_util
            .headers
            .get("anthropic-version")
            .and_then(|v| v.to_str().ok()),
        Some(bistre_protocol::dialect::ANTHROPIC_API_VERSION)
    );
    let anth_body = anth_util.body.unwrap_or(Value::Null);
    assert!(anth_body.get("cache_control").is_none());
    assert!(anth_body["system"][0].get("cache_control").is_none());

    // Gemini Interactions sends Api-Revision and generateContent uses camelCase serviceTier.
    let gem_opts = StreamRequestOptions {
        service_tier: ServiceTier::Priority,
        ..StreamRequestOptions::default()
    };
    let gem = build_stream_request_full(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "sys",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::<String, String>::new(),
        &gem_opts,
    );
    assert_eq!(
        gem.headers
            .get("Api-Revision")
            .and_then(|v| v.to_str().ok()),
        Some(bistre_protocol::dialect::GEMINI_API_REVISION)
    );
    let gc_body = gem.fallback.and_then(|f| f.body).unwrap_or(Value::Null);
    assert_eq!(gc_body["serviceTier"], "priority");
    assert!(gc_body.get("service_tier").is_none());
}

#[test]
fn mid_chat_a_b_a_switch_modality_gate_tool_flatten_and_gemini_step_start() {
    use bistre_protocol::{NodeRole, StoredAttachment};
    let node = |id: &str, role, content: &str, meta: Option<Value>| NodeRecord {
        id: id.to_owned(),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta.map(|m| m.to_string()),
        created_at_ms: 1,
    };
    // A (Claude) -> B (OpenAI) -> A (Claude): turn 1's Claude signature must be stripped.
    let claude_ctx = crate::replay_policy::ReplayContext::new(
        ProviderDialect::Anthropic,
        "anth",
        "claude-a",
        "sys",
        "",
        Some("t"),
    );
    let claude_origin = json!({
        "origin": {
            "dialect": "anthropic",
            "provider_id": "anth",
            "model_id": "claude-a",
            "system_hash": claude_ctx.system_hash,
            "tools_hash": claude_ctx.tools_hash,
        },
        "reasoning_blocks": [{ "kind": "anthropic_thinking", "thinking": "t1", "signature": "sig1" }]
    });
    let gpt_origin = json!({
        "origin": {
            "dialect": "open_ai",
            "provider_id": "oai",
            "model_id": "gpt-b",
            "system_hash": "x",
            "tools_hash": "y",
        }
    });
    let aba = vec![
        node("u1", NodeRole::User, "one", None),
        node("a1", NodeRole::Assistant, "r1", Some(claude_origin)),
        node("u2", NodeRole::User, "two", None),
        node("a2", NodeRole::Assistant, "r2", Some(gpt_origin)),
        node("u3", NodeRole::User, "three", None),
    ];
    let msgs = crate::wire_history::build_anthropic_messages_with_opts(
        &aba,
        None,
        &HashMap::<String, String>::new(),
        Some(&claude_ctx),
        None,
        true,
    );
    assert!(
        !msgs[1].to_string().contains("sig1"),
        "A->B->A switch must strip pre-switch opaque signature: {}",
        msgs[1]
    );

    // Multimodal-to-text-only switch degrades image attachment to a note instead of binary block.
    let att = StoredAttachment {
        id: "att1".to_owned(),
        name: "photo.png".to_owned(),
        mime_type: "image/png".to_owned(),
        size_bytes: 100,
        blake3_hex: "abc".to_owned(),
        blob_rel_path: "attachments/abc.png".to_owned(),
    };
    let text_only = crate::registry::ModalitySet::default();
    let (kept, notes) =
        crate::wire_history::filter_attachments_for_reads(vec![att], Some(text_only), None);
    assert_eq!(kept, [] as [StoredAttachment; 0]);
    assert_eq!(notes.len(), 1);
    assert!(notes[0].contains("photo.png"));

    // Flattening tool history when tools are off converts tool_use/tool_result to plain text.
    let tool_hist = vec![
        node("u1", NodeRole::User, "check", None),
        node(
            "a1",
            NodeRole::Assistant,
            "",
            Some(
                json!({"tool_calls": [{"call_id": "c1", "name": "read", "arguments_json": "{}"}]}),
            ),
        ),
        node(
            "t1",
            NodeRole::Tool,
            "file text",
            Some(json!({"tool_result": {"call_id": "c1", "name": "read"}})),
        ),
    ];
    let flat = crate::wire_history::build_anthropic_messages_with_opts(
        &tool_hist,
        None,
        &HashMap::<String, String>::new(),
        None,
        None,
        false,
    );
    assert!(!flat.iter().any(|m| m.to_string().contains("tool_use")));
    assert!(
        flat.iter()
            .any(|m| m.to_string().contains("[Tool call: read"))
    );
    assert!(
        flat.iter()
            .any(|m| m.to_string().contains("[Tool result (read)]"))
    );
}

#[test]
fn gemini_step_start_openai_cache_write_usage_and_break_even_math() {
    // Gemini Interactions `step.start` initial text and thought summary are extracted.
    let start_text = json!({
        "event_type": "step.start",
        "index": 1,
        "step": { "type": "model_output", "content": [{ "type": "text", "text": "First chunk" }] }
    });
    assert_eq!(
        crate::wire_parse::delta_of_frame(ProviderDialect::GoogleGemini, &start_text).as_deref(),
        Some("First chunk")
    );
    let start_thought = json!({
        "event_type": "step.start",
        "index": 0,
        "step": { "type": "thought", "summary": [{ "type": "text", "text": "Plan..." }] }
    });
    assert_eq!(
        crate::wire_parse::thinking_delta_of_frame(ProviderDialect::GoogleGemini, &start_thought)
            .as_deref(),
        Some("Plan...")
    );

    // OpenAI Responses cache_write_tokens + ttl_12h_tokens usage parsing and break-even math.
    let mut usage = bistre_protocol::UsageMetrics::default();
    let frame = json!({
        "type": "response.completed",
        "response": {
            "usage": {
                "input_tokens": 12_000,
                "output_tokens": 500,
                "input_tokens_details": {
                    "cached_tokens": 4_000,
                    "cache_write_tokens": 7_000,
                    "cache_write_tokens_details": { "ttl_30m_tokens": 3_000, "ttl_12h_tokens": 4_000 }
                }
            }
        }
    });
    crate::wire_parse::merge_usage_of_frame(ProviderDialect::OpenAi, &frame, &mut usage);
    assert_eq!(usage.input_tokens, 12_000);
    assert_eq!(usage.cached_input_tokens, 4_000);
    assert_eq!(usage.cache_creation_input_tokens, 7_000);
    assert_eq!(usage.cache_creation_1h_input_tokens, 4_000);

    // Prefix-cache break-even math (`R * c * B > (1 - c) * S`).
    assert!(!crate::compaction::cache_break_even_allows(
        1_000, 5_000, 10, 100
    ));
    assert!(crate::compaction::cache_break_even_allows(
        1_000, 5_000, 50, 100
    ));
    assert!(crate::compaction::cache_break_even_allows(
        1_000, 5_000, 1, 1_000
    ));
}
