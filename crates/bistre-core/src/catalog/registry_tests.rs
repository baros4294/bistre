//! Unit tests for `catalog::registry`.

use std::time::Duration;

use bistre_protocol::{MoneyMicros, ProviderDialect};
use serde_json::{Value, json};

use super::*;

fn parse(doc: &Value) -> Vec<CatalogEntry> {
    parse_openrouter_catalog(doc.to_string().as_bytes())
}

use crate::test_support::provider;

const ANY: &CatalogScope = &CatalogScope::ANY;

#[test]
fn decimal_scaling_is_exact_integer_math() {
    assert_eq!(parse_decimal_scaled("0.000000075", 12), Some(75_000));
    assert_eq!(parse_decimal_scaled("7.5e-8", 12), Some(75_000));
    assert_eq!(parse_decimal_scaled("0.0000025", 12), Some(2_500_000));
    assert_eq!(parse_decimal_scaled("2.5", 6), Some(2_500_000));
    assert_eq!(parse_decimal_scaled("15", 6), Some(15_000_000));
    assert_eq!(parse_decimal_scaled("1e-13", 12), Some(0));
    assert_eq!(parse_decimal_scaled("-1", 6), None);
    assert_eq!(parse_decimal_scaled("abc", 6), None);
}

/// An untrusted exponent can neither overflow the scale math nor spin the loops.
#[test]
fn decimal_scaling_bounds_huge_exponents() {
    assert_eq!(parse_decimal_scaled("1e2147483647", 12), None);
    assert_eq!(parse_decimal_scaled("1e-2147483648", 12), Some(0));
    assert_eq!(parse_decimal_scaled("0e2147483000", 12), Some(0));
    assert_eq!(parse_decimal_scaled("5e-2147483000", 12), Some(0));
    assert_eq!(parse_decimal_scaled("1e40", 12), None);
}

#[test]
fn openrouter_parses_and_earlier_entries_win() {
    let openrouter = json!({"data": [
        {"id": "vendor/model-a", "pricing": {"prompt": "0.000001", "completion": "0.000002", "input_cache_read": "0.0000001"}},
        {"id": "vendor/model-c", "pricing": {"prompt": "0.000003", "completion": "0.000015"}}
    ]});
    let filler = vec![CatalogEntry {
        namespace: None,
        id: "model-a".to_owned(),
        rates: ModelRates {
            input_per_mtok: 9_000_000,
            output_per_mtok: 9_000_000,
            context_tokens: Some(64_000),
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }];

    let registry = PricingRegistry::new();
    registry.publish(parse(&openrouter));
    registry.publish(filler);
    let table = registry.snapshot();

    let a = table.lookup(ANY, "vendor/model-a");
    assert_eq!(
        a.as_ref().map(|r| r.input_per_mtok),
        Some(1_000_000),
        "earlier entry must win on price"
    );
    assert_eq!(a.and_then(|r| r.context_tokens), Some(64_000));
    assert_eq!(
        table.lookup(ANY, "MODEL-A").map(|r| r.output_per_mtok),
        Some(2_000_000)
    );
    assert_eq!(
        table.lookup(ANY, "model-c").map(|r| r.output_per_mtok),
        Some(15_000_000)
    );
    assert!(table.lookup(ANY, "unknown").is_none());
}

/// A reseller's prefixed entry listed before the maker's own must never claim the bare id.
#[test]
fn a_resellers_entry_never_prices_the_makers_model() {
    let entries = vec![
        CatalogEntry {
            namespace: Some("azure".to_owned()),
            id: "azure/eu/model-x".to_owned(),
            rates: ModelRates {
                input_per_mtok: 1_375_000,
                output_per_mtok: 11_000_000,
                context_tokens: Some(128_000),
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
        CatalogEntry {
            namespace: Some("openai".to_owned()),
            id: "model-x".to_owned(),
            rates: ModelRates {
                input_per_mtok: 1_250_000,
                output_per_mtok: 10_000_000,
                context_tokens: Some(272_000),
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
        CatalogEntry {
            namespace: Some("groq".to_owned()),
            id: "groq/model-y".to_owned(),
            rates: ModelRates {
                input_per_mtok: 590_000,
                output_per_mtok: 790_000,
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
    ];
    let mut table = RateTable::default();
    table.merge_gaps(entries);
    let openai = CatalogScope::of(&provider(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
    ));
    let native = table.lookup(&openai, "model-x");
    assert_eq!(native.as_ref().map(|r| r.input_per_mtok), Some(1_250_000));
    assert_eq!(native.and_then(|r| r.context_tokens), Some(272_000));
    assert_eq!(
        table.lookup(ANY, "model-x").map(|r| r.input_per_mtok),
        Some(1_250_000)
    );
    let azure = CatalogScope::of(&provider(
        ProviderDialect::CustomOpenAi,
        "https://my-resource.openai.azure.com/openai",
    ));
    assert_eq!(
        table.lookup(&azure, "eu/model-x").map(|r| r.input_per_mtok),
        Some(1_375_000)
    );
    let groq = CatalogScope::of(&provider(
        ProviderDialect::CustomOpenAi,
        "https://api.groq.com/openai/v1",
    ));
    assert_eq!(
        table.lookup(&groq, "model-y").map(|r| r.input_per_mtok),
        Some(590_000)
    );
    assert_eq!(
        table.lookup(ANY, "model-y").map(|r| r.input_per_mtok),
        Some(590_000)
    );
}

/// The same model costs what the provider serving it charges; a `~vendor/x` alias never
/// becomes the maker's bare id.
#[test]
fn the_serving_provider_prices_its_own_models() {
    let openrouter = json!({"data": [
        {"id": "maker/model-z", "pricing": {"prompt": "0.0000001", "completion": "0.0000002"}},
        {"id": "~maker/fast-latest", "pricing": {"prompt": "0.000009", "completion": "0.000009"}}
    ]});
    let gemini_entries = vec![
        CatalogEntry {
            namespace: Some("gemini".to_owned()),
            id: "gemini/model-z".to_owned(),
            rates: ModelRates {
                input_per_mtok: 0,
                output_per_mtok: 0,
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
        CatalogEntry {
            namespace: Some("gemini".to_owned()),
            id: "gemini/fast-latest".to_owned(),
            rates: ModelRates {
                input_per_mtok: 300_000,
                output_per_mtok: 2_500_000,
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
    ];
    let mut table = RateTable::default();
    table.merge_gaps(parse(&openrouter));
    table.merge_gaps(gemini_entries);
    let gemini = CatalogScope::of(&provider(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
    ));
    let openrouter_scope = CatalogScope::of(&provider(
        ProviderDialect::CustomOpenAi,
        bistre_protocol::dialect::OPENROUTER_BASE_URL,
    ));
    assert_eq!(
        table
            .lookup(&gemini, "models/model-z")
            .map(|r| r.input_per_mtok),
        Some(0)
    );
    assert_eq!(
        table
            .lookup(&openrouter_scope, "maker/model-z")
            .map(|r| r.input_per_mtok),
        Some(100_000)
    );
    assert_eq!(
        table.lookup(ANY, "fast-latest").map(|r| r.input_per_mtok),
        Some(300_000),
        "the moving alias must not claim the bare id"
    );
}

#[test]
fn media_models_carry_their_modalities_and_units() {
    let openrouter = json!({"data": [
        {"id": "maker/painter", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["image"]}, "pricing": {"prompt": "0", "completion": "0"}},
        {"id": "maker/chat-painter", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["image", "text"]}, "pricing": {"prompt": "0.0000003", "completion": "0.0000025"}, "top_provider": {"max_completion_tokens": 32_768}},
        {"id": "maker/filmer", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["video"]}, "pricing": {"prompt": "0", "completion": "0"}},
        {"id": "maker/speaker", "architecture": {"input_modalities": ["text"], "output_modalities": ["speech"]}, "pricing": {"prompt": "0.00002"}, "supported_voices": ["v1", "v2"]},
        {"id": "maker/half-priced-chat", "architecture": {"output_modalities": ["text"]}, "pricing": {"prompt": "0.000001"}}
    ]});
    let mut table = RateTable::default();
    table.merge_gaps(parse(&openrouter));

    let painter = table.lookup(ANY, "maker/painter");
    assert_eq!(painter.as_ref().map(ModelRates::writes_text), Some(false));
    let priced_painter = ModelRates {
        per_image_micros: Some(40_000),
        ..painter.unwrap_or_default()
    };
    assert_eq!(
        priced_painter.image_cost(2).map(MoneyMicros::as_micros),
        Some(80_000)
    );

    let chat_painter = table.lookup(ANY, "maker/chat-painter");
    assert_eq!(
        chat_painter.as_ref().map(ModelRates::writes_text),
        Some(true)
    );
    assert_eq!(
        chat_painter
            .as_ref()
            .and_then(|r| r.output_modalities)
            .map(|m| m.contains(Modality::Image)),
        Some(true)
    );
    assert_eq!(chat_painter.and_then(|r| r.max_output_tokens), Some(32_768));

    let filmer = table.lookup(ANY, "maker/filmer");
    assert_eq!(
        filmer
            .as_ref()
            .and_then(|r| r.output_modalities)
            .map(|m| m.contains(Modality::Video)),
        Some(true)
    );
    let priced_filmer = ModelRates {
        per_video_second_micros: Some(300_000),
        max_video_seconds: Some(12),
        ..filmer.unwrap_or_default()
    };
    assert_eq!(
        priced_filmer
            .video_cost_for(None)
            .map(MoneyMicros::as_micros),
        Some(3_600_000)
    );

    let speaker = table.lookup(ANY, "maker/speaker");
    assert_eq!(
        speaker
            .as_ref()
            .and_then(|r| r.output_modalities)
            .map(|m| m.contains(Modality::Audio)),
        Some(true)
    );
    assert_eq!(table.voice("maker/speaker"), Some("v1"));
    assert_eq!(
        speaker
            .and_then(|r| r.speech_cost(1_000))
            .map(MoneyMicros::as_micros),
        Some(20_000)
    );
    let char_tts = ModelRates {
        per_mchar_micros: Some(15_000_000),
        ..ModelRates::default()
    };
    assert_eq!(
        char_tts.speech_cost(1_000).map(MoneyMicros::as_micros),
        Some(15_000)
    );
    assert!(
        table.lookup(ANY, "maker/half-priced-chat").is_none(),
        "a text model without both token prices is unpriced"
    );
}

#[test]
fn the_catalog_lists_every_output_modality() {
    assert!(OPENROUTER_CATALOG_URL.ends_with("?output_modalities=all"));
}

/// Gemini reports thinking apart from the visible answer and bills both as output
/// (generateContent `thoughtsTokenCount`, Interactions `total_thought_tokens`); `OpenAI`'s
/// `reasoning_tokens` are already inside `output_tokens` and must not count twice.
#[test]
fn gemini_thinking_is_billed_as_output_and_openai_reasoning_is_not_double_counted() {
    use bistre_protocol::{ProviderDialect, UsageMetrics};
    let rates = ModelRates {
        input_per_mtok: 1_000_000,
        output_per_mtok: 10_000_000,
        ..ModelRates::default()
    };
    let usage = UsageMetrics {
        input_tokens: 0,
        output_tokens: 100_000,
        reasoning_tokens: 900_000,
        ..UsageMetrics::default()
    };
    // Gemini: 100k answer + 900k thinking = 1M output tokens = $10.
    assert_eq!(
        rates
            .cost_for_dialect(ProviderDialect::GoogleGemini, &usage)
            .map(MoneyMicros::as_micros),
        Some(10_000_000)
    );
    // OpenAI reports reasoning inside output_tokens: only the 100k output is billed.
    assert_eq!(
        rates
            .cost_for_dialect(ProviderDialect::OpenAi, &usage)
            .map(MoneyMicros::as_micros),
        Some(1_000_000)
    );
}

#[test]
fn cost_bills_cached_input_at_cached_rate() {
    let rates = ModelRates {
        input_per_mtok: 3_000_000,
        output_per_mtok: 15_000_000,
        cached_input_per_mtok: Some(300_000),
        ..ModelRates::default()
    };
    // 1M fresh input = $3, 1M cached = $0.30, 100k output = $1.50.
    let usage = bistre_protocol::UsageMetrics {
        input_tokens: 2_000_000,
        cached_input_tokens: 1_000_000,
        output_tokens: 100_000,
        ..bistre_protocol::UsageMetrics::default()
    };
    let cost = rates.cost_for_dialect(ProviderDialect::OpenAi, &usage);
    assert_eq!(cost.map(MoneyMicros::as_micros), Some(4_800_000));
}

#[tokio::test(start_paused = true)]
async fn waiting_for_an_unknown_model_without_a_sync_returns_immediately() {
    let registry = PricingRegistry::new();
    // Paused clock: any timed wait would advance virtual time by `REGISTRY_MODEL_WAIT`.
    let started = tokio::time::Instant::now();
    assert!(registry.rates_for(ANY, "nothing").await.is_none());
    assert_eq!(started.elapsed(), Duration::ZERO);
}

#[test]
fn price_cache_round_trips_and_ignores_other_formats() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("pricing_cache.json");
    let registry = PricingRegistry::with_cache(path.clone());
    registry.publish(parse(
        &json!({"data": [{"id": "vendor/model-a", "architecture": {"output_modalities": ["image", "text"]}, "supported_voices": ["v"], "pricing": {"prompt": "0.000001", "completion": "0.000002", "input_cache_read": "0.0000001"}}]}),
    ));
    registry.save_cache();

    // A new process loads the cache and treats it as a fresh sync (no download needed).
    let reloaded = PricingRegistry::with_cache(path.clone());
    assert_eq!(
        reloaded
            .snapshot()
            .lookup(ANY, "model-a")
            .map(|r| (r.cached_input_per_mtok, r.output_modalities)),
        Some((
            Some(100_000),
            Some(ModalitySet::of(&[Modality::Text, Modality::Image]))
        ))
    );
    let openrouter_scope = CatalogScope::of(&provider(
        ProviderDialect::CustomOpenAi,
        bistre_protocol::dialect::OPENROUTER_BASE_URL,
    ));
    assert!(
        reloaded
            .snapshot()
            .lookup(&openrouter_scope, "vendor/model-a")
            .is_some()
    );
    assert_eq!(reloaded.snapshot().voice("vendor/model-a"), Some("v"));
    assert!(!reloaded.sync_due());

    // Mutate only `format` (bytes 4..8 of the binary header) so the format guard is tested.
    let mut cached_bytes = std::fs::read(&path)?;
    let format_slot = cached_bytes
        .get_mut(4..8)
        .ok_or("cached binary payload shorter than header")?;
    format_slot.copy_from_slice(&999u32.to_le_bytes());
    bistre_protocol::atomic_write_bytes(&path, &cached_bytes)?;
    let other = PricingRegistry::with_cache(path);
    assert!(other.snapshot().lookup(ANY, "model-a").is_none());
    assert!(other.sync_due());
    Ok(())
}

/// A refresh replaces a known price; a price omitted from the refresh stays.
#[test]
fn a_refresh_replaces_known_prices() {
    let mut old = RateTable::default();
    old.merge_gaps(parse(&json!({"data": [
        {"id": "v/a", "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
        {"id": "v/only-old", "pricing": {"prompt": "0.000003", "completion": "0.000004"}}
    ]})));
    let mut fresh = RateTable::default();
    fresh.merge_gaps(parse(&json!({"data": [
        {"id": "v/a", "pricing": {"prompt": "0.000005", "completion": "0.000006"}}
    ]})));
    let next = old.refreshed_from(&fresh);
    assert_eq!(
        next.lookup(ANY, "a").map(|r| r.input_per_mtok),
        Some(5_000_000)
    );
    assert_eq!(
        next.lookup(ANY, "only-old").map(|r| r.input_per_mtok),
        Some(3_000_000)
    );
}

/// Each model's output limit comes from the catalog and survives the on-disk cache.
#[test]
fn output_limits_come_from_the_registry() -> Result<(), Box<dyn std::error::Error>> {
    let openrouter = json!({"data": [{
        "id": "v/b",
        "context_length": 200_000,
        "top_provider": {"max_completion_tokens": 64_000},
        "pricing": {"prompt": "0.000001", "completion": "0.000002"}
    }]});
    assert_eq!(
        parse(&openrouter)
            .first()
            .and_then(|e| e.rates.max_output_tokens),
        Some(64_000)
    );
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("prices.json");
    let registry = PricingRegistry::with_cache(path.clone());
    registry.publish(parse(&openrouter));
    registry.save_cache();
    let reloaded = PricingRegistry::with_cache(path);
    assert_eq!(
        reloaded
            .snapshot()
            .lookup(ANY, "b")
            .and_then(|r| r.max_output_tokens),
        Some(64_000)
    );
    Ok(())
}

#[test]
fn context_limits_come_from_openrouter_catalog() {
    let openrouter = json!({"data": [
        {"id": "v/a", "context_length": 128_000, "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
        {"id": "v/zero", "context_length": 0, "pricing": {"prompt": "0", "completion": "0"}}
    ]});
    let ctx = |id: &str| {
        parse(&openrouter)
            .into_iter()
            .find(|e| e.id == id)
            .and_then(|e| e.rates.context_tokens)
    };
    assert_eq!(ctx("v/a"), Some(128_000));
    assert_eq!(ctx("v/zero"), None, "0 means unreported");
}

#[test]
fn one_malformed_entry_never_drops_the_rest_of_a_list() {
    let openrouter = json!({"extra_field": 123, "data": [
        "junk",
        {"id": "x/bad", "pricing": "free"},
        {"id": "x/ok", "context_length": "big", "pricing": {"prompt": "0.000001", "completion": {"odd": 1}}},
        {"id": "x/good", "architecture": "odd", "pricing": {"prompt": 1e-6, "completion": "0.000002"}}
    ]});
    let ids: Vec<_> = parse(&openrouter).into_iter().map(|e| e.id).collect();
    assert_eq!(ids, vec!["x/good"]);
    assert_eq!(parse_openrouter_catalog(b"not json"), Vec::new());
    assert_eq!(parse_openrouter_catalog(br#"{"data":"bad"}"#), Vec::new());
    assert_eq!(parse_openrouter_catalog(&[0xff]), Vec::new());
}

#[test]
fn reasoning_capability_comes_from_openrouter_catalog() {
    let openrouter = json!({"data": [
        {"id": "v/think", "supported_parameters": ["reasoning", "tools"], "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
        {"id": "v/plain", "supported_parameters": ["tools"], "pricing": {"prompt": "0.000001", "completion": "0.000002"}}
    ]});
    let flag = |id: &str| {
        parse(&openrouter)
            .into_iter()
            .find(|e| e.id == id)
            .and_then(|e| e.rates.reasoning)
    };
    assert_eq!(flag("v/think"), Some(true));
    assert_eq!(flag("v/plain"), Some(false));

    // A later entry fills a field the earlier one lacked, but never overrides it.
    let registry = PricingRegistry::new();
    registry.publish(parse(
        &json!({"data": [{"id": "x/m", "pricing": {"prompt": "0.000001", "completion": "0.000002"}}]}),
    ));
    registry.publish(vec![CatalogEntry {
        namespace: None,
        id: "m".to_owned(),
        rates: ModelRates {
            input_per_mtok: 9_000_000,
            output_per_mtok: 9_000_000,
            reasoning: Some(true),
            context_tokens: Some(1_000),
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }]);
    let merged = registry.snapshot().lookup(ANY, "x/m");
    assert_eq!(merged.as_ref().map(|r| r.input_per_mtok), Some(1_000_000));
    assert_eq!(merged.as_ref().and_then(|r| r.reasoning), Some(true));
    assert_eq!(merged.and_then(|r| r.context_tokens), Some(1_000));
}

fn anthropic_rates() -> ModelRates {
    ModelRates {
        input_per_mtok: 10_000_000,                // $10 / 1M
        output_per_mtok: 20_000_000,               // $20 / 1M
        cached_input_per_mtok: Some(1_000_000),    // $1 / 1M
        cache_write_per_mtok: Some(12_500_000),    // $12.50 / 1M (5-minute TTL)
        cache_write_1h_per_mtok: Some(20_000_000), // $20 / 1M (1-hour TTL)
        reasoning_per_mtok: None,
        context_tokens: Some(200_000),
        reasoning: Some(true),
        ..ModelRates::default()
    }
}

#[test]
fn anthropic_cache_cost_is_additive_and_prices_cache_creation() {
    let rates = anthropic_rates();
    let usage = bistre_protocol::UsageMetrics {
        input_tokens: 100_000,                // $1.00 fresh
        cached_input_tokens: 1_000_000,       // $1.00 cache read
        cache_creation_input_tokens: 400_000, // 0.4M * $12.50 = $5.00 cache write (5m)
        output_tokens: 100_000,               // $2.00 output
        ..bistre_protocol::UsageMetrics::default()
    };
    // Anthropic: additive ($1 + $1 + $5 + $2 = $9.00 = 9_000_000 micros).
    let anth = rates.cost_for_dialect(ProviderDialect::Anthropic, &usage);
    assert_eq!(anth.map(MoneyMicros::as_micros), Some(9_000_000));

    // OpenAI: input_tokens includes cached_input_tokens.
    let oai_usage = bistre_protocol::UsageMetrics {
        input_tokens: 1_000_000,
        cached_input_tokens: 800_000, // 200k fresh ($2) + 800k cached ($0.80)
        output_tokens: 100_000,       // $2.00
        ..bistre_protocol::UsageMetrics::default()
    };
    let oai = rates.cost_for_dialect(ProviderDialect::OpenAi, &oai_usage);
    assert_eq!(oai.map(MoneyMicros::as_micros), Some(4_800_000));
}

/// 1-hour cache writes are billed at the 1-hour rate from the registry, split by the
/// `usage.cache_creation` TTL breakdown; an unknown write rate falls back safely.
#[test]
fn anthropic_one_hour_cache_writes_use_their_own_rate_or_fail_closed() {
    let mut usage = bistre_protocol::UsageMetrics::default();
    crate::wire_parse::merge_sse_usage(
        ProviderDialect::Anthropic,
        r#"{"type":"message_start","message":{"usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":400000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":400000}}}}"#,
        &mut usage,
    );
    assert_eq!(usage.cache_creation_1h_input_tokens, 400_000);
    let rates = anthropic_rates();
    // 0.4M * $20 = $8.00, not 0.4M * $12.50 = $5.00.
    assert_eq!(
        rates
            .cost_for_dialect(ProviderDialect::Anthropic, &usage)
            .map(MoneyMicros::as_micros),
        Some(8_000_000)
    );
    let no_1h_rate = ModelRates {
        cache_write_1h_per_mtok: None,
        ..rates.clone()
    };
    assert_eq!(
        no_1h_rate
            .cost_for_dialect(ProviderDialect::Anthropic, &usage)
            .map(MoneyMicros::as_micros),
        Some(5_000_000)
    );
    let no_write_rates = ModelRates {
        cache_write_per_mtok: None,
        cache_write_1h_per_mtok: None,
        ..rates.clone()
    };
    assert_eq!(
        no_write_rates
            .cost_for_dialect(ProviderDialect::Anthropic, &usage)
            .map(MoneyMicros::as_micros),
        Some(4_000_000)
    );
    let reads = bistre_protocol::UsageMetrics {
        cached_input_tokens: 1_000_000,
        ..bistre_protocol::UsageMetrics::default()
    };
    let no_read_rate = ModelRates {
        cached_input_per_mtok: None,
        ..rates
    };
    assert_eq!(
        no_read_rate
            .cost_for_dialect(ProviderDialect::Anthropic, &reads)
            .map(MoneyMicros::as_micros),
        Some(10_000_000)
    );
}

#[test]
fn openrouter_reports_cache_write_rates() {
    let openrouter = json!({"data": [{"id": "a/m", "pricing": {"prompt": "0.00001", "completion": "0.00002", "input_cache_write": "0.0000125", "input_cache_write_1h": "0.00002"}}]});
    let write = parse(&openrouter).first().map(|e| {
        (
            e.rates.cache_write_per_mtok,
            e.rates.cache_write_1h_per_mtok,
        )
    });
    assert_eq!(write, Some((Some(12_500_000), Some(20_000_000))));
}

#[test]
fn media_extras_and_chosen_length_set_the_price() {
    let mut table = RateTable::default();
    table.merge_gaps(vec![CatalogEntry {
        namespace: Some("openrouter".to_owned()),
        id: "maker/filmer".to_owned(),
        rates: ModelRates {
            per_video_second_micros: Some(100_000),
            max_video_seconds: Some(8),
            output_modalities: Some(ModalitySet::of(&[Modality::Video])),
            ..ModelRates::default()
        },
        extras: ModelExtras {
            voice: None,
            aspect_ratios: vec!["16:9".to_owned(), "9:16".to_owned()],
            resolutions: vec!["720p".to_owned()],
            durations_s: vec![4, 8],
        },
    }]);

    let filmer = table.extras("maker/filmer");
    assert_eq!(filmer.map(|e| e.durations_s.clone()), Some(vec![4, 8]));
    assert_eq!(
        filmer.map(|e| e.resolutions.clone()),
        Some(vec!["720p".to_owned()])
    );
    let rates = table.lookup(ANY, "maker/filmer");
    assert_eq!(
        rates
            .as_ref()
            .and_then(|r| r.video_cost_for(Some(4)))
            .map(MoneyMicros::as_micros),
        Some(400_000)
    );
    assert_eq!(
        rates
            .and_then(|r| r.video_cost_for(None))
            .map(MoneyMicros::as_micros),
        Some(800_000)
    );
}

/// A reply's picture and sound tokens are billed at the catalog's own rates for them, the
/// rest of the reply at the text rate; without those rates the text rate holds.
#[test]
fn picture_and_sound_tokens_in_a_reply_use_their_own_rates() {
    let rates = ModelRates {
        input_per_mtok: 0,
        output_per_mtok: 1_000_000,
        image_output_per_mtok: Some(30_000_000),
        audio_output_per_mtok: Some(20_000_000),
        ..ModelRates::default()
    };
    let mut usage = bistre_protocol::UsageMetrics::default();
    crate::wire_parse::merge_sse_usage(
        ProviderDialect::GoogleGemini,
        r#"{"usageMetadata":{"promptTokenCount":0,"candidatesTokenCount":2000,"candidatesTokensDetails":[{"modality":"TEXT","tokenCount":1000},{"modality":"IMAGE","tokenCount":1000}]}}"#,
        &mut usage,
    );
    assert_eq!(usage.output_image_tokens, 1000);
    // 1,000 text tokens at $1/M plus 1,000 picture tokens at $30/M.
    assert_eq!(
        rates
            .cost_for_dialect(ProviderDialect::GoogleGemini, &usage)
            .map(MoneyMicros::as_micros),
        Some(31_000)
    );
    let mut voice = bistre_protocol::UsageMetrics::default();
    crate::wire_parse::merge_sse_usage(
        ProviderDialect::CustomOpenAi,
        r#"{"usage":{"prompt_tokens":0,"completion_tokens":1000,"completion_tokens_details":{"audio_tokens":600}}}"#,
        &mut voice,
    );
    assert_eq!(voice.output_audio_tokens, 600);
    assert_eq!(
        rates
            .cost_for_dialect(ProviderDialect::CustomOpenAi, &voice)
            .map(MoneyMicros::as_micros),
        Some(12_400)
    );
    let text_only = ModelRates {
        image_output_per_mtok: None,
        ..rates
    };
    assert_eq!(
        text_only
            .cost_for_dialect(ProviderDialect::GoogleGemini, &usage)
            .map(MoneyMicros::as_micros),
        Some(2_000)
    );
}

#[test]
fn effort_levels_round_trip_through_price_cache() -> Result<(), Box<dyn std::error::Error>> {
    use crate::effort_levels::EffortSet;
    use bistre_protocol::ReasoningEffort::{High, Low, Medium, Minimal};
    let expected: EffortSet = [Minimal, Low, Medium, High].into_iter().collect();
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("effort_cache.json");
    let registry = PricingRegistry::with_cache(path.clone());
    registry.publish(vec![CatalogEntry {
        namespace: Some("openrouter".to_owned()),
        id: "vendor/reasoner".to_owned(),
        rates: ModelRates {
            input_per_mtok: 1_000_000,
            output_per_mtok: 1_000_000,
            reasoning: Some(true),
            effort_levels: Some(expected),
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }]);
    registry.save_cache();
    let reloaded = PricingRegistry::with_cache(path);
    assert_eq!(
        reloaded
            .snapshot()
            .lookup(ANY, "vendor/reasoner")
            .and_then(|r| r.effort_levels),
        Some(expected)
    );
    Ok(())
}

#[test]
fn sync_parsing_and_cache_persistence_run_off_worker() -> Result<(), Box<dyn std::error::Error>> {
    use crate::off_worker::test_util::assert_runs_on_blocking_pool;

    let dir = tempfile::tempdir()?;
    let path = dir.path().join("off_worker_cache.json");
    let registry = PricingRegistry::with_cache(path.clone());
    let models: Vec<Value> = (0..128)
        .map(|idx| {
            json!({
                "id": format!("vendor/test-chat-model-{idx}"),
                "context_length": 128_000,
                "pricing": {
                    "prompt": "0.000001",
                    "completion": "0.000002",
                    "input_cache_read": "0.0000001"
                }
            })
        })
        .collect();
    let body = serde_json::to_vec(&json!({ "data": models }))?;

    assert_runs_on_blocking_pool(|| registry.complete_sync_with_body(Some(body)))?;

    assert_eq!(
        registry
            .snapshot()
            .lookup(ANY, "vendor/test-chat-model-0")
            .map(|r| r.input_per_mtok),
        Some(1_000_000)
    );
    let reloaded = PricingRegistry::with_cache(path);
    assert_eq!(
        reloaded
            .snapshot()
            .lookup(ANY, "vendor/test-chat-model-127")
            .map(|r| r.output_per_mtok),
        Some(2_000_000)
    );
    assert!(!reloaded.sync_due());
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn registry_prod_submodules_stay_within_sloc_budget() -> Result<(), Box<dyn std::error::Error>> {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/catalog/registry");
    let mut checked = 0usize;
    let mut violations = Vec::new();
    for entry in std::fs::read_dir(&dir)? {
        let path = entry?.path();
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let src = std::fs::read_to_string(&path)?;
        let sloc = count_prod_sloc(&src);
        if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
            violations.push(format!(
                "src/catalog/registry/{name}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
            ));
        }
        checked += 1;
    }
    assert!(
        checked >= 4,
        "expected at least 4 production submodules under src/catalog/registry/, found {checked}"
    );
    assert!(
        violations.is_empty(),
        "catalog/registry SLOC budget violations: {}",
        violations.join(", ")
    );
    Ok(())
}

#[test]
fn streaming_parser_skips_non_object_entries_and_deep_unknown_fields() {
    let openrouter = json!({
        "meta": {"nested": [1, {"ignored": true}]},
        "data": [
            null,
            true,
            42,
            "junk",
            [1, {"nested": "array-entry"}],
            {
                "id": "vendor/test-chat-model",
                "description": "long unused text skipped via IgnoredAny",
                "per_request_limits": {"prompt_tokens": 1000, "nested": [1, 2, {"k": "v"}]},
                "context_length": 128_000,
                "pricing": {
                    "prompt": "0.000001",
                    "completion": "0.000002",
                    "image": "0.01",
                    "extra_nested": {"a": [1, 2]}
                },
                "architecture": {
                    "input_modalities": ["text", "image"],
                    "output_modalities": ["text"],
                    "tokenizer": "unused",
                    "instruct_type": null
                },
                "supported_parameters": ["tools", "reasoning"],
                "top_provider": {
                    "max_completion_tokens": 16_384,
                    "is_moderated": false,
                    "extra": {"deep": [true]}
                },
                "supported_voices": ["voice-a", "voice-b"]
            }
        ]
    });
    let entries = parse(&openrouter);
    assert_eq!(entries.len(), 1);
    let Some(entry) = entries.first() else {
        return;
    };
    assert_eq!(entry.id, "vendor/test-chat-model");
    assert_eq!(entry.rates.input_per_mtok, 1_000_000);
    assert_eq!(entry.rates.output_per_mtok, 2_000_000);
    assert_eq!(entry.rates.context_tokens, Some(128_000));
    assert_eq!(entry.rates.max_output_tokens, Some(16_384));
    assert_eq!(entry.rates.reasoning, Some(true));
    assert_eq!(
        entry.rates.input_modalities,
        Some(ModalitySet::of(&[Modality::Text, Modality::Image]))
    );
    assert_eq!(entry.extras.voice.as_deref(), Some("voice-a"));
}

#[test]
fn streaming_parser_rejects_mixed_type_string_arrays_without_dropping_entry() {
    let openrouter = json!({"data": [
        {
            "id": "vendor/mixed-arrays",
            "pricing": {"prompt": "0.000001", "completion": "0.000002"},
            "architecture": {
                "input_modalities": ["text", 123],
                "output_modalities": ["text", null]
            },
            "supported_parameters": ["reasoning", {"bad": true}],
            "supported_voices": ["v1", 99]
        },
        {
            "id": "vendor/non-arrays",
            "pricing": {"prompt": "0.000001", "completion": "0.000002"},
            "architecture": {
                "input_modalities": "text",
                "output_modalities": 42
            },
            "supported_parameters": true,
            "supported_voices": {"v": "v1"}
        },
        {
            "id": "vendor/empty-arrays",
            "pricing": {"prompt": "0.000001", "completion": "0.000002"},
            "architecture": {
                "input_modalities": [],
                "output_modalities": ["text"]
            },
            "supported_parameters": [],
            "supported_voices": []
        }
    ]});
    let entries = parse(&openrouter);
    assert_eq!(entries.len(), 3);
    if let Some(mixed) = entries.first() {
        assert_eq!(mixed.rates.input_modalities, None);
        assert_eq!(mixed.rates.output_modalities, None);
        assert_eq!(mixed.rates.reasoning, None);
        assert_eq!(mixed.extras.voice, None);
    }
    if let Some(non_arr) = entries.get(1) {
        assert_eq!(non_arr.rates.input_modalities, None);
        assert_eq!(non_arr.rates.output_modalities, None);
        assert_eq!(non_arr.rates.reasoning, None);
        assert_eq!(non_arr.extras.voice, None);
    }
    if let Some(empty) = entries.get(2) {
        assert_eq!(empty.rates.input_modalities, Some(ModalitySet::default()));
        assert_eq!(empty.rates.reasoning, Some(false));
        assert_eq!(empty.extras.voice, None);
    }
}

#[test]
fn streaming_parser_handles_numeric_vs_string_pricing_and_count_bounds() {
    let openrouter = json!({"data": [
        {
            "id": "vendor/numeric-prices",
            "context_length": -10,
            "top_provider": {"max_completion_tokens": 5_000_000_000_u64},
            "pricing": {
                "prompt": 1e-6,
                "completion": 0,
                "input_cache_read": "0.0000005",
                "input_cache_write": -0.000_001,
                "input_cache_write_1h": 1e30
            }
        },
        {
            "id": "vendor/overflow-context",
            "context_length": 5_000_000_000_u64,
            "top_provider": {"max_completion_tokens": 128.5},
            "pricing": {
                "prompt": "0.000002",
                "completion": 2.5e-6,
                "input_cache_read": [1, 2],
                "input_cache_write": {"nested": 1},
                "input_cache_write_1h": 18_446_744_073_709_551_615_u64
            }
        },
        {
            "id": "vendor/negative-prompt-skipped",
            "pricing": {"prompt": -1, "completion": "0.000002"}
        }
    ]});
    let entries = parse(&openrouter);
    assert_eq!(entries.len(), 2);
    if let Some(first) = entries.first() {
        assert_eq!(first.id, "vendor/numeric-prices");
        assert_eq!(first.rates.input_per_mtok, 1_000_000);
        assert_eq!(first.rates.output_per_mtok, 0);
        assert_eq!(first.rates.cached_input_per_mtok, Some(500_000));
        assert_eq!(first.rates.cache_write_per_mtok, None);
        assert_eq!(first.rates.cache_write_1h_per_mtok, None);
        assert_eq!(first.rates.context_tokens, None);
        assert_eq!(first.rates.max_output_tokens, None);
    }
    if let Some(second) = entries.get(1) {
        assert_eq!(second.id, "vendor/overflow-context");
        assert_eq!(second.rates.input_per_mtok, 2_000_000);
        assert_eq!(second.rates.output_per_mtok, 2_500_000);
        assert_eq!(second.rates.cached_input_per_mtok, None);
        assert_eq!(second.rates.cache_write_per_mtok, None);
        assert_eq!(second.rates.cache_write_1h_per_mtok, None);
        assert_eq!(second.rates.context_tokens, None);
        assert_eq!(second.rates.max_output_tokens, None);
    }
}

#[test]
fn universal_catalog_parses_multimodal_stt_tts_video_embeddings_and_tools() {
    let openrouter = json!({"data": [
        {
            "id": "vendor/omni-chat",
            "top_provider": {"context_length": 256_000, "max_completion_tokens": 32_768},
            "architecture": {
                "input_modalities": ["text", "image", "audio", "video", "file"],
                "output_modalities": ["text"]
            },
            "supported_parameters": ["include_reasoning", "tool_choice"],
            "pricing": {
                "prompt": "0.000002",
                "completion": "0.000008",
                "internal_reasoning": "0.000012"
            }
        },
        {
            "id": "vendor/stt-model",
            "context_length": 0,
            "architecture": {
                "modality": "audio->transcription",
                "input_modalities": ["audio"],
                "output_modalities": ["transcription"]
            },
            "pricing": {"prompt": "0.000027", "completion": "0"}
        },
        {
            "id": "vendor/embed-model",
            "context_length": 8_192,
            "architecture": {
                "modality": "text+image->embeddings"
            },
            "pricing": {"prompt": "0.0000002", "completion": "0"}
        },
        {
            "id": "vendor/text-video-model",
            "context_length": 131_072,
            "architecture": {
                "input_modalities": ["text", "image", "video"],
                "output_modalities": ["text", "video"]
            },
            "pricing": {"prompt": "0.0000015", "completion": "0.000009"}
        }
    ]});
    let mut table = RateTable::default();
    table.merge_gaps(parse(&openrouter));

    let omni = table.lookup(ANY, "vendor/omni-chat");
    assert_eq!(omni.as_ref().and_then(|r| r.context_tokens), Some(256_000));
    assert_eq!(omni.as_ref().and_then(|r| r.reasoning), Some(true));
    assert_eq!(omni.as_ref().and_then(|r| r.supports_tools), Some(true));
    assert_eq!(
        omni.as_ref().and_then(|r| r.reasoning_per_mtok),
        Some(12_000_000)
    );
    assert_eq!(
        omni.as_ref().and_then(|r| r.input_modalities),
        Some(ModalitySet::of(&[
            Modality::Text,
            Modality::Image,
            Modality::Audio,
            Modality::Video,
            Modality::File,
        ]))
    );

    let stt = table.lookup(ANY, "vendor/stt-model");
    assert_eq!(
        stt.as_ref().and_then(|r| r.input_modalities),
        Some(ModalitySet::of(&[Modality::Audio]))
    );
    assert_eq!(
        stt.as_ref().and_then(|r| r.output_modalities),
        Some(ModalitySet::of(&[Modality::Text]))
    );

    let embed = table.lookup(ANY, "vendor/embed-model");
    assert_eq!(embed.as_ref().and_then(|r| r.context_tokens), Some(8_192));
    assert_eq!(embed.as_ref().map(|r| r.input_per_mtok), Some(200_000));
    assert_eq!(
        embed.as_ref().and_then(|r| r.input_modalities),
        Some(ModalitySet::of(&[Modality::Text, Modality::Image]))
    );
    assert_eq!(
        embed.as_ref().and_then(|r| r.output_modalities),
        Some(ModalitySet::of(&[Modality::Embedding]))
    );

    let tv = table.lookup(ANY, "vendor/text-video-model");
    assert_eq!(
        tv.as_ref().and_then(|r| r.output_modalities),
        Some(ModalitySet::of(&[Modality::Text, Modality::Video]))
    );
}

#[tokio::test]
async fn complete_sync_with_result_populates_rates_and_surfaces_errors() {
    let registry = PricingRegistry::new();
    let body = br#"{"data":[{"id":"vendor/cold-model","context_length":64000,"pricing":{"prompt":"0.000001","completion":"0.000002"}}]}"#.to_vec();
    registry.complete_sync_with_result(Ok(body)).await;
    assert_eq!(
        registry
            .rates_for(ANY, "vendor/cold-model")
            .await
            .and_then(|r| r.context_tokens),
        Some(64_000)
    );

    let err_registry = PricingRegistry::new();
    err_registry
        .complete_sync_with_result(Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::ProviderRequestFailed,
            "network_down",
        )))
        .await;
    assert!(
        err_registry
            .rates_for(ANY, "vendor/cold-model")
            .await
            .is_none()
    );
}

#[tokio::test(start_paused = true)]
async fn cold_cache_refresh_waits_beyond_turn_timeout_and_propagates_errors() {
    let registry = std::sync::Arc::new(PricingRegistry::new());
    let rx = registry.begin_sync_for_test();
    let bg = std::sync::Arc::clone(&registry);
    let body = br#"{"data":[{"id":"vendor/slow-cold-model","context_length":128000,"pricing":{"prompt":"0.000001","completion":"0.000002"}}]}"#.to_vec();
    crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_secs(4)).await;
        bg.complete_sync_with_result(Ok(body)).await;
    });
    assert!(registry.wait_for_sync(rx).await.is_ok());
    assert_eq!(
        registry
            .rates_for(ANY, "vendor/slow-cold-model")
            .await
            .and_then(|r| r.context_tokens),
        Some(128_000)
    );

    let rx_err = registry.begin_sync_for_test();
    let bg_err = std::sync::Arc::clone(&registry);
    crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_secs(1)).await;
        bg_err
            .complete_sync_with_result(Err(bistre_protocol::BistreError::with_detail(
                bistre_protocol::DiagnosticKey::ProviderRequestFailed,
                "catalog_fetch",
            )))
            .await;
    });
    let err = registry.wait_for_sync(rx_err).await;
    assert_eq!(
        err.err().and_then(|e| e.detail_code),
        Some("catalog_fetch".to_owned())
    );
}

#[test]
fn openrouter_parser_skips_blank_ids_negative_prices_and_recovers_from_malformed_docs() {
    let mixed = json!({
        "data": [
            {"id": "", "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
            {"id": "   \t\n ", "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
            {"id": "vendor/neg", "pricing": {"prompt": "-0.000001", "completion": "0.000002"}},
            {"id": "vendor/neg-int", "pricing": {"prompt": -5, "completion": 10}},
            "not-an-object",
            42,
            null,
            ["nested", "array"],
            {"id": "vendor/good", "pricing": {"prompt": "0.000001", "completion": "0.000002"}}
        ]
    });
    let entries = parse(&mixed);
    assert_eq!(entries.len(), 1);
    assert_eq!(entries.first().map(|e| e.id.as_str()), Some("vendor/good"));

    // Truncated JSON, non-object root, non-array data, and trailing garbage return empty.
    assert_eq!(parse_openrouter_catalog(br#"{"data":[{"id":"a""#).len(), 0);
    assert_eq!(parse_openrouter_catalog(b"[]").len(), 0);
    assert_eq!(
        parse_openrouter_catalog(br#"{"data":"not-a-list"}"#).len(),
        0
    );
    assert_eq!(
        parse_openrouter_catalog(br#"{"data":[]} trailing"#).len(),
        0
    );
}

#[test]
fn disk_cache_loads_lazily_evicts_when_idle_and_reloads_on_next_lookup()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("lazy_evict.bin");
    let writer = PricingRegistry::with_cache(path.clone());
    writer.publish(parse(&json!({"data": [{
        "id": "vendor/lazy-model",
        "context_length": 128_000,
        "pricing": {"prompt": "0.000001", "completion": "0.000002"}
    }]})));
    // Unpersisted in-memory changes must not be evicted before saving.
    assert!(writer.is_resident());
    assert!(!writer.evict_resident());
    writer.save_cache();

    // Fresh startup reads only the 16-byte header; full table stays non-resident until lookup.
    let reader = PricingRegistry::with_cache(path);
    assert!(!reader.is_resident());
    assert!(!reader.sync_due());

    assert_eq!(
        reader
            .snapshot()
            .lookup(ANY, "vendor/lazy-model")
            .map(|r| r.input_per_mtok),
        Some(1_000_000)
    );
    assert!(reader.is_resident());

    assert!(reader.evict_resident());
    assert!(!reader.is_resident());
    assert!(!reader.sync_due());

    // Subsequent lookup transparently reloads from disk.
    assert_eq!(
        reader
            .snapshot()
            .lookup(ANY, "vendor/lazy-model")
            .and_then(|r| r.context_tokens),
        Some(128_000)
    );
    assert!(reader.is_resident());
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn idle_eviction_timer_releases_resident_table_and_rates_for_reloads()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("timed_evict.bin");
    let writer = PricingRegistry::with_cache(path.clone());
    writer.publish(parse(&json!({"data": [{
        "id": "vendor/timed-model",
        "context_length": 64_000,
        "pricing": {"prompt": "0.000002", "completion": "0.000004"}
    }]})));
    writer.save_cache();
    writer.stop_sync().await;

    let reader = PricingRegistry::with_cache(path);
    assert!(!reader.is_resident());
    assert_eq!(
        reader
            .rates_for(ANY, "vendor/timed-model")
            .await
            .map(|r| r.input_per_mtok),
        Some(2_000_000)
    );
    assert!(reader.is_resident());

    // Let the spawned idle-eviction task register its timer, then advance past REGISTRY_IDLE_EVICT.
    tokio::task::yield_now().await;
    tokio::time::advance(REGISTRY_IDLE_EVICT + Duration::from_secs(1)).await;
    tokio::task::yield_now().await;
    assert!(!reader.is_resident());

    // Next async lookup reloads from disk cleanly.
    assert_eq!(
        reader
            .rates_for(ANY, "vendor/timed-model")
            .await
            .and_then(|r| r.context_tokens),
        Some(64_000)
    );
    assert!(reader.is_resident());
    reader.stop_sync().await;
    Ok(())
}

#[test]
fn corrupt_cache_body_with_valid_header_falls_back_to_sync_due_on_lazy_load()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("corrupt_body.bin");
    let writer = PricingRegistry::with_cache(path.clone());
    writer.publish(parse(&json!({"data": [{
        "id": "vendor/corrupt-model",
        "pricing": {"prompt": "0.000001", "completion": "0.000002"}
    }]})));
    writer.save_cache();

    // Keep the valid 16-byte header and truncate the body.
    let raw = std::fs::read(&path)?;
    let truncated = raw.get(..18).ok_or("cached payload too short")?;
    bistre_protocol::atomic_write_bytes(&path, truncated)?;

    let reader = PricingRegistry::with_cache(path);
    assert!(!reader.is_resident());
    assert!(
        reader
            .snapshot()
            .lookup(ANY, "vendor/corrupt-model")
            .is_none()
    );
    assert!(!reader.is_resident());
    assert!(reader.sync_due());

    // In-memory-only registries without cache_path are never evicted.
    let mem_only = PricingRegistry::new();
    mem_only.publish(parse(&json!({"data": [{
        "id": "vendor/mem-only",
        "pricing": {"prompt": "0.000001", "completion": "0.000002"}
    }]})));
    assert!(!mem_only.evict_resident());
    assert!(mem_only.is_resident());
    Ok(())
}
