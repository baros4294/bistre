use bistre_protocol::{MoneyMicros, ReasoningEffort};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tempfile::tempdir;

use super::model_override::OutputKind;
use super::parse::{parse_custom_dialect, parse_endpoint_path, parse_thread_spend_limit};
use super::*;
use crate::registry::{Modality, ModalitySet};

/// A Custom provider speaks the API format chosen in Advanced; a built-in provider keeps
/// its own. Only a plain path is taken as the endpoint path.
#[test]
fn a_custom_provider_speaks_its_chosen_format() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;
    storage.set_kv_meta(
        "provider.adv:custom".to_owned(),
        r#"{"customDialect":"anthropic_messages","endpointPathOverride":"/gw/v1/messages","authHeaderMode":"bearer_only"}"#.to_owned(),
    )?;
    let adv = load_provider_advanced(&storage, "custom");
    let mut custom = crate::test_support::provider(
        bistre_protocol::ProviderDialect::CustomOpenAi,
        "https://gw.example/v1",
    );
    custom.id = "custom".to_owned();
    assert_eq!(
        adv.speaking(&custom).dialect,
        bistre_protocol::ProviderDialect::Anthropic
    );
    let builtin = crate::test_support::provider(
        bistre_protocol::ProviderDialect::OpenAi,
        "https://api.example/v1",
    );
    assert_eq!(adv.speaking(&builtin).dialect, builtin.dialect);
    assert_eq!(adv.endpoint_path.as_deref(), Some("/gw/v1/messages"));
    assert_eq!(adv.auth_mode, AuthMode::Bearer);
    for bad in [
        "https://evil.example/x",
        "/a?b=1",
        "/../x",
        "x/y",
        "/a b",
        "//host/x",
    ] {
        assert_eq!(parse_endpoint_path(bad), None, "{bad}");
    }
    Ok(())
}

/// One decision: Private requests never store, whatever the provider allows.
#[test]
fn private_requests_never_store_and_the_provider_switch_does() {
    assert!(!stores_on_server(true, true));
    assert!(!stores_on_server(false, false));
    assert!(stores_on_server(false, true));
}

#[test]
fn loads_provider_advanced_overrides_and_thread_spend_limit()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

    storage.set_kv_meta(
        "provider.adv:openai".to_owned(),
        r#"{"useStatefulChaining":true,"anthropicCache1h":true}"#.to_owned(),
    )?;
    let adv = load_provider_advanced(&storage, "openai");
    assert!(adv.use_stateful_chaining);
    assert!(adv.anthropic_cache_1h);

    storage.set_kv_meta(
        "provider.overrides:openai".to_owned(),
        r#"{"headers_json":"{\"X-Custom\":\"yes\"}","body_json":"{\"seed\":42}"}"#.to_owned(),
    )?;
    let ov = load_provider_overrides(&storage, "openai")?;
    assert_eq!(
        ov.headers
            .iter()
            .map(|h| h.name().as_str())
            .collect::<Vec<_>>(),
        ["x-custom"]
    );
    assert_eq!(
        ov.body_fields
            .as_ref()
            .and_then(|m| m.get("seed"))
            .and_then(Value::as_i64),
        Some(42)
    );

    storage.set_kv_meta("thread_spend_limit:t1".to_owned(), "500000".to_owned())?;
    assert_eq!(
        load_thread_spend_limit(&storage, "t1")?,
        Some(MoneyMicros(500_000))
    );
    for bad in ["5 dollars", "-1", "1.5"] {
        storage.set_kv_meta("thread_spend_limit:t1".to_owned(), bad.to_owned())?;
        assert_eq!(
            load_thread_spend_limit(&storage, "t1")
                .err()
                .and_then(|e| e.detail_code),
            Some("thread_spend_limit_malformed".to_owned()),
            "{bad}"
        );
    }
    storage.set_kv_meta("thread_spend_limit:t1".to_owned(), String::new())?;
    assert_eq!(load_thread_spend_limit(&storage, "t1")?, None);

    storage.set_kv_meta(
        "settings.default_models".to_owned(),
        r#"{"sttProviderId":"openai","sttModelId":"test-stt-model"}"#.to_owned(),
    )?;
    let dm = load_default_models(&storage);
    assert_eq!(dm.stt_provider_id, "openai");
    assert_eq!(dm.stt_model_id, "test-stt-model");
    Ok(())
}

/// Per-model overrides replace registry limits and prices (including reasoning and cache
/// tiers) using exact integer micro-USD math, and keep an unpriced model fail-closed when
/// only limits were overridden.
#[test]
fn model_overrides_feed_limits_and_wallet_rates_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;
    storage.set_kv_meta(
        "provider.adv:p1".to_owned(),
        serde_json::json!({
            "defaultThinkingEffort": "xhigh",
            "modelOverrides": {
                "limits-only": {
                    "contextLimit": 32_000,
                    "maxOutputTokens": 2048
                },
                "custom-priced": {
                    "contextLimit": 64_000,
                    "maxOutputTokens": 4096,
                    "inputPerMillion": "2.50",
                    "outputPerMillion": "10.00",
                    "cacheReadPerMillion": "0.50",
                    "cacheWritePerMillion": "3.00",
                    "cacheWriteLongPerMillion": "5.00",
                    "reasoningPerMillion": "20.00"
                }
            }
        })
        .to_string(),
    )?;
    let adv = load_provider_advanced(&storage, "p1");
    assert_eq!(adv.default_thinking_effort, ReasoningEffort::ExtraHigh);
    assert_eq!(adv.context_tokens("limits-only", None), Some(32_000));
    assert_eq!(adv.max_output_tokens("limits-only"), Some(2048));
    assert_eq!(adv.resolve_rates("limits-only", None), None);

    let rates = adv
        .resolve_rates("custom-priced", None)
        .ok_or("missing rates")?;
    assert_eq!(rates.input_per_mtok, 2_500_000);
    assert_eq!(rates.output_per_mtok, 10_000_000);
    assert_eq!(rates.cached_input_per_mtok, Some(500_000));
    assert_eq!(rates.cache_write_per_mtok, Some(3_000_000));
    assert_eq!(rates.cache_write_1h_per_mtok, Some(5_000_000));
    assert_eq!(rates.reasoning_per_mtok, Some(20_000_000));
    let usage = bistre_protocol::UsageMetrics {
        input_tokens: 1_000_000,
        output_tokens: 1_000_000,
        reasoning_tokens: 500_000,
        ..bistre_protocol::UsageMetrics::default()
    };
    let cost = rates
        .cost_for_dialect(bistre_protocol::ProviderDialect::GoogleGemini, &usage)
        .map(MoneyMicros::as_micros);
    assert_eq!(cost, Some(22_500_000));
    Ok(())
}

#[test]
fn provider_advanced_handles_aliases_and_malformed_fields() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

    storage.set_kv_meta(
        "provider.adv:snake".to_owned(),
        r#"{"allow_insecure_http":true}"#.to_owned(),
    )?;
    assert!(load_provider_advanced(&storage, "snake").allow_insecure_http);

    storage.set_kv_meta(
        "provider.adv:both".to_owned(),
        r#"{"allowInsecureHttp":false,"allow_insecure_http":true}"#.to_owned(),
    )?;
    assert!(!load_provider_advanced(&storage, "both").allow_insecure_http);

    storage.set_kv_meta(
        "provider.adv:malformed".to_owned(),
        r#"{
            "useStatefulChaining": "yes",
            "useLegacyFallback": 123,
            "enableServerCompaction": null,
            "customDialect": 42,
            "modelOverrides": {
                "   ": {"contextLimit": 1000},
                "not-object": "bad",
                "null-entry": null,
                "arr-entry": [1, 2],
                " good-model ": {
                    "contextLimit": 0,
                    "maxOutputTokens": 4096,
                    "inputPerMillion": 123,
                    "outputKind": "image"
                }
            }
        }"#
        .to_owned(),
    )?;
    let adv = load_provider_advanced(&storage, "malformed");
    assert!(!adv.use_stateful_chaining);
    assert!(adv.use_legacy_fallback);
    assert!(adv.enable_server_compaction);
    assert_eq!(adv.custom_dialect, None);
    assert_eq!(adv.model_overrides.len(), 1);
    let good = adv
        .model_overrides
        .get("good-model")
        .ok_or("missing good-model")?;
    assert_eq!(good.context_tokens, None);
    assert_eq!(good.max_output_tokens, Some(4096));
    assert_eq!(good.input_per_mtok, None);
    assert_eq!(
        good.output_modalities,
        Some(ModalitySet::of(&[Modality::Image]))
    );

    storage.set_kv_meta("provider.adv:nonobj".to_owned(), "[1, 2, 3]".to_owned())?;
    assert!(load_provider_advanced(&storage, "nonobj").use_legacy_fallback);
    Ok(())
}

#[test]
fn provider_overrides_round_trip_origin_drop_and_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

    save_provider_overrides(
        &storage,
        "p1",
        "https://api.one.example/v1",
        r#" {"X-Tenant":"alpha"} "#,
        r#" {"seed":7} "#,
    )?;
    let loaded = load_provider_overrides(&storage, "p1")?;
    assert_eq!(loaded.headers.len(), 1);
    assert_eq!(
        loaded
            .body_fields
            .as_ref()
            .and_then(|m| m.get("seed"))
            .and_then(Value::as_i64),
        Some(7)
    );

    assert!(!drop_headers_if_origin_changed(
        &storage,
        "p1",
        "https://api.one.example/v2"
    )?);
    assert!(drop_headers_if_origin_changed(
        &storage,
        "p1",
        "https://api.two.example/v1"
    )?);
    let after_drop = load_provider_overrides(&storage, "p1")?;
    assert_eq!(after_drop.headers.len(), 0);
    assert_eq!(
        after_drop
            .body_fields
            .as_ref()
            .and_then(|m| m.get("seed"))
            .and_then(Value::as_i64),
        Some(7)
    );
    assert!(!drop_headers_if_origin_changed(
        &storage,
        "p1",
        "https://api.three.example/v1"
    )?);

    storage.set_kv_meta("provider.overrides:bad".to_owned(), "{not json".to_owned())?;
    assert_eq!(
        load_provider_overrides(&storage, "bad")
            .err()
            .and_then(|e| e.detail_code),
        Some("overrides_unreadable".to_owned())
    );
    assert!(!drop_headers_if_origin_changed(
        &storage,
        "bad",
        "https://api.two.example/v1"
    )?);
    Ok(())
}

#[test]
fn preference_validation_rejects_control_chars_oversized_paths_and_invalid_caps()
-> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(
        OutputKind::parse(" TEXT_IMAGE ").map(OutputKind::to_modality_set),
        Some(ModalitySet::of(&[Modality::Text, Modality::Image]))
    );
    assert_eq!(
        OutputKind::parse("embeddings").map(OutputKind::to_modality_set),
        Some(ModalitySet::of(&[Modality::Embedding]))
    );
    assert_eq!(OutputKind::parse("unknown_kind"), None);

    assert_eq!(AuthMode::parse(" bearer_only "), AuthMode::Bearer);
    assert_eq!(AuthMode::parse("query_param"), AuthMode::Query);
    assert_eq!(AuthMode::parse("invalid_mode"), AuthMode::Native);

    assert_eq!(
        parse_custom_dialect(" gemini_interactions "),
        Some(bistre_protocol::ProviderDialect::GoogleGemini)
    );
    assert_eq!(parse_custom_dialect("openai_chat"), None);

    let max_ok = format!("/{}", "a".repeat(255));
    let too_long = format!("/{}", "a".repeat(256));
    assert_eq!(parse_endpoint_path(&max_ok), Some(max_ok));
    assert_eq!(parse_endpoint_path(&too_long), None);
    assert_eq!(parse_endpoint_path("/v1/chat\x00"), None);
    assert_eq!(parse_endpoint_path("/v1\\chat"), None);
    assert_eq!(parse_endpoint_path("/user@host/v1"), None);

    assert_eq!(parse_thread_spend_limit(None)?, None);
    assert_eq!(parse_thread_spend_limit(Some("   "))?, None);
    assert_eq!(parse_thread_spend_limit(Some(" 0 "))?, Some(MoneyMicros(0)));
    assert!(parse_thread_spend_limit(Some("-5")).is_err());
    assert!(parse_thread_spend_limit(Some("99999999999999999999999")).is_err());
    Ok(())
}
