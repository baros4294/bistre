//! Unit tests for `request_body` (split out from `request_body/`).

use super::*;
use crate::registry::Modality;
use bistre_protocol::{ReasoningEffort, ServiceTier};
use serde_json::json;

fn at<'a>(v: &'a Value, ptr: &str) -> &'a Value {
    v.pointer(ptr).unwrap_or(&Value::Null)
}

fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    let Ok(s) = headers.get(name)?.to_str() else {
        return None;
    };
    Some(s)
}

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
    .body_value()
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
        at(&or, "/provider"),
        &json!({ "data_collection": "deny", "zdr": true })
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
    assert_eq!(
        at(&oai, "/include"),
        &json!(["reasoning.encrypted_content"])
    );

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
    .body_value();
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
    .body_value();
    assert!(off.get("thinking").is_none());
    // Valid sampling parameters are respected whenever thinking is off.
    assert!(off.get("temperature").is_some());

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
    .body_value();
    assert_eq!(
        at(&active, "/thinking"),
        &json!({"type": "adaptive", "display": "summarized"})
    );
    assert!(active.get("temperature").is_none());
    assert!(active.get("top_p").is_none());
}

/// Gemini `generateContent` keeps `XHIGH` and `MAX` verbatim and supports custom token budgets.
#[test]
fn gemini_and_anthropic_support_custom_thinking_levels_and_numeric_budgets() {
    let history = crate::test_support::user_turn("hi");
    let xhigh_params = GenerationParams {
        reasoning_effort: ReasoningEffort::ExtraHigh,
        ..GenerationParams::default()
    };
    let gc = build_stream_fallback_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        &xhigh_params,
        false,
    )
    .map_or(Value::Null, |f| f.body_value());
    assert_eq!(
        at(&gc, "/generationConfig/thinkingConfig/thinkingLevel"),
        "XHIGH"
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
    .body_value();
    assert_eq!(
        at(&anth, "/thinking"),
        &json!({"type": "enabled", "budget_tokens": 20_000})
    );
    assert!(anth.get("output_config").is_none());
    assert_eq!(at(&anth, "/max_tokens"), 21_024);

    let gem_budget = build_stream_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        budget_params.clone(),
        false,
    );
    let gem_primary = gem_budget.body_value();
    assert_eq!(
        at(&gem_primary, "/generation_config/thinking_budget"),
        20_000
    );
    assert!(
        gem_primary
            .pointer("/generation_config/thinking_level")
            .is_none()
    );
    let gem_gc = build_stream_fallback_request(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        &budget_params,
        false,
    )
    .map_or(Value::Null, |f| f.body_value());
    assert_eq!(
        at(&gem_gc, "/generationConfig/thinkingConfig/thinkingBudget"),
        20_000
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
    .body_value();
    assert_eq!(at(&oai_custom, "/reasoning/effort"), "none");
}

/// Service tiers and opt-in `background: true` wire cleanly and respect `store: false`.
#[test]
fn service_tiers_and_background_mode_wire_by_dialect() {
    let history = crate::test_support::user_turn("hi");
    let mut opts = StreamRequestOptions {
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
    .body_value();
    assert_eq!(oai_private.get("service_tier"), Some(&json!("priority")));
    assert!(oai_private.get("background").is_none());

    opts.store = true;
    opts.private_requests = false;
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
    .body_value();
    assert_eq!(oai_stored.get("background"), Some(&json!(true)));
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
        .body_value()
    };
    let or = send(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
        &options,
    );
    assert_eq!(
        at(&or, "/image_config"),
        &json!({"aspect_ratio": "16:9", "image_size": "2K"})
    );
    let gemini = send(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &options,
    );
    assert_eq!(
        gemini.get("response_format"),
        Some(&json!({"type": "image", "aspect_ratio": "16:9", "image_size": "2K"}))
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
    let schema = crate::WireSchema::from_value(&json!({"type": "object"}));
    let local: Vec<crate::WireTool> = ["web_fetch", "web_search"]
        .into_iter()
        .filter_map(|name| crate::WireTool::for_dialect(dialect, name, "d", schema.clone()))
        .collect();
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
    .body_value()
}

fn tool_ids(body: &Value) -> Vec<String> {
    body.get("tools")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|t| {
            let kind = t.get("type").unwrap_or(&Value::Null);
            t.get("name")
                .and_then(Value::as_str)
                .map_or_else(|| kind.to_string(), |n| format!("{kind}:{n}"))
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
    assert_eq!(at(&anthropic, "/tools/0/max_uses"), MAX_PROVIDER_FETCHES);
    assert!(anthropic.pointer("/tools/2/cache_control").is_some());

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
        req.body_value()
    };

    let openai = body(ProviderDialect::OpenAi, ReasoningEffort::High);
    assert_eq!(at(&openai, "/reasoning/effort"), "high");
    assert_eq!(at(&openai, "/reasoning/summary"), "auto");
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
        assert!(off.pointer("/generation_config/thinking_level").is_none());
        assert!(
            off.pointer("/generation_config/thinking_summaries")
                .is_none()
        );
    }
    let oai_max = body(ProviderDialect::OpenAi, ReasoningEffort::Max);
    let compat_max = body(ProviderDialect::CustomOpenAi, ReasoningEffort::Max);
    assert_eq!(at(&oai_max, "/reasoning/effort"), "max");
    assert_eq!(at(&compat_max, "/reasoning_effort"), "max");

    let anthropic = body(ProviderDialect::Anthropic, ReasoningEffort::ExtraHigh);
    assert_eq!(at(&anthropic, "/thinking/type"), "adaptive");
    assert_eq!(at(&anthropic, "/output_config/effort"), "xhigh");

    let max_params = GenerationParams {
        reasoning_effort: ReasoningEffort::Max,
        ..GenerationParams::default()
    };
    let gemini = build_stream_request(
        ProviderDialect::GoogleGemini,
        "https://x",
        "m",
        "",
        &history,
        max_params.clone(),
        false,
    );
    let primary = gemini.body_value();
    assert_eq!(at(&primary, "/generation_config/thinking_level"), "max");
    assert_eq!(
        at(&primary, "/generation_config/thinking_summaries"),
        "auto"
    );
    let fallback = build_stream_fallback_request(
        ProviderDialect::GoogleGemini,
        "https://x",
        "m",
        "",
        &history,
        &max_params,
        false,
    )
    .map_or(Value::Null, |f| f.body_value());
    assert_eq!(
        at(&fallback, "/generationConfig/thinkingConfig/thinkingLevel"),
        "MAX"
    );

    let oai_adaptive = body(ProviderDialect::OpenAi, ReasoningEffort::Adaptive);
    assert!(oai_adaptive.get("reasoning").is_none());
    let compat_adaptive = body(ProviderDialect::CustomOpenAi, ReasoningEffort::Adaptive);
    assert!(compat_adaptive.get("reasoning_effort").is_none());
    let anth_adaptive = body(ProviderDialect::Anthropic, ReasoningEffort::Adaptive);
    assert_eq!(
        at(&anth_adaptive, "/thinking"),
        &json!({"type": "adaptive", "display": "summarized"})
    );
    assert!(anth_adaptive.get("output_config").is_none());
    let gem_adaptive = body(ProviderDialect::GoogleGemini, ReasoningEffort::Adaptive);
    assert!(
        gem_adaptive
            .pointer("/generation_config/thinking_level")
            .is_none()
    );
    assert_eq!(
        at(&gem_adaptive, "/generation_config/thinking_summaries"),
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
        private_requests: false,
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
        header_str(&or_req.headers, "x-session-id"),
        Some(ctx.openai_prompt_cache_key().as_str())
    );
    let or_body = or_req.body_value();
    assert_eq!(
        at(&or_body, "/session_id"),
        ctx.openai_prompt_cache_key().as_str()
    );
    assert_eq!(
        at(&or_body, "/cache_control"),
        &json!({"type": "ephemeral"})
    );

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
    .body_value();
    assert_eq!(
        at(&oai_util, "/prompt_cache_options"),
        &json!({"mode": "explicit"})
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
        header_str(&anth_util.headers, "anthropic-version"),
        Some(resolved_anthropic_api_version())
    );
    let anth_body = anth_util.body_value();
    assert!(anth_body.get("cache_control").is_none());
    assert!(anth_body.pointer("/system/0/cache_control").is_none());

    // Gemini Interactions sends Api-Revision and generateContent uses camelCase serviceTier.
    let gem_opts = StreamRequestOptions {
        service_tier: ServiceTier::Priority,
        ..StreamRequestOptions::default()
    };
    let gem_empty = HashMap::<String, String>::new();
    let gem_params = GenerationParams::default();
    let gem = build_stream_request_full(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "sys",
        &history,
        gem_params.clone(),
        false,
        None,
        &gem_empty,
        &gem_opts,
    );
    assert_eq!(
        header_str(&gem.headers, "Api-Revision"),
        resolved_gemini_api_revision()
    );
    let gc_body = build_stream_fallback_request_full(&StreamFallbackInput {
        dialect: ProviderDialect::GoogleGemini,
        base: "https://generativelanguage.googleapis.com",
        model: "m",
        system_prompt: "sys",
        history: &history,
        gen_params: &gem_params,
        data_dir: None,
        gemini_uris: &gem_empty,
        options: &gem_opts,
    })
    .map_or(Value::Null, |f| f.body_value());
    assert_eq!(gc_body.get("serviceTier"), Some(&json!("priority")));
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
        crate::test_support::TEST_ANTHROPIC_MODEL,
        "sys",
        "",
        Some("t"),
    );
    let claude_origin = json!({
        "origin": {
            "dialect": "anthropic",
            "provider_id": "anth",
            "model_id": crate::test_support::TEST_ANTHROPIC_MODEL,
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
    let build = crate::wire_history::build_anthropic_messages_with_opts;
    let empty = HashMap::new();
    let msgs = build(&aba, None, &empty, Some(&claude_ctx), None, true);
    assert!(msgs.get(1).is_some_and(|m| !m.to_string().contains("sig1")));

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
        crate::wire_history::filter_attachments_for_reads(vec![&att], Some(text_only), None);
    assert_eq!(kept, [] as [&StoredAttachment; 0]);
    assert_eq!(notes.len(), 1);
    assert!(notes.first().is_some_and(|n| n.contains("photo.png")));

    // Flattening tool history when tools are off converts tool_use/tool_result to plain text.
    let call = json!({"tool_calls": [{"call_id": "c1", "name": "read", "arguments_json": "{}"}]});
    let res = json!({"tool_result": {"call_id": "c1", "name": "read"}});
    let tool_hist = vec![
        node("u1", NodeRole::User, "check", None),
        node("a1", NodeRole::Assistant, "", Some(call)),
        node("t1", NodeRole::Tool, "file text", Some(res)),
    ];
    let flat = build(&tool_hist, None, &empty, None, None, false);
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
}

#[test]
fn lazy_fallback_eligibility_matches_dialect_base_and_options() {
    let history = crate::test_support::user_turn("hi");
    let params = GenerationParams::default();
    let empty = HashMap::<String, String>::new();
    let default_opts = StreamRequestOptions::default();
    let disabled_opts = StreamRequestOptions {
        disable_legacy_fallback: true,
        ..StreamRequestOptions::default()
    };
    let cached_opts = StreamRequestOptions {
        gemini_cached_content: Some("cachedContents/abc"),
        ..StreamRequestOptions::default()
    };

    assert!(has_legacy_fallback(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &default_opts,
    ));
    assert!(!has_legacy_fallback(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &disabled_opts,
    ));
    assert!(!has_legacy_fallback(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        &cached_opts,
    ));
    assert!(has_legacy_fallback(
        ProviderDialect::OpenAi,
        "https://gateway.example/v1",
        &default_opts,
    ));
    assert!(!has_legacy_fallback(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        &default_opts,
    ));
    assert!(!has_legacy_fallback(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        &default_opts,
    ));
    assert!(!has_legacy_fallback(
        ProviderDialect::CustomOpenAi,
        "https://gateway.example/v1",
        &default_opts,
    ));

    let oai_fb = build_stream_fallback_request_full(&StreamFallbackInput {
        dialect: ProviderDialect::OpenAi,
        base: "https://gateway.example/v1",
        model: "m",
        system_prompt: "",
        history: &history,
        gen_params: &params,
        data_dir: None,
        gemini_uris: &empty,
        options: &default_opts,
    });
    assert!(oai_fb.as_ref().is_some_and(|w| {
        w.dialect == ProviderDialect::CustomOpenAi
            && w.url == "https://gateway.example/v1/chat/completions"
    }));
    let official_fb = build_stream_fallback_request_full(&StreamFallbackInput {
        dialect: ProviderDialect::OpenAi,
        base: "https://api.openai.com/v1",
        model: "m",
        system_prompt: "",
        history: &history,
        gen_params: &params,
        data_dir: None,
        gemini_uris: &empty,
        options: &default_opts,
    });
    assert!(official_fb.is_none());
}

#[test]
fn cached_caps_openai_and_compat_stay_zero_dom_json_bytes() {
    let history = crate::test_support::user_turn("hi");
    let params = GenerationParams {
        temperature_milli: Some(700),
        top_p_milli: Some(900),
        max_output_tokens: Some(1_024),
        reasoning_effort: ReasoningEffort::High,
    };
    let oai_opts = StreamRequestOptions {
        service_tier: ServiceTier::Priority,
        cached_caps: vec![
            CachedCapability::NoSamplingWithThinking,
            CachedCapability::NoReasoning,
            CachedCapability::NoServiceTier,
        ],
        ..StreamRequestOptions::default()
    };
    let oai_req = build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "m",
        "",
        &history,
        params.clone(),
        false,
        None,
        &HashMap::new(),
        &oai_opts,
    );
    assert!(matches!(oai_req.body, Some(WireBody::JsonBytes(_))));
    let oai = oai_req.body_value();
    assert!(oai.get("temperature").is_none());
    assert!(oai.get("top_p").is_none());
    assert!(oai.get("reasoning").is_none());
    assert!(oai.get("service_tier").is_none());
    assert_eq!(oai.get("max_output_tokens"), Some(&json!(1_024)));

    let compat_opts = StreamRequestOptions {
        cached_caps: vec![
            CachedCapability::NoStreamOptions,
            CachedCapability::UseMaxCompletionTokens,
            CachedCapability::NoSamplingWithThinking,
            CachedCapability::NoReasoning,
        ],
        ..StreamRequestOptions::default()
    };
    let compat_req = build_stream_request_full(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
        "m",
        "",
        &history,
        params.clone(),
        false,
        None,
        &HashMap::new(),
        &compat_opts,
    );
    assert!(matches!(compat_req.body, Some(WireBody::JsonBytes(_))));
    let compat = compat_req.body_value();
    assert!(compat.get("stream_options").is_none());
    assert!(compat.get("max_tokens").is_none());
    assert_eq!(compat.get("max_completion_tokens"), Some(&json!(1_024)));
    assert!(compat.get("temperature").is_none());
    assert!(compat.get("top_p").is_none());
    assert!(compat.get("reasoning_effort").is_none());

    let mut extra = serde_json::Map::new();
    extra.insert("store".to_owned(), Value::Bool(true));
    extra.insert("custom_flag".to_owned(), Value::Bool(true));
    let extra_opts = StreamRequestOptions {
        extra_body_fields: Some(extra),
        cached_caps: vec![CachedCapability::NoStreamOptions],
        ..StreamRequestOptions::default()
    };
    let extra_req = build_stream_request_full(
        ProviderDialect::CustomOpenAi,
        "https://openrouter.ai/api/v1",
        "m",
        "",
        &history,
        params,
        false,
        None,
        &HashMap::new(),
        &extra_opts,
    );
    assert!(matches!(extra_req.body, Some(WireBody::JsonValue(_))));
    let extra_body = extra_req.body_value();
    assert_eq!(extra_body.get("custom_flag"), Some(&Value::Bool(true)));
    assert_eq!(extra_body.get("store"), Some(&Value::Bool(false)));
    assert_eq!(at(&extra_body, "/provider/zdr"), &Value::Bool(true));
    assert!(extra_body.get("stream_options").is_none());
}

#[test]
fn cached_caps_anthropic_stay_zero_dom_json_bytes() {
    let history = crate::test_support::user_turn("hi");
    let high = GenerationParams {
        temperature_milli: Some(700),
        top_p_milli: Some(900),
        reasoning_effort: ReasoningEffort::High,
        ..GenerationParams::default()
    };
    let no_display_opts = StreamRequestOptions {
        cached_caps: vec![
            CachedCapability::NoAnthropicThinkingDisplay,
            CachedCapability::NoAnthropicTopLevelCache,
        ],
        ..StreamRequestOptions::default()
    };
    let no_display_req = build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        high.clone(),
        false,
        None,
        &HashMap::new(),
        &no_display_opts,
    );
    assert!(matches!(no_display_req.body, Some(WireBody::JsonBytes(_))));
    let no_display = no_display_req.body_value();
    assert_eq!(at(&no_display, "/thinking"), &json!({"type": "adaptive"}));
    assert!(no_display.get("cache_control").is_none());
    assert_eq!(
        at(&no_display, "/messages/0/content/0/cache_control"),
        &json!({"type": "ephemeral"})
    );

    let no_adaptive_opts = StreamRequestOptions {
        cached_caps: vec![CachedCapability::NoAnthropicAdaptiveThinking],
        ..StreamRequestOptions::default()
    };
    let no_adaptive_req = build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        high.clone(),
        false,
        None,
        &HashMap::new(),
        &no_adaptive_opts,
    );
    assert!(matches!(no_adaptive_req.body, Some(WireBody::JsonBytes(_))));
    assert_eq!(
        at(&no_adaptive_req.body_value(), "/thinking"),
        &json!({"type": "enabled", "budget_tokens": 8_192})
    );

    let stripped_opts = StreamRequestOptions {
        service_tier: ServiceTier::Fast,
        cached_caps: vec![
            CachedCapability::NoReasoning,
            CachedCapability::NoSamplingWithThinking,
            CachedCapability::NoServiceTier,
        ],
        ..StreamRequestOptions::default()
    };
    let stripped_req = build_stream_request_full(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        "m",
        "",
        &history,
        high,
        false,
        None,
        &HashMap::new(),
        &stripped_opts,
    );
    assert!(matches!(stripped_req.body, Some(WireBody::JsonBytes(_))));
    let stripped = stripped_req.body_value();
    assert!(stripped.get("thinking").is_none());
    assert!(stripped.get("output_config").is_none());
    assert!(stripped.get("temperature").is_none());
    assert!(stripped.get("top_p").is_none());
    assert!(stripped.get("service_tier").is_none());
    assert!(stripped.get("speed").is_none());
}

#[test]
fn cached_caps_gemini_interactions_and_gc_stay_zero_dom_json_bytes() {
    let history = crate::test_support::user_turn("hi");
    let params = GenerationParams {
        temperature_milli: Some(600),
        top_p_milli: Some(850),
        reasoning_effort: ReasoningEffort::High,
        ..GenerationParams::default()
    };
    let turn_opts = StreamRequestOptions {
        service_tier: ServiceTier::Priority,
        cached_caps: vec![
            CachedCapability::GeminiTurnList,
            CachedCapability::GeminiThinkingBudget,
            CachedCapability::NoSamplingWithThinking,
            CachedCapability::NoServiceTier,
            CachedCapability::NoGeminiApiRevision,
        ],
        ..StreamRequestOptions::default()
    };
    let inter_req = build_stream_request_full(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        params.clone(),
        false,
        None,
        &HashMap::new(),
        &turn_opts,
    );
    assert!(matches!(inter_req.body, Some(WireBody::JsonBytes(_))));
    assert!(inter_req.headers.get("Api-Revision").is_none());
    let inter = inter_req.body_value();
    assert_eq!(at(&inter, "/input/0/role"), "user");
    assert_eq!(at(&inter, "/generation_config/thinking_budget"), 24_576);
    assert!(inter.pointer("/generation_config/thinking_level").is_none());
    assert!(inter.pointer("/generation_config/temperature").is_none());
    assert!(inter.pointer("/generation_config/top_p").is_none());
    assert!(inter.get("service_tier").is_none());

    let step_opts = StreamRequestOptions {
        cached_caps: vec![
            CachedCapability::GeminiStepList,
            CachedCapability::NoReasoning,
        ],
        ..StreamRequestOptions::default()
    };
    let step_req = build_stream_request_full(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "m",
        "",
        &history,
        params,
        false,
        None,
        &HashMap::new(),
        &step_opts,
    );
    assert!(matches!(step_req.body, Some(WireBody::JsonBytes(_))));
    let step_body = step_req.body_value();
    assert_eq!(at(&step_body, "/input/0/type"), "user_input");
    assert!(
        step_body
            .pointer("/generation_config/thinking_summaries")
            .is_none()
    );

    let low_params = GenerationParams {
        temperature_milli: Some(600),
        reasoning_effort: ReasoningEffort::Low,
        ..GenerationParams::default()
    };
    let gc_req = build_stream_fallback_request_full(&StreamFallbackInput {
        dialect: ProviderDialect::GoogleGemini,
        base: "https://generativelanguage.googleapis.com",
        model: "m",
        system_prompt: "",
        history: &history,
        gen_params: &low_params,
        data_dir: None,
        gemini_uris: &HashMap::new(),
        options: &turn_opts,
    });
    assert!(matches!(
        gc_req.as_ref().and_then(|r| r.body.as_ref()),
        Some(WireBody::JsonBytes(_))
    ));
    let gc = gc_req.map_or(Value::Null, |r| r.body_value());
    assert_eq!(
        at(&gc, "/generationConfig/thinkingConfig/thinkingBudget"),
        1_024
    );
    assert!(
        gc.pointer("/generationConfig/thinkingConfig/thinkingLevel")
            .is_none()
    );
    assert!(gc.pointer("/generationConfig/temperature").is_none());
    assert!(gc.get("serviceTier").is_none());
}

#[test]
fn extra_body_fields_merge_promotes_json_bytes_across_all_dialects() {
    let history = crate::test_support::user_turn("hi");
    let params = GenerationParams::default();
    let mut extra = serde_json::Map::new();
    extra.insert("custom_nested".to_owned(), json!({"flag": true, "n": 3}));
    let opts = StreamRequestOptions {
        extra_body_fields: Some(extra),
        ..StreamRequestOptions::default()
    };

    let primary_cases = [
        (ProviderDialect::Anthropic, "https://api.anthropic.com/v1"),
        (ProviderDialect::OpenAi, "https://api.openai.com/v1"),
        (
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
        ),
        (
            ProviderDialect::CustomOpenAi,
            "https://openrouter.ai/api/v1",
        ),
    ];
    for (dialect, base) in primary_cases {
        let req = build_stream_request_full(
            dialect,
            base,
            "test-chat-model",
            "",
            &history,
            params.clone(),
            false,
            None,
            &HashMap::new(),
            &opts,
        );
        assert!(matches!(req.body, Some(WireBody::JsonValue(_))));
        let body = req.body_value();
        assert_eq!(at(&body, "/custom_nested/flag"), &Value::Bool(true));
        assert_eq!(at(&body, "/custom_nested/n"), &json!(3));
    }

    let gc_req = build_stream_fallback_request_full(&StreamFallbackInput {
        dialect: ProviderDialect::GoogleGemini,
        base: "https://generativelanguage.googleapis.com",
        model: "test-chat-model",
        system_prompt: "",
        history: &history,
        gen_params: &params,
        data_dir: None,
        gemini_uris: &HashMap::new(),
        options: &opts,
    });
    assert!(matches!(
        gc_req.as_ref().and_then(|r| r.body.as_ref()),
        Some(WireBody::JsonValue(_))
    ));
    let gc = gc_req.map_or(Value::Null, |r| r.body_value());
    assert_eq!(at(&gc, "/custom_nested/flag"), &Value::Bool(true));
    assert_eq!(at(&gc, "/custom_nested/n"), &json!(3));
}

#[test]
fn verified_protocol_date_enforces_real_calendar_and_leap_years() {
    assert!(is_verified_protocol_date("2024-02-29"));
    assert!(is_verified_protocol_date("2023-06-01"));
    assert!(!is_verified_protocol_date("2025-02-29"));
    assert!(!is_verified_protocol_date("2025-02-31"));
    assert!(!is_verified_protocol_date("2025-04-31"));
    assert!(!is_verified_protocol_date("2099-01-01"));
    assert!(!is_verified_protocol_date("2024-13-01"));
    assert!(!is_verified_protocol_date("2024-00-10"));
}

#[test]
fn endpoint_path_joining_normalizes_slashes_and_unknown_dialect_has_no_fallback() {
    let history = crate::test_support::user_turn("hi");
    let opts = StreamRequestOptions {
        endpoint_path: Some("responses"),
        ..StreamRequestOptions::default()
    };
    let req = build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1/",
        "test-chat-model",
        "",
        &history,
        GenerationParams::default(),
        false,
        None,
        &HashMap::new(),
        &opts,
    );
    assert_eq!(req.url, "https://api.openai.com/v1/responses");
    assert!(!has_legacy_fallback(
        ProviderDialect::Unknown,
        "https://example.com",
        &StreamRequestOptions::default()
    ));
    assert!(
        build_stream_fallback_request(
            ProviderDialect::Unknown,
            "https://example.com",
            "test-chat-model",
            "",
            &history,
            &GenerationParams::default(),
            false,
        )
        .is_none()
    );
}
