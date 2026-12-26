//! Typed views of the public model catalogs (Spec 03).
//!
//! Only the fields used here are read; every other field is skipped without allocating, so a
//! multi-megabyte list never becomes a full `serde_json::Value` tree. An entry or field of
//! unexpected shape is skipped instead of failing the whole list.

use bistre_protocol::ReasoningEffort;
use serde::Deserialize;
use serde_json::{Value, value::RawValue};

use crate::effort_levels::EffortSet;
use crate::registry::{
    CatalogEntry, MAX_MEDIA_CHOICES, Modality, ModalitySet, ModelExtras, ModelRates,
    parse_decimal_scaled,
};

fn modalities(names: Option<Vec<String>>) -> Option<ModalitySet> {
    names.map(|n| n.iter().map(String::as_str).collect())
}

#[derive(Deserialize)]
struct RawDataDoc {
    #[serde(default)]
    data: Vec<Box<RawValue>>,
}

fn raw_to_map(raw: &RawValue) -> Option<JsonMap> {
    match serde_json::from_str::<Value>(raw.get()) {
        Ok(Value::Object(map)) => Some(map),
        _ => None,
    }
}

fn map_obj<'a>(map: &'a JsonMap, key: &str) -> Option<&'a JsonMap> {
    map.get(key)?.as_object()
}

fn map_i64_vec(map: &JsonMap, key: &str) -> Option<Vec<i64>> {
    let arr = map.get(key)?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        out.push(item.as_i64()?);
    }
    Some(out)
}

/// A catalog's picture shape: `<w>:<h>` with plain decimals (`9:19.5`).
fn is_aspect_ratio(v: &str) -> bool {
    let number = |s: &str| {
        !s.is_empty()
            && s.len() <= 6
            && s.bytes().all(|b| b.is_ascii_digit() || b == b'.')
            && s.parse::<f64>().is_ok_and(|n| n > 0.0)
    };
    v.split_once(':')
        .is_some_and(|(w, h)| number(w) && number(h))
}

/// A catalog's size tier: letters, digits, and dots, at most 8 (`1K`, `1.5K`, `720p`).
fn is_resolution(v: &str) -> bool {
    !v.is_empty() && v.len() <= 8 && v.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.')
}

/// Keeps the valid values once each, in the catalog's order, bounded.
fn choices(values: Option<Vec<String>>, valid: fn(&str) -> bool) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for v in values.into_iter().flatten() {
        let v = v.trim().to_owned();
        if valid(&v) && !out.contains(&v) && out.len() < MAX_MEDIA_CHOICES {
            out.push(v);
        }
    }
    out
}

type JsonMap = serde_json::Map<String, Value>;

fn map_str<'a>(map: &'a JsonMap, key: &str) -> Option<&'a str> {
    map.get(key)?.as_str()
}

fn map_bool(map: &JsonMap, key: &str) -> Option<bool> {
    map.get(key)?.as_bool()
}

fn map_count(map: &JsonMap, key: &str) -> Option<u32> {
    let v = map.get(key)?.as_u64()?;
    match u32::try_from(v) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn map_strings(map: &JsonMap, key: &str) -> Option<Vec<String>> {
    let arr = map.get(key)?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        out.push(item.as_str()?.to_owned());
    }
    Some(out)
}

fn value_decimal_scaled(val: &Value, scale: u32) -> Option<i64> {
    match val {
        Value::String(s) => parse_decimal_scaled(s, scale),
        Value::Number(n) => parse_decimal_scaled(&n.to_string(), scale),
        _ => None,
    }
}

fn map_per_million(map: &JsonMap, key: &str) -> Option<i64> {
    value_decimal_scaled(map.get(key)?, 12)
}

fn map_per_unit(map: &JsonMap, key: &str) -> Option<i64> {
    value_decimal_scaled(map.get(key)?, 6)
}

fn map_search_max(map: &JsonMap, key: &str) -> Option<i64> {
    let obj = map.get(key)?.as_object()?;
    let mut best: Option<i64> = None;
    for val in obj.values() {
        let scaled = value_decimal_scaled(val, 6)?;
        best = Some(best.map_or(scaled, |cur| cur.max(scaled)));
    }
    best
}

/// Parses one source's raw JSON; an unreadable list yields none.
pub(crate) fn parse_source(source: &str, body: &[u8]) -> Vec<CatalogEntry> {
    let parsed = match source {
        "openrouter" => parse_openrouter(body),
        "openrouter_videos" => parse_openrouter_videos(body),
        "openrouter_images" => parse_openrouter_images(body),
        "litellm" => parse_litellm(body),
        _ => return Vec::new(),
    };
    parsed.unwrap_or_else(|err| {
        tracing::warn!(source, %err, "price list unreadable");
        Vec::new()
    })
}

/// A model with no text output may lack token prices (it is billed per image, second, or
/// character); a model that writes text needs both token prices to be priced at all.
fn token_rates(
    output: Option<ModalitySet>,
    input: Option<i64>,
    out: Option<i64>,
) -> Option<(i64, i64)> {
    match (input, out) {
        (Some(i), Some(o)) => Some((i, o)),
        _ if output.is_some_and(|m| !m.contains(Modality::Text)) => {
            Some((input.unwrap_or(0), out.unwrap_or(0)))
        }
        _ => None,
    }
}

fn utf8_body(body: &[u8]) -> serde_json::Result<&str> {
    std::str::from_utf8(body).map_err(|err| {
        serde_json::Error::io(std::io::Error::new(std::io::ErrorKind::InvalidData, err))
    })
}

fn parse_openrouter(body: &[u8]) -> serde_json::Result<Vec<CatalogEntry>> {
    let doc: RawDataDoc = serde_json::from_str(utf8_body(body)?)?;
    Ok(doc
        .data
        .iter()
        .filter_map(|raw| raw_to_map(raw))
        .filter_map(|item| {
            let id = map_str(&item, "id")?.to_owned();
            let p = map_obj(&item, "pricing")?;
            let arch = map_obj(&item, "architecture");
            let (input_mods, output_mods) = arch.map_or((None, None), |a| {
                (
                    modalities(map_strings(a, "input_modalities")),
                    modalities(map_strings(a, "output_modalities")),
                )
            });
            let (input, output) = token_rates(
                output_mods,
                map_per_million(p, "prompt"),
                map_per_million(p, "completion"),
            )?;
            let reasoning = map_strings(&item, "supported_parameters")
                .map(|f| f.iter().any(|t| t == "reasoning"));
            let rates = ModelRates {
                input_per_mtok: input,
                output_per_mtok: output,
                cached_input_per_mtok: map_per_million(p, "input_cache_read"),
                cache_write_per_mtok: map_per_million(p, "input_cache_write"),
                cache_write_1h_per_mtok: map_per_million(p, "input_cache_write_1h"),
                context_tokens: map_count(&item, "context_length").filter(|&c| c > 0),
                reasoning,
                max_output_tokens: map_obj(&item, "top_provider")
                    .and_then(|t| map_count(t, "max_completion_tokens"))
                    .filter(|&c| c > 0),
                input_modalities: input_mods,
                output_modalities: output_mods,
                ..ModelRates::default()
            };
            Some(CatalogEntry {
                namespace: Some("openrouter".to_owned()),
                id,
                rates,
                extras: ModelExtras {
                    voice: map_strings(&item, "supported_voices")
                        .and_then(|v| v.into_iter().next()),
                    ..ModelExtras::default()
                },
            })
        })
        .collect())
}

/// Per-second SKUs are the keys naming a second; `cents_` keys are in US cents. The reserve
/// uses the dearest one (an upper bound over resolutions and audio on or off).
fn dearest_per_second_micros(skus: &JsonMap) -> Option<i64> {
    skus.iter()
        .filter(|(key, _)| key.contains("second"))
        .filter_map(|(key, value)| {
            let scale = if key.starts_with("cents_") { 4 } else { 6 };
            value_decimal_scaled(value, scale)
        })
        .max()
}

fn parse_openrouter_videos(body: &[u8]) -> serde_json::Result<Vec<CatalogEntry>> {
    let doc: RawDataDoc = serde_json::from_str(utf8_body(body)?)?;
    Ok(doc
        .data
        .iter()
        .filter_map(|raw| raw_to_map(raw))
        .filter_map(|item| {
            let id = map_str(&item, "id")?.to_owned();
            // A negative length (`-1`) means the model picks; it is no choice.
            let mut lengths: Vec<u32> = map_i64_vec(&item, "supported_durations")
                .into_iter()
                .flatten()
                .filter_map(|s| match u32::try_from(s) {
                    Ok(v) if v > 0 => Some(v),
                    _ => None,
                })
                .collect();
            lengths.sort_unstable();
            lengths.dedup();
            lengths.truncate(MAX_MEDIA_CHOICES);
            let longest = lengths.last().copied();
            Some(CatalogEntry {
                namespace: Some("openrouter".to_owned()),
                id,
                rates: ModelRates {
                    per_video_second_micros: map_obj(&item, "pricing_skus")
                        .and_then(dearest_per_second_micros),
                    max_video_seconds: longest,
                    output_modalities: Some(ModalitySet::of(&[Modality::Video])),
                    ..ModelRates::default()
                },
                extras: ModelExtras {
                    aspect_ratios: choices(
                        map_strings(&item, "supported_aspect_ratios"),
                        is_aspect_ratio,
                    ),
                    resolutions: choices(
                        map_strings(&item, "supported_resolutions"),
                        is_resolution,
                    ),
                    durations_s: lengths,
                    voice: None,
                },
            })
        })
        .collect())
}

fn parse_openrouter_images(body: &[u8]) -> serde_json::Result<Vec<CatalogEntry>> {
    let doc: RawDataDoc = serde_json::from_str(utf8_body(body)?)?;
    Ok(doc
        .data
        .iter()
        .filter_map(|raw| raw_to_map(raw))
        .filter_map(|item| {
            let id = map_str(&item, "id")?.to_owned();
            let arch = map_obj(&item, "architecture");
            let (input_mods, output_mods) = arch.map_or((None, None), |a| {
                (
                    modalities(map_strings(a, "input_modalities")),
                    modalities(map_strings(a, "output_modalities")),
                )
            });
            let params = map_obj(&item, "supported_parameters");
            let enum_values = |k: &str| {
                params
                    .and_then(|p| map_obj(p, k))
                    .and_then(|e| map_strings(e, "values"))
            };
            let (ratios, sizes) = (enum_values("aspect_ratio"), enum_values("resolution"));
            // This list has no prices: a model that also writes text gets only its choices
            // here, never a zero token price.
            let media_only = output_mods.is_some_and(|m| !m.contains(Modality::Text));
            let rates = if media_only {
                ModelRates {
                    input_modalities: input_mods,
                    output_modalities: output_mods,
                    ..ModelRates::default()
                }
            } else {
                ModelRates::default()
            };
            Some(CatalogEntry {
                namespace: Some("openrouter".to_owned()),
                id,
                rates,
                extras: ModelExtras {
                    aspect_ratios: choices(ratios, is_aspect_ratio),
                    resolutions: choices(sizes, is_resolution),
                    ..ModelExtras::default()
                },
            })
        })
        .collect())
}

/// Output kinds from `LiteLLM`'s `mode` when the entry has no modality list.
fn litellm_mode_output(mode: &str, audio_out: bool) -> Option<ModalitySet> {
    let one = |m| Some(ModalitySet::of(&[m]));
    match mode {
        "chat" | "responses" | "completion" if audio_out => {
            Some(ModalitySet::of(&[Modality::Text, Modality::Audio]))
        }
        "chat" | "responses" | "completion" | "audio_transcription" => one(Modality::Text),
        "image_generation" | "image_edit" => one(Modality::Image),
        "video_generation" => one(Modality::Video),
        "audio_speech" => one(Modality::Audio),
        _ => None,
    }
}

/// A model's effort levels: its listed `reasoning_effort_levels`, else every level minus the
/// ones a `supports_*` flag (or `thinking_always_on`, which rules out Off) says it lacks;
/// `None` when the entry says nothing about effort.
fn effort_levels(
    listed: Option<Vec<String>>,
    flags: [(Option<bool>, ReasoningEffort); 4],
) -> Option<EffortSet> {
    if let Some(names) = listed {
        let set: EffortSet = names
            .iter()
            .filter_map(|n| EffortSet::level_of(n))
            .collect();
        return (!set.is_empty()).then_some(set);
    }
    let mut set = EffortSet::ALL;
    let mut known = false;
    for (supported, level) in flags {
        if let Some(supported) = supported {
            known = true;
            if !supported {
                set.remove(&level);
            }
        }
    }
    known.then_some(set)
}

fn litellm_entry(key: String, spec: &JsonMap) -> Option<CatalogEntry> {
    use ReasoningEffort as E;
    let flag = |k: &str| map_bool(spec, k) == Some(true);
    let audio_out = flag("supports_audio_output");
    let output_mods = modalities(map_strings(spec, "supported_output_modalities"))
        .or_else(|| map_str(spec, "mode").and_then(|m| litellm_mode_output(m, audio_out)));
    let input_mods = modalities(map_strings(spec, "supported_modalities")).or_else(|| {
        let mut set = ModalitySet::of(&[Modality::Text]);
        for (on, m) in [
            (flag("supports_vision"), Modality::Image),
            (flag("supports_audio_input"), Modality::Audio),
            (flag("supports_pdf_input"), Modality::File),
        ] {
            if on {
                set.insert(m);
            }
        }
        Some(set)
    });
    let (input, output) = token_rates(
        output_mods,
        map_per_million(spec, "input_cost_per_token"),
        map_per_million(spec, "output_cost_per_token"),
    )?;
    let per_second = [
        "output_cost_per_second",
        "output_cost_per_video_per_second",
        "output_cost_per_second_480p",
        "output_cost_per_second_720p",
        "output_cost_per_second_1080p",
        "output_cost_per_second_2k",
        "output_cost_per_second_4k",
    ]
    .into_iter()
    .filter_map(|k| map_per_unit(spec, k))
    .max();
    let video = output_mods.is_some_and(|m| m.contains(Modality::Video));
    let namespace = map_str(spec, "litellm_provider").map(str::to_ascii_lowercase);
    let lc_in = map_per_million(spec, "input_cost_per_token_above_200k_tokens");
    let lc_out = map_per_million(spec, "output_cost_per_token_above_200k_tokens");
    let lc_read = map_per_million(spec, "cache_read_input_token_cost_above_200k_tokens");
    let lc_write = map_per_million(spec, "cache_creation_input_token_cost_above_200k_tokens");
    let lc_threshold =
        (lc_in.is_some() || lc_out.is_some() || lc_read.is_some() || lc_write.is_some())
            .then_some(200_000_u64);
    Some(CatalogEntry {
        namespace,
        id: key,
        rates: ModelRates {
            input_per_mtok: input,
            output_per_mtok: output,
            cached_input_per_mtok: map_per_million(spec, "cache_read_input_token_cost"),
            cache_write_per_mtok: map_per_million(spec, "cache_creation_input_token_cost"),
            cache_write_1h_per_mtok: map_per_million(
                spec,
                "cache_creation_input_token_cost_above_1hr",
            ),
            context_tokens: map_count(spec, "max_input_tokens")
                .or_else(|| map_count(spec, "max_tokens")),
            reasoning: map_bool(spec, "supports_reasoning"),
            effort_levels: effort_levels(
                map_strings(spec, "reasoning_effort_levels"),
                [
                    (map_bool(spec, "supports_none_reasoning_effort"), E::Off),
                    (
                        map_bool(spec, "supports_xhigh_reasoning_effort"),
                        E::ExtraHigh,
                    ),
                    (map_bool(spec, "supports_max_reasoning_effort"), E::Max),
                    (map_bool(spec, "thinking_always_on").map(|on| !on), E::Off),
                ],
            ),
            max_output_tokens: map_count(spec, "max_output_tokens"),
            input_modalities: input_mods,
            output_modalities: output_mods,
            per_image_micros: map_per_unit(spec, "output_cost_per_image"),
            per_video_second_micros: per_second.filter(|_| video),
            per_mchar_micros: map_per_million(spec, "input_cost_per_character"),
            per_search_micros: map_search_max(spec, "search_context_cost_per_query"),
            per_code_session_micros: map_per_unit(spec, "code_interpreter_cost_per_session"),
            image_output_per_mtok: map_per_million(spec, "output_cost_per_image_token"),
            audio_output_per_mtok: map_per_million(spec, "output_cost_per_audio_token"),
            tiers: crate::registry::TierRates {
                priority_input_per_mtok: map_per_million(spec, "input_cost_per_token_priority"),
                priority_output_per_mtok: map_per_million(spec, "output_cost_per_token_priority"),
                flex_input_per_mtok: map_per_million(spec, "input_cost_per_token_flex"),
                flex_output_per_mtok: map_per_million(spec, "output_cost_per_token_flex"),
                fast_speed_bps: None,
                long_context_threshold_tokens: lc_threshold,
                long_context_input_per_mtok: lc_in,
                long_context_output_per_mtok: lc_out,
                long_context_cached_input_per_mtok: lc_read,
                long_context_cache_write_per_mtok: lc_write,
            }
            .into_boxed_non_empty(),
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    })
}

fn parse_litellm(body: &[u8]) -> serde_json::Result<Vec<CatalogEntry>> {
    struct LiteLlmVisitor;
    impl<'de> serde::de::Visitor<'de> for LiteLlmVisitor {
        type Value = Vec<CatalogEntry>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a JSON object mapping model ids to specs")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            let mut out = Vec::new();
            while let Some((id, raw)) = map.next_entry::<String, Box<RawValue>>()? {
                if let Some(spec) = raw_to_map(&raw)
                    && let Some(entry) = litellm_entry(id, &spec)
                {
                    out.push(entry);
                }
            }
            Ok(out)
        }
    }
    let mut de = serde_json::Deserializer::from_str(utf8_body(body)?);
    serde::Deserializer::deserialize_map(&mut de, LiteLlmVisitor)
}
