//! Unit tests for the compact binary pricing registry cache codec.

use std::collections::{BTreeSet, HashMap};

use bistre_protocol::ReasoningEffort;
use serde_json::json;

use super::*;
use crate::catalog::registry::{Modality, PRICE_CACHE_FORMAT};

fn full_model_rates() -> ModelRates {
    let all_modalities = ModalitySet::of(&[
        Modality::Text,
        Modality::Image,
        Modality::Audio,
        Modality::Video,
        Modality::File,
    ]);
    let all_efforts: EffortSet = [
        ReasoningEffort::Off,
        ReasoningEffort::Minimal,
        ReasoningEffort::Low,
        ReasoningEffort::Medium,
        ReasoningEffort::High,
        ReasoningEffort::ExtraHigh,
        ReasoningEffort::Max,
    ]
    .into_iter()
    .collect();
    ModelRates {
        input_per_mtok: 3_000_000,
        output_per_mtok: 15_000_000,
        cached_input_per_mtok: Some(300_000),
        cache_write_per_mtok: Some(3_750_000),
        cache_write_1h_per_mtok: Some(6_000_000),
        reasoning_per_mtok: Some(20_000_000),
        context_tokens: Some(1_000_000),
        reasoning: Some(true),
        supports_tools: Some(true),
        effort_levels: Some(all_efforts),
        max_output_tokens: Some(64_000),
        input_modalities: Some(all_modalities),
        output_modalities: Some(ModalitySet::of(&[
            Modality::Text,
            Modality::Image,
            Modality::Audio,
            Modality::Video,
            Modality::Embedding,
        ])),
        per_image_micros: Some(40_000),
        per_video_second_micros: Some(300_000),
        max_video_seconds: Some(16),
        per_mchar_micros: Some(15_000_000),
        image_output_per_mtok: Some(30_000_000),
        audio_output_per_mtok: Some(25_000_000),
        per_search_micros: Some(10_000),
        per_code_session_micros: Some(30_000),
        tiers: Some(Box::new(TierRates {
            priority_input_per_mtok: Some(6_000_000),
            priority_output_per_mtok: Some(30_000_000),
            flex_input_per_mtok: Some(1_500_000),
            flex_output_per_mtok: Some(7_500_000),
            fast_speed_bps: Some(15_000),
            long_context_threshold_tokens: Some(200_000),
            long_context_input_per_mtok: Some(6_000_000),
            long_context_output_per_mtok: Some(22_500_000),
            long_context_cached_input_per_mtok: Some(600_000),
            long_context_cache_write_per_mtok: Some(7_500_000),
        })),
    }
}

fn populated_cache() -> PriceCache {
    let mut rates = HashMap::new();
    rates.insert(
        "openrouter:vendor/test-full-model".to_owned(),
        full_model_rates(),
    );
    rates.insert(
        "gemini:test-minimal-model".to_owned(),
        ModelRates {
            input_per_mtok: 100_000,
            output_per_mtok: 200_000,
            reasoning: Some(false),
            ..ModelRates::default()
        },
    );
    rates.insert("~test-bare-model".to_owned(), ModelRates::default());

    let mut extras = HashMap::new();
    extras.insert(
        "vendor/test-full-model".to_owned(),
        ModelExtras {
            voice: Some("warm-narrator".to_owned()),
            aspect_ratios: vec!["16:9".to_owned(), "9:16".to_owned(), "1:1".to_owned()],
            resolutions: vec!["720p".to_owned(), "2K".to_owned()],
            durations_s: vec![4, 8, 16],
        },
    );
    extras.insert("test-empty-extras".to_owned(), ModelExtras::default());

    let namespaces: BTreeSet<String> = ["anthropic", "gemini", "openai", "openrouter"]
        .into_iter()
        .map(str::to_owned)
        .collect();

    PriceCache {
        format: PRICE_CACHE_FORMAT,
        fetched_at_ms: 1_760_000_000_123,
        rates,
        extras,
        namespaces,
    }
}

#[test]
fn round_trips_all_fields_tiers_modalities_efforts_and_providers()
-> Result<(), Box<dyn std::error::Error>> {
    let original = populated_cache();
    let encoded = encode_price_cache(&original)?;
    assert_eq!(encoded.get(0..4), Some(MAGIC.as_slice()));

    let decoded = decode_price_cache(&encoded).ok_or("failed to decode valid binary cache")?;
    assert_eq!(decoded.format, original.format);
    assert_eq!(decoded.fetched_at_ms, original.fetched_at_ms);
    assert_eq!(decoded.rates, original.rates);
    assert_eq!(decoded.extras, original.extras);
    assert_eq!(decoded.namespaces, original.namespaces);
    Ok(())
}

#[test]
fn rejects_legacy_json_wrong_magic_wrong_version_and_empty()
-> Result<(), Box<dyn std::error::Error>> {
    let legacy_json = br#"{"format":10,"fetched_at_ms":1,"rates":{},"extras":{},"namespaces":[]}"#;
    assert!(decode_price_cache(legacy_json).is_none());
    assert!(decode_price_cache(b"").is_none());
    assert!(decode_price_cache(b"BPR").is_none());

    let valid = encode_price_cache(&populated_cache())?;

    let mut bad_magic = valid.clone();
    if let Some(slot) = bad_magic.get_mut(0..4) {
        slot.copy_from_slice(b"NOPE");
    }
    assert!(decode_price_cache(&bad_magic).is_none());

    let mut old_version = valid.clone();
    if let Some(slot) = old_version.get_mut(4..8) {
        slot.copy_from_slice(&10u32.to_le_bytes());
    }
    assert!(decode_price_cache(&old_version).is_none());

    let mut future_version = valid;
    if let Some(slot) = future_version.get_mut(4..8) {
        slot.copy_from_slice(&(PRICE_CACHE_FORMAT + 1).to_le_bytes());
    }
    assert!(decode_price_cache(&future_version).is_none());
    Ok(())
}

#[test]
fn rejects_every_truncated_prefix_and_trailing_bytes() -> Result<(), Box<dyn std::error::Error>> {
    let valid = encode_price_cache(&populated_cache())?;
    for len in 0..valid.len() {
        let prefix = valid.get(..len).ok_or("prefix out of range")?;
        assert!(
            decode_price_cache(prefix).is_none(),
            "truncated payload of length {len}/{} must be rejected",
            valid.len()
        );
    }

    let mut with_trailing = valid;
    with_trailing.push(0x00);
    assert!(decode_price_cache(&with_trailing).is_none());
    Ok(())
}

#[test]
fn rejects_corrupt_lengths_utf8_varints_and_bitflags() {
    let mut header = Vec::new();
    header.extend_from_slice(&MAGIC);
    header.extend_from_slice(&PRICE_CACHE_FORMAT.to_le_bytes());
    header.extend_from_slice(&1_700_000_000_000i64.to_le_bytes());

    // Oversized rate entry count (above MAX_RATE_ENTRIES) must fail fast without OOM.
    let mut huge_count = header.clone();
    huge_count.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF, 0x0F]);
    assert!(decode_price_cache(&huge_count).is_none());

    // Non-canonical varint (0 encoded as [0x80, 0x00]).
    let mut non_canonical = header.clone();
    non_canonical.extend_from_slice(&[0x80, 0x00, 0x00, 0x00]);
    assert!(decode_price_cache(&non_canonical).is_none());

    // Overflowing 5-byte varint (5th byte >= 0x10).
    let mut overflow_varint = header.clone();
    overflow_varint.extend_from_slice(&[0x80, 0x80, 0x80, 0x80, 0x10]);
    assert!(decode_price_cache(&overflow_varint).is_none());

    // Invalid UTF-8 in a namespace string.
    let mut bad_utf8 = header.clone();
    bad_utf8.extend_from_slice(&[0, 0, 1, 2, 0xFF, 0xFE]);
    assert!(decode_price_cache(&bad_utf8).is_none());

    // Invalid reserved ModelRates flag bit (bit 31).
    let mut bad_rate_flags = header.clone();
    bad_rate_flags.extend_from_slice(&[1, 1, b'a']);
    bad_rate_flags.extend_from_slice(&(1u32 << 31).to_le_bytes());
    bad_rate_flags.extend_from_slice(&0i64.to_le_bytes());
    bad_rate_flags.extend_from_slice(&0i64.to_le_bytes());
    bad_rate_flags.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&bad_rate_flags).is_none());

    // Invalid reasoning flag combination (RATE_REASONING_TRUE without RATE_REASONING_PRESENT).
    let mut bad_reasoning = header.clone();
    bad_reasoning.extend_from_slice(&[1, 1, b'a']);
    bad_reasoning.extend_from_slice(&RATE_REASONING_TRUE.to_le_bytes());
    bad_reasoning.extend_from_slice(&0i64.to_le_bytes());
    bad_reasoning.extend_from_slice(&0i64.to_le_bytes());
    bad_reasoning.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&bad_reasoning).is_none());

    // Invalid ModalitySet bit (bit 7 outside VALID_MODALITY_BITS).
    let mut bad_modality = header.clone();
    bad_modality.extend_from_slice(&[1, 1, b'a']);
    bad_modality.extend_from_slice(&RATE_INPUT_MODALITIES.to_le_bytes());
    bad_modality.extend_from_slice(&0i64.to_le_bytes());
    bad_modality.extend_from_slice(&0i64.to_le_bytes());
    bad_modality.push(0x80);
    bad_modality.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&bad_modality).is_none());

    // Invalid EffortSet bit (bit 7 outside VALID_EFFORT_BITS).
    let mut bad_effort = header;
    bad_effort.extend_from_slice(&[1, 1, b'a']);
    bad_effort.extend_from_slice(&RATE_EFFORT_LEVELS.to_le_bytes());
    bad_effort.extend_from_slice(&0i64.to_le_bytes());
    bad_effort.extend_from_slice(&0i64.to_le_bytes());
    bad_effort.push(0x80);
    bad_effort.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&bad_effort).is_none());
}

#[test]
fn binary_encoding_is_substantially_smaller_than_json() -> Result<(), Box<dyn std::error::Error>> {
    let mut rates = HashMap::new();
    let mut json_rates = serde_json::Map::new();
    for i in 0..200u32 {
        let key = format!("openrouter:vendor/test-chat-model-{i}");
        let r = ModelRates {
            input_per_mtok: 1_000_000 + i64::from(i),
            output_per_mtok: 4_000_000 + i64::from(i),
            cached_input_per_mtok: Some(100_000),
            context_tokens: Some(128_000),
            reasoning: Some(i % 2 == 0),
            max_output_tokens: Some(16_384),
            input_modalities: Some(ModalitySet::of(&[Modality::Text, Modality::Image])),
            output_modalities: Some(ModalitySet::of(&[Modality::Text])),
            ..ModelRates::default()
        };
        json_rates.insert(
            key.clone(),
            json!({
                "input_per_mtok": r.input_per_mtok,
                "output_per_mtok": r.output_per_mtok,
                "cached_input_per_mtok": r.cached_input_per_mtok,
                "cache_write_per_mtok": r.cache_write_per_mtok,
                "cache_write_1h_per_mtok": r.cache_write_1h_per_mtok,
                "reasoning_per_mtok": r.reasoning_per_mtok,
                "context_tokens": r.context_tokens,
                "reasoning": r.reasoning,
                "effort_levels": r.effort_levels.map(EffortSet::bits),
                "max_output_tokens": r.max_output_tokens,
                "input_modalities": r.input_modalities.map(ModalitySet::bits),
                "output_modalities": r.output_modalities.map(ModalitySet::bits),
                "per_image_micros": r.per_image_micros,
                "per_video_second_micros": r.per_video_second_micros,
                "max_video_seconds": r.max_video_seconds,
                "per_mchar_micros": r.per_mchar_micros,
                "image_output_per_mtok": r.image_output_per_mtok,
                "audio_output_per_mtok": r.audio_output_per_mtok,
                "per_search_micros": r.per_search_micros,
                "per_code_session_micros": r.per_code_session_micros,
            }),
        );
        rates.insert(key, r);
    }

    let cache = PriceCache {
        format: PRICE_CACHE_FORMAT,
        fetched_at_ms: 1_760_000_000_000,
        rates,
        extras: HashMap::new(),
        namespaces: BTreeSet::from(["openrouter".to_owned()]),
    };
    let bin_bytes = encode_price_cache(&cache)?;
    let json_bytes = serde_json::to_vec(&json!({
        "format": cache.format,
        "fetched_at_ms": cache.fetched_at_ms,
        "rates": json_rates,
        "extras": {},
        "namespaces": ["openrouter"],
    }))?;

    // Binary encoding should be at least 5x smaller than the equivalent JSON payload.
    assert!(
        bin_bytes.len() * 5 < json_bytes.len(),
        "expected binary ({} B) to be >5x smaller than JSON ({} B)",
        bin_bytes.len(),
        json_bytes.len()
    );
    Ok(())
}

#[test]
fn rejects_duplicate_keys_empty_keys_and_negative_rates() {
    let mut header = Vec::new();
    header.extend_from_slice(&MAGIC);
    header.extend_from_slice(&PRICE_CACHE_FORMAT.to_le_bytes());
    header.extend_from_slice(&1_700_000_000_000i64.to_le_bytes());

    // Duplicate rate key must be rejected instead of silently overwriting.
    let mut dup_rate = header.clone();
    dup_rate.push(2);
    for _ in 0..2 {
        dup_rate.extend_from_slice(&[1, b'a']);
        dup_rate.extend_from_slice(&0u32.to_le_bytes());
        dup_rate.extend_from_slice(&100i64.to_le_bytes());
        dup_rate.extend_from_slice(&200i64.to_le_bytes());
    }
    dup_rate.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&dup_rate).is_none());

    // Duplicate namespace must be rejected.
    let mut dup_ns = header.clone();
    dup_ns.extend_from_slice(&[0, 0, 2, 1, b'x', 1, b'x']);
    assert!(decode_price_cache(&dup_ns).is_none());

    // Empty rate key must be rejected.
    let mut empty_key = header.clone();
    empty_key.extend_from_slice(&[1, 0]);
    empty_key.extend_from_slice(&0u32.to_le_bytes());
    empty_key.extend_from_slice(&0i64.to_le_bytes());
    empty_key.extend_from_slice(&0i64.to_le_bytes());
    empty_key.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&empty_key).is_none());

    // Negative input_per_mtok must be rejected.
    let mut neg_rate = header.clone();
    neg_rate.extend_from_slice(&[1, 1, b'a']);
    neg_rate.extend_from_slice(&0u32.to_le_bytes());
    neg_rate.extend_from_slice(&(-1i64).to_le_bytes());
    neg_rate.extend_from_slice(&100i64.to_le_bytes());
    neg_rate.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&neg_rate).is_none());

    // Negative tier rate must be rejected.
    let mut neg_tier = header;
    neg_tier.extend_from_slice(&[1, 1, b'a']);
    neg_tier.extend_from_slice(&RATE_TIERS.to_le_bytes());
    neg_tier.extend_from_slice(&100i64.to_le_bytes());
    neg_tier.extend_from_slice(&200i64.to_le_bytes());
    neg_tier.extend_from_slice(&TIER_PRIORITY_IN.to_le_bytes());
    neg_tier.extend_from_slice(&(-50i64).to_le_bytes());
    neg_tier.extend_from_slice(&[0, 0]);
    assert!(decode_price_cache(&neg_tier).is_none());
}

#[test]
fn enforces_four_mib_cache_ceiling_on_encode_and_decode() -> Result<(), Box<dyn std::error::Error>>
{
    assert_eq!(MAX_CACHE_BYTES, 4 * 1024 * 1024);

    let mut oversized_bytes = vec![0u8; MAX_CACHE_BYTES + 1];
    if let Some(slot) = oversized_bytes.get_mut(0..4) {
        slot.copy_from_slice(&MAGIC);
    }
    if let Some(slot) = oversized_bytes.get_mut(4..8) {
        slot.copy_from_slice(&PRICE_CACHE_FORMAT.to_le_bytes());
    }
    assert!(decode_price_cache(&oversized_bytes).is_none());

    // Construct a cache whose encoded size exceeds 4 MiB using bounded-length keys.
    let pad = "a".repeat(2_000);
    let mut rates = HashMap::with_capacity(2_200);
    for idx in 0..2_200u32 {
        rates.insert(format!("openrouter:{idx:04}-{pad}"), ModelRates::default());
    }
    let oversized_cache = PriceCache {
        format: PRICE_CACHE_FORMAT,
        fetched_at_ms: 1_760_000_000_000,
        rates,
        extras: HashMap::new(),
        namespaces: BTreeSet::new(),
    };
    let err = encode_price_cache(&oversized_cache)
        .err()
        .ok_or("expected oversized price cache encode to fail")?;
    assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
    Ok(())
}

#[test]
fn header_decoder_validates_magic_version_and_timestamp() -> Result<(), Box<dyn std::error::Error>>
{
    let original = populated_cache();
    let encoded = encode_price_cache(&original)?;
    let header = encoded
        .get(..CACHE_HEADER_BYTES)
        .ok_or("encoded payload shorter than header")?;
    assert_eq!(
        decode_price_cache_header(header),
        Some(original.fetched_at_ms)
    );
    assert_eq!(
        decode_price_cache_header(&encoded),
        Some(original.fetched_at_ms)
    );
    assert_eq!(
        decode_price_cache_header(header.get(..CACHE_HEADER_BYTES - 1).ok_or("slice")?),
        None
    );

    let mut bad_magic = header.to_vec();
    if let Some(slot) = bad_magic.get_mut(0..4) {
        slot.copy_from_slice(b"NOPE");
    }
    assert_eq!(decode_price_cache_header(&bad_magic), None);

    let mut bad_format = header.to_vec();
    if let Some(slot) = bad_format.get_mut(4..8) {
        slot.copy_from_slice(&(PRICE_CACHE_FORMAT + 1).to_le_bytes());
    }
    assert_eq!(decode_price_cache_header(&bad_format), None);

    let table = RateTable {
        rates: original.rates,
        extras: original.extras,
        namespaces: original.namespaces,
    };
    let encoded_table = encode_rate_table(original.format, original.fetched_at_ms, &table)?;
    let decoded = decode_price_cache(&encoded_table).ok_or("decode_price_cache failed")?;
    assert_eq!(decoded.fetched_at_ms, original.fetched_at_ms);
    assert_eq!(decoded.rates, table.rates);
    assert_eq!(decoded.extras, table.extras);
    assert_eq!(decoded.namespaces, table.namespaces);
    Ok(())
}
