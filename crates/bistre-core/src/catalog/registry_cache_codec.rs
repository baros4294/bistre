//! Thin manual JSON codec for the on-disk [`PriceCache`] so `ModelRates`, `TierRates`, and
//! `ModelExtras` do not emit large `serde_derive` visitors in `bistre-daemon` or `libbistre_ffi.so`.

use std::collections::{BTreeSet, HashMap};

use serde_json::{Map, Value, json};

use super::registry::{ModalitySet, ModelExtras, ModelRates, PriceCache, TierRates};
use crate::effort_levels::EffortSet;

fn opt_i64(m: &Map<String, Value>, k: &str) -> Option<i64> {
    m.get(k)?.as_i64()
}

fn opt_u32(m: &Map<String, Value>, k: &str) -> Option<u32> {
    match u32::try_from(m.get(k)?.as_u64()?) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn opt_u8(m: &Map<String, Value>, k: &str) -> Option<u8> {
    match u8::try_from(m.get(k)?.as_u64()?) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn opt_u64(m: &Map<String, Value>, k: &str) -> Option<u64> {
    m.get(k)?.as_u64()
}

fn opt_bool(m: &Map<String, Value>, k: &str) -> Option<bool> {
    m.get(k)?.as_bool()
}

fn str_vec(m: &Map<String, Value>, k: &str) -> Vec<String> {
    m.get(k)
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect()
        })
}

fn u32_vec(m: &Map<String, Value>, k: &str) -> Vec<u32> {
    m.get(k)
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |arr| {
            arr.iter()
                .filter_map(|v| match u32::try_from(v.as_u64()?) {
                    Ok(n) => Some(n),
                    Err(_) => None,
                })
                .collect()
        })
}

fn tiers_to_value(t: &TierRates) -> Value {
    json!({
        "priority_input_per_mtok": t.priority_input_per_mtok,
        "priority_output_per_mtok": t.priority_output_per_mtok,
        "flex_input_per_mtok": t.flex_input_per_mtok,
        "flex_output_per_mtok": t.flex_output_per_mtok,
        "fast_speed_bps": t.fast_speed_bps,
        "long_context_threshold_tokens": t.long_context_threshold_tokens,
        "long_context_input_per_mtok": t.long_context_input_per_mtok,
        "long_context_output_per_mtok": t.long_context_output_per_mtok,
        "long_context_cached_input_per_mtok": t.long_context_cached_input_per_mtok,
        "long_context_cache_write_per_mtok": t.long_context_cache_write_per_mtok,
    })
}

fn tiers_from_obj(m: &Map<String, Value>) -> TierRates {
    TierRates {
        priority_input_per_mtok: opt_i64(m, "priority_input_per_mtok"),
        priority_output_per_mtok: opt_i64(m, "priority_output_per_mtok"),
        flex_input_per_mtok: opt_i64(m, "flex_input_per_mtok"),
        flex_output_per_mtok: opt_i64(m, "flex_output_per_mtok"),
        fast_speed_bps: opt_u32(m, "fast_speed_bps"),
        long_context_threshold_tokens: opt_u64(m, "long_context_threshold_tokens"),
        long_context_input_per_mtok: opt_i64(m, "long_context_input_per_mtok"),
        long_context_output_per_mtok: opt_i64(m, "long_context_output_per_mtok"),
        long_context_cached_input_per_mtok: opt_i64(m, "long_context_cached_input_per_mtok"),
        long_context_cache_write_per_mtok: opt_i64(m, "long_context_cache_write_per_mtok"),
    }
}

fn rates_to_value(r: &ModelRates) -> Value {
    let mut obj = Map::new();
    obj.insert("input_per_mtok".to_owned(), json!(r.input_per_mtok));
    obj.insert("output_per_mtok".to_owned(), json!(r.output_per_mtok));
    obj.insert(
        "cached_input_per_mtok".to_owned(),
        json!(r.cached_input_per_mtok),
    );
    obj.insert(
        "cache_write_per_mtok".to_owned(),
        json!(r.cache_write_per_mtok),
    );
    obj.insert(
        "cache_write_1h_per_mtok".to_owned(),
        json!(r.cache_write_1h_per_mtok),
    );
    obj.insert("reasoning_per_mtok".to_owned(), json!(r.reasoning_per_mtok));
    obj.insert("context_tokens".to_owned(), json!(r.context_tokens));
    obj.insert("reasoning".to_owned(), json!(r.reasoning));
    obj.insert(
        "effort_levels".to_owned(),
        json!(r.effort_levels.map(EffortSet::bits)),
    );
    obj.insert("max_output_tokens".to_owned(), json!(r.max_output_tokens));
    obj.insert(
        "input_modalities".to_owned(),
        json!(r.input_modalities.map(ModalitySet::bits)),
    );
    obj.insert(
        "output_modalities".to_owned(),
        json!(r.output_modalities.map(ModalitySet::bits)),
    );
    obj.insert("per_image_micros".to_owned(), json!(r.per_image_micros));
    obj.insert(
        "per_video_second_micros".to_owned(),
        json!(r.per_video_second_micros),
    );
    obj.insert("max_video_seconds".to_owned(), json!(r.max_video_seconds));
    obj.insert("per_mchar_micros".to_owned(), json!(r.per_mchar_micros));
    obj.insert(
        "image_output_per_mtok".to_owned(),
        json!(r.image_output_per_mtok),
    );
    obj.insert(
        "audio_output_per_mtok".to_owned(),
        json!(r.audio_output_per_mtok),
    );
    obj.insert("per_search_micros".to_owned(), json!(r.per_search_micros));
    obj.insert(
        "per_code_session_micros".to_owned(),
        json!(r.per_code_session_micros),
    );
    if let Some(t) = &r.tiers {
        obj.insert("tiers".to_owned(), tiers_to_value(t));
    }
    Value::Object(obj)
}

fn rates_from_obj(m: &Map<String, Value>) -> ModelRates {
    ModelRates {
        input_per_mtok: opt_i64(m, "input_per_mtok").unwrap_or(0),
        output_per_mtok: opt_i64(m, "output_per_mtok").unwrap_or(0),
        cached_input_per_mtok: opt_i64(m, "cached_input_per_mtok"),
        cache_write_per_mtok: opt_i64(m, "cache_write_per_mtok"),
        cache_write_1h_per_mtok: opt_i64(m, "cache_write_1h_per_mtok"),
        reasoning_per_mtok: opt_i64(m, "reasoning_per_mtok"),
        context_tokens: opt_u32(m, "context_tokens"),
        reasoning: opt_bool(m, "reasoning"),
        effort_levels: opt_u8(m, "effort_levels").map(EffortSet::from_bits),
        max_output_tokens: opt_u32(m, "max_output_tokens"),
        input_modalities: opt_u8(m, "input_modalities").map(ModalitySet::from_bits),
        output_modalities: opt_u8(m, "output_modalities").map(ModalitySet::from_bits),
        per_image_micros: opt_i64(m, "per_image_micros"),
        per_video_second_micros: opt_i64(m, "per_video_second_micros"),
        max_video_seconds: opt_u32(m, "max_video_seconds"),
        per_mchar_micros: opt_i64(m, "per_mchar_micros"),
        image_output_per_mtok: opt_i64(m, "image_output_per_mtok"),
        audio_output_per_mtok: opt_i64(m, "audio_output_per_mtok"),
        per_search_micros: opt_i64(m, "per_search_micros"),
        per_code_session_micros: opt_i64(m, "per_code_session_micros"),
        tiers: m
            .get("tiers")
            .and_then(Value::as_object)
            .map(|t| Box::new(tiers_from_obj(t))),
    }
}

fn extras_to_value(e: &ModelExtras) -> Value {
    json!({
        "voice": e.voice,
        "aspect_ratios": e.aspect_ratios,
        "resolutions": e.resolutions,
        "durations_s": e.durations_s,
    })
}

fn extras_from_obj(m: &Map<String, Value>) -> ModelExtras {
    ModelExtras {
        voice: m.get("voice").and_then(Value::as_str).map(str::to_owned),
        aspect_ratios: str_vec(m, "aspect_ratios"),
        resolutions: str_vec(m, "resolutions"),
        durations_s: u32_vec(m, "durations_s"),
    }
}

pub(super) fn encode_price_cache(cache: &PriceCache) -> serde_json::Result<Vec<u8>> {
    let rates: Map<String, Value> = cache
        .rates
        .iter()
        .map(|(k, v)| (k.clone(), rates_to_value(v)))
        .collect();
    let extras: Map<String, Value> = cache
        .extras
        .iter()
        .map(|(k, v)| (k.clone(), extras_to_value(v)))
        .collect();
    let namespaces: Vec<Value> = cache
        .namespaces
        .iter()
        .map(|s| Value::String(s.clone()))
        .collect();
    serde_json::to_vec(&json!({
        "format": cache.format,
        "fetched_at_ms": cache.fetched_at_ms,
        "rates": rates,
        "extras": extras,
        "namespaces": namespaces,
    }))
}

pub(super) fn decode_price_cache(text: &str) -> Option<PriceCache> {
    let Ok(val) = serde_json::from_str::<Value>(text) else {
        return None;
    };
    let m = val.as_object()?;
    let format = opt_u32(m, "format")?;
    let fetched_at_ms = opt_i64(m, "fetched_at_ms")?;
    let rates_obj = m.get("rates")?.as_object()?;
    let mut rates = HashMap::with_capacity(rates_obj.len());
    for (k, v) in rates_obj {
        rates.insert(k.clone(), rates_from_obj(v.as_object()?));
    }
    let extras_obj = m.get("extras")?.as_object()?;
    let mut extras = HashMap::with_capacity(extras_obj.len());
    for (k, v) in extras_obj {
        extras.insert(k.clone(), extras_from_obj(v.as_object()?));
    }
    let ns_arr = m.get("namespaces")?.as_array()?;
    let mut namespaces = BTreeSet::new();
    for item in ns_arr {
        namespaces.insert(item.as_str()?.to_owned());
    }
    Some(PriceCache {
        format,
        fetched_at_ms,
        rates,
        extras,
        namespaces,
    })
}
