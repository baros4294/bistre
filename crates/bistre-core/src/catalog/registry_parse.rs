//! Typed view of `OpenRouter`'s unified model catalog (Spec 03).
//!
//! Entries are streamed out of the top-level `"data"` array one object at a time so a
//! multi-megabyte catalog never retains a full `serde_json::Value` tree. An entry or field of
//! unexpected shape is skipped instead of failing the whole list.

use serde::de::{DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use crate::registry::{
    CatalogEntry, Modality, ModalitySet, ModelExtras, ModelRates, parse_decimal_scaled,
};

type JsonMap = serde_json::Map<String, Value>;

fn modalities(names: Option<Vec<String>>) -> Option<ModalitySet> {
    names.map(|n| n.iter().map(String::as_str).collect())
}

fn map_obj<'a>(map: &'a JsonMap, key: &str) -> Option<&'a JsonMap> {
    map.get(key)?.as_object()
}

fn map_str<'a>(map: &'a JsonMap, key: &str) -> Option<&'a str> {
    map.get(key)?.as_str()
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

fn parse_openrouter_entry(item: &JsonMap) -> Option<CatalogEntry> {
    let id = map_str(item, "id")?.to_owned();
    let p = map_obj(item, "pricing")?;
    let arch = map_obj(item, "architecture");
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
    let reasoning =
        map_strings(item, "supported_parameters").map(|f| f.iter().any(|t| t == "reasoning"));
    let rates = ModelRates {
        input_per_mtok: input,
        output_per_mtok: output,
        cached_input_per_mtok: map_per_million(p, "input_cache_read"),
        cache_write_per_mtok: map_per_million(p, "input_cache_write"),
        cache_write_1h_per_mtok: map_per_million(p, "input_cache_write_1h"),
        context_tokens: map_count(item, "context_length").filter(|&c| c > 0),
        reasoning,
        max_output_tokens: map_obj(item, "top_provider")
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
            voice: map_strings(item, "supported_voices").and_then(|v| v.into_iter().next()),
            ..ModelExtras::default()
        },
    })
}

struct EntrySeqSeed;

impl<'de> DeserializeSeed<'de> for EntrySeqSeed {
    type Value = Vec<CatalogEntry>;

    fn deserialize<D: serde::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct EntrySeqVisitor;
        impl<'de> Visitor<'de> for EntrySeqVisitor {
            type Value = Vec<CatalogEntry>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a sequence of OpenRouter model entries")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(val) = seq.next_element::<Value>()? {
                    if let Some(item) = val.as_object()
                        && let Some(entry) = parse_openrouter_entry(item)
                    {
                        out.push(entry);
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_seq(EntrySeqVisitor)
    }
}

fn parse_openrouter_doc(body: &[u8]) -> serde_json::Result<Vec<CatalogEntry>> {
    struct CatalogDocVisitor;
    impl<'de> Visitor<'de> for CatalogDocVisitor {
        type Value = Vec<CatalogEntry>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("an OpenRouter catalog JSON object")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut entries = Vec::new();
            while let Some(key) = map.next_key::<String>()? {
                if key == "data" {
                    entries = map.next_value_seed(EntrySeqSeed)?;
                } else {
                    map.next_value::<IgnoredAny>()?;
                }
            }
            Ok(entries)
        }
    }
    let mut de = serde_json::Deserializer::from_slice(body);
    let entries = serde::Deserializer::deserialize_map(&mut de, CatalogDocVisitor)?;
    de.end()?;
    Ok(entries)
}

/// Parses `OpenRouter`'s raw catalog JSON; an unreadable document yields an empty list.
pub(crate) fn parse_openrouter_catalog(body: &[u8]) -> Vec<CatalogEntry> {
    parse_openrouter_doc(body).unwrap_or_else(|err| {
        tracing::warn!(%err, "openrouter price list unreadable");
        Vec::new()
    })
}
