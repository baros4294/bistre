use std::time::Duration;

use bistre_protocol::token_count_wire::ExactTokenCountCache;
use bistre_protocol::{
    GenerationParams, MoneyMicros, NodeRecord, NodeRole, ProviderDialect, ProviderPatch,
    ProviderProfile, ReasoningEffort, ThreadMode, ThreadPatch,
};
use serde_json::{Value, json};

use super::{count_exact_input_tokens, count_exact_input_tokens_with_timeout};
use crate::credentials::KeyRing;
use crate::providers::StreamRequestOptions;
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_node(content: &str) -> NodeRecord {
    NodeRecord {
        id: "n1".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: content.to_owned(),
        provider_meta_json: None,
        created_at_ms: 1_700_000_000_000,
    }
}

fn sample_provider(dialect: ProviderDialect, base_url: String) -> ProviderProfile {
    ProviderProfile {
        id: format!("prov-{}", dialect.as_str()),
        name: "Mock".to_owned(),
        dialect,
        base_url,
        default_model: "test-chat-model".to_owned(),
        is_enabled: true,
        has_api_key: true,
        key_hint: "••••1234".to_owned(),
        is_builtin: false,
        icon_slug: String::new(),
        custom_icon_path: String::new(),
        use_server_state_cache: false,
        created_at_ms: 0,
        updated_at_ms: 0,
    }
}

fn json_ok(body: &Value) -> Scripted {
    Scripted::json(200, body)
}

#[tokio::test]
async fn anthropic_count_tokens_sends_official_payload_headers_caches_hit() -> TestResult {
    let server = MockServer::start(vec![json_ok(&json!({ "input_tokens": 412 }))]).await?;
    let client = bistre_platform::http_clients::provider_client()?;
    let cache = ExactTokenCountCache::default();
    let provider = sample_provider(ProviderDialect::Anthropic, format!("{}/v1", server.base()));
    let keys = KeyRing::from_vault_text("sk-ant-test-key");
    let history = vec![sample_node("Explain zero-copy parsing in Rust.")];
    let tools = vec![crate::WireTool::anthropic(
        "read_file",
        "Read a workspace file.",
        crate::WireSchema::from_value(
            &json!({ "type": "object", "properties": { "path": { "type": "string" } } }),
        ),
    )];
    let opts = StreamRequestOptions {
        tools_wire: Some(&tools),
        ..StreamRequestOptions::default()
    };
    let gen_params = GenerationParams {
        reasoning_effort: ReasoningEffort::High,
        ..GenerationParams::default()
    };

    let first = count_exact_input_tokens(
        &client,
        &cache,
        &provider,
        &keys,
        "test-reasoning-model",
        "You are a concise Rust assistant.",
        &history,
        &gen_params,
        None,
        &opts,
    )
    .await;
    let second = count_exact_input_tokens(
        &client,
        &cache,
        &provider,
        &keys,
        "test-reasoning-model",
        "You are a concise Rust assistant.",
        &history,
        &gen_params,
        None,
        &opts,
    )
    .await;
    assert_eq!(first, Some(412));
    assert_eq!(second, Some(412));

    let seen = server.finish().await;
    assert_eq!(seen.len(), 1, "second call must hit ExactTokenCountCache");
    let req = seen.first().ok_or("missing request")?;
    assert_eq!(req.method, "POST");
    assert_eq!(req.path, "/v1/messages/count_tokens");
    assert_eq!(req.header("x-api-key"), Some("sk-ant-test-key"));
    assert!(req.header("anthropic-version").is_some());
    let body: Value = req.body_json()?;
    assert_eq!(body.get("model"), Some(&json!("test-reasoning-model")));
    assert!(body.get("system").is_some());
    assert!(body.get("tools").is_some());
    assert!(body.get("thinking").is_some());
    assert!(body.get("messages").is_some());
    assert!(body.get("stream").is_none());
    assert!(body.get("max_tokens").is_none());
    Ok(())
}

#[tokio::test]
async fn gemini_count_tokens_sends_generate_content_request_parses() -> TestResult {
    let server = MockServer::start(vec![json_ok(&json!({ "totalTokens": 789 }))]).await?;
    let client = bistre_platform::http_clients::provider_client()?;
    let cache = ExactTokenCountCache::default();
    let provider = sample_provider(ProviderDialect::GoogleGemini, server.base().to_owned());
    let keys = KeyRing::from_vault_text("AIza-test-key");
    let history = vec![sample_node("Summarize this document.")];
    let tools = vec![crate::WireTool::openai(
        "search_files",
        "Search workspace files.",
        crate::WireSchema::from_value(
            &json!({ "type": "object", "properties": { "q": { "type": "string" } } }),
        ),
    )];
    let opts = StreamRequestOptions {
        tools_wire: Some(&tools),
        ..StreamRequestOptions::default()
    };

    let count = count_exact_input_tokens(
        &client,
        &cache,
        &provider,
        &keys,
        "models/test-chat-model",
        "Follow workspace rules.",
        &history,
        &GenerationParams::default(),
        None,
        &opts,
    )
    .await;
    assert_eq!(count, Some(789));

    let seen = server.finish().await;
    assert_eq!(seen.len(), 1);
    let req = seen.first().ok_or("missing request")?;
    assert_eq!(req.method, "POST");
    assert_eq!(req.path, "/v1beta/models/test-chat-model:countTokens");
    assert_eq!(req.header("x-goog-api-key"), Some("AIza-test-key"));
    let body: Value = req.body_json()?;
    let inner = body
        .get("generateContentRequest")
        .ok_or("missing generateContentRequest")?;
    assert_eq!(inner.get("model"), Some(&json!("models/test-chat-model")));
    assert!(inner.get("systemInstruction").is_some());
    assert!(inner.get("tools").is_some());
    assert!(inner.get("contents").is_some());
    Ok(())
}

#[tokio::test]
async fn openai_responses_input_tokens_sends_bearer_auth_parses_count() -> TestResult {
    let server = MockServer::start(vec![json_ok(&json!({
        "object": "response.input_tokens",
        "input_tokens": 1024
    }))])
    .await?;
    let client = bistre_platform::http_clients::provider_client()?;
    let cache = ExactTokenCountCache::default();
    let provider = sample_provider(ProviderDialect::OpenAi, format!("{}/v1", server.base()));
    let keys = KeyRing::from_vault_text("sk-oai-test-key");
    let history = vec![sample_node("Write a unit test.")];
    let tools = vec![crate::WireTool::openai(
        "run_tests",
        "",
        crate::WireSchema::default_object(),
    )];
    let opts = StreamRequestOptions {
        tools_wire: Some(&tools),
        ..StreamRequestOptions::default()
    };
    let gen_params = GenerationParams {
        reasoning_effort: ReasoningEffort::Medium,
        ..GenerationParams::default()
    };

    let count = count_exact_input_tokens(
        &client,
        &cache,
        &provider,
        &keys,
        "test-reasoning-model",
        "Prefer pure Rust.",
        &history,
        &gen_params,
        None,
        &opts,
    )
    .await;
    assert_eq!(count, Some(1024));

    let seen = server.finish().await;
    assert_eq!(seen.len(), 1);
    let req = seen.first().ok_or("missing request")?;
    assert_eq!(req.method, "POST");
    assert_eq!(req.path, "/v1/responses/input_tokens");
    assert_eq!(req.header("authorization"), Some("Bearer sk-oai-test-key"));
    let body: Value = req.body_json()?;
    assert_eq!(body.get("model"), Some(&json!("test-reasoning-model")));
    assert!(body.get("input").is_some());
    assert!(body.get("tools").is_some());
    assert!(body.get("reasoning").is_some());
    assert!(body.get("stream").is_none());
    assert!(body.get("store").is_none());
    assert!(body.get("max_output_tokens").is_none());
    Ok(())
}

#[tokio::test]
async fn falls_back_gracefully_http_error_timeout_unauthenticated_custom() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::json(500, &json!({ "error": "server_error" })),
        Scripted::hang(),
    ])
    .await?;
    let client = bistre_platform::http_clients::provider_client()?;
    let cache = ExactTokenCountCache::default();
    let provider = sample_provider(ProviderDialect::OpenAi, format!("{}/v1", server.base()));
    let keys = KeyRing::from_vault_text("sk-test");
    let history = vec![sample_node("hello")];
    let opts = StreamRequestOptions::default();

    // HTTP 500 -> graceful None fallback.
    let err_res = count_exact_input_tokens(
        &client,
        &cache,
        &provider,
        &keys,
        "test-chat-model",
        "",
        &history,
        &GenerationParams::default(),
        None,
        &opts,
    )
    .await;
    assert_eq!(err_res, None);

    // Timeout -> graceful None fallback.
    let timeout_res = count_exact_input_tokens_with_timeout(
        &client,
        &cache,
        &provider,
        &keys,
        "test-chat-model",
        "",
        &history,
        &GenerationParams::default(),
        None,
        &opts,
        Duration::from_millis(40),
    )
    .await;
    assert_eq!(timeout_res, None);

    // Unauthenticated remote provider -> short-circuits with zero HTTP calls.
    let remote = sample_provider(
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1".to_owned(),
    );
    let unauth = count_exact_input_tokens(
        &client,
        &cache,
        &remote,
        &KeyRing::default(),
        "test-chat-model",
        "",
        &history,
        &GenerationParams::default(),
        None,
        &opts,
    )
    .await;
    assert_eq!(unauth, None);

    // CustomOpenAi -> short-circuits with zero HTTP calls.
    let custom = sample_provider(
        ProviderDialect::CustomOpenAi,
        format!("{}/v1", server.base()),
    );
    let custom_res = count_exact_input_tokens(
        &client,
        &cache,
        &custom,
        &keys,
        "test-local-model",
        "",
        &history,
        &GenerationParams::default(),
        None,
        &opts,
    )
    .await;
    assert_eq!(custom_res, None);
    assert!(cache.is_empty());
    let _seen = server.finish().await;
    Ok(())
}

#[tokio::test]
async fn engine_context_breakdown_uses_exact_provider_count_caches() -> TestResult {
    let server = MockServer::start(vec![
        json_ok(&json!({ "input_tokens": 2500 })),
        json_ok(&json!({ "input_tokens": 2600 })),
    ])
    .await?;
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let provider = engine
        .create_provider(
            "AnthropicMock".to_owned(),
            ProviderDialect::Anthropic,
            format!("{}/v1", server.base()),
            "test-chat-model".to_owned(),
            String::new(),
            String::new(),
            Some("sk-ant-key".to_owned()),
        )
        .await?;
    engine
        .pricing()
        .publish(vec![crate::registry::CatalogEntry {
            namespace: None,
            id: "test-chat-model".to_owned(),
            rates: crate::registry::ModelRates {
                input_per_mtok: 2_000_000,
                context_tokens: Some(128_000),
                ..crate::registry::ModelRates::default()
            },
            extras: crate::registry::ModelExtras::default(),
        }]);
    let thread = engine
        .create_thread(None, "Exact".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    let user = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "Count my exact tokens".to_owned(),
            None,
        )
        .await?;

    let first = engine
        .context_breakdown(thread.id.clone(), user.id.clone(), "draft note".to_owned())
        .await?;
    assert!(first.exact_tokens);
    assert_eq!(first.total_sent(), 2500);
    assert_eq!(
        first.estimated_request_cost_micros,
        Some(MoneyMicros::from_micros(5_000))
    );

    // Repeated call with identical branch + draft hits exact_token_cache (no second HTTP call).
    let second = engine
        .context_breakdown(thread.id.clone(), user.id.clone(), "draft note".to_owned())
        .await?;
    assert_eq!(second, first);

    // Updating provider invalidates exact_token_cache and fetches fresh count.
    engine
        .update_provider(
            provider.id.clone(),
            ProviderPatch {
                name: Some("AnthropicMockUpdated".to_owned()),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let third = engine
        .context_breakdown(thread.id.clone(), user.id.clone(), "draft note".to_owned())
        .await?;
    assert!(third.exact_tokens);
    assert_eq!(third.total_sent(), 2600);

    let seen = server.finish().await;
    assert_eq!(seen.len(), 2);
    Ok(())
}
