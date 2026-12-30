//! Typed streaming parser for `OpenRouter`'s unified model catalog (Spec 03).
//!
//! Entries stream out of the top-level `"data"` array one object at a time using typed
//! `serde::de::Visitor` implementations and `IgnoredAny` for unknown fields, avoiding
//! `serde_json::Value` and `serde_json::Map` allocations. An entry or field of unexpected
//! JSON type is skipped instead of failing the whole list.

use std::fmt;

use serde::Deserialize;
use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::registry_parse_lenient::{
    LenientArchitecture, LenientCount, LenientFirstVoice, LenientPricing, LenientString,
    LenientSupportedParams, LenientTopProvider, ParsedArchitecture, ParsedTopProvider, drain_seq,
};
use crate::registry::{CatalogEntry, Modality, ModalitySet, ModelExtras, ModelRates};

/// Upper bound on catalog entries retained from a single remote payload.
const MAX_CATALOG_ENTRIES: usize = 65_536;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum DocKey {
    Data,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum EntryKey {
    Id,
    Pricing,
    Architecture,
    SupportedParameters,
    ContextLength,
    TopProvider,
    SupportedVoices,
    #[serde(other)]
    Other,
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

#[derive(Default)]
struct LenientEntry(Option<CatalogEntry>);

impl<'de> Deserialize<'de> for LenientEntry {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EntryVisitor;
        impl<'de> Visitor<'de> for EntryVisitor {
            type Value = LenientEntry;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientEntry(None))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
                drain_seq(seq)?;
                Ok(LenientEntry(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut id = None;
                let mut pricing = None;
                let mut architecture = None;
                let mut supported_params = None;
                let mut context_length = None;
                let mut top_provider = ParsedTopProvider::default();
                let mut voice = None;

                while let Some(key) = map.next_key::<EntryKey>()? {
                    match key {
                        EntryKey::Id => id = map.next_value::<LenientString>()?.0,
                        EntryKey::Pricing => pricing = map.next_value::<LenientPricing>()?.0,
                        EntryKey::Architecture => {
                            architecture = map.next_value::<LenientArchitecture>()?.0;
                        }
                        EntryKey::SupportedParameters => {
                            supported_params = map.next_value::<LenientSupportedParams>()?.0;
                        }
                        EntryKey::ContextLength => {
                            context_length = map.next_value::<LenientCount>()?.0;
                        }
                        EntryKey::TopProvider => {
                            top_provider = map.next_value::<LenientTopProvider>()?.0;
                        }
                        EntryKey::SupportedVoices => {
                            voice = map.next_value::<LenientFirstVoice>()?.0;
                        }
                        EntryKey::Other => {
                            map.next_value::<IgnoredAny>()?;
                        }
                    }
                }

                let (Some(id), Some(p)) = (id, pricing) else {
                    return Ok(LenientEntry(None));
                };
                if id.trim().is_empty() {
                    return Ok(LenientEntry(None));
                }
                let (input_mods, output_mods) =
                    architecture.map_or((None, None), ParsedArchitecture::into_modalities);
                let Some((input, output)) = token_rates(output_mods, p.prompt, p.completion) else {
                    return Ok(LenientEntry(None));
                };
                let (reasoning, supports_tools) =
                    supported_params.map_or((None, None), |(r, t)| (Some(r), Some(t)));
                let rates = ModelRates {
                    input_per_mtok: input,
                    output_per_mtok: output,
                    cached_input_per_mtok: p.input_cache_read,
                    cache_write_per_mtok: p.input_cache_write,
                    cache_write_1h_per_mtok: p.input_cache_write_1h,
                    reasoning_per_mtok: p.internal_reasoning,
                    context_tokens: context_length
                        .filter(|&c| c > 0)
                        .or_else(|| top_provider.context_length.filter(|&c| c > 0)),
                    reasoning,
                    supports_tools,
                    max_output_tokens: top_provider.max_completion_tokens.filter(|&c| c > 0),
                    input_modalities: input_mods,
                    output_modalities: output_mods,
                    ..ModelRates::default()
                };
                Ok(LenientEntry(Some(CatalogEntry {
                    namespace: Some("openrouter".to_owned()),
                    id,
                    rates,
                    extras: ModelExtras {
                        voice,
                        ..ModelExtras::default()
                    },
                })))
            }
        }
        deserializer.deserialize_any(EntryVisitor)
    }
}

struct EntrySeqSeed;

impl<'de> DeserializeSeed<'de> for EntrySeqSeed {
    type Value = Vec<CatalogEntry>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct EntrySeqVisitor;
        impl<'de> Visitor<'de> for EntrySeqVisitor {
            type Value = Vec<CatalogEntry>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a sequence of OpenRouter model entries")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(entry) = seq.next_element::<LenientEntry>()? {
                    if let Some(parsed) = entry.0 {
                        if out.len() >= MAX_CATALOG_ENTRIES {
                            drain_seq(seq)?;
                            break;
                        }
                        out.push(parsed);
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
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an OpenRouter catalog JSON object")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut entries = Vec::new();
            while let Some(key) = map.next_key::<DocKey>()? {
                match key {
                    DocKey::Data => entries = map.next_value_seed(EntrySeqSeed)?,
                    DocKey::Other => {
                        map.next_value::<IgnoredAny>()?;
                    }
                }
            }
            Ok(entries)
        }
    }
    let text = std::str::from_utf8(body).map_err(serde::de::Error::custom)?;
    let mut de = serde_json::Deserializer::from_str(text);
    let entries = Deserializer::deserialize_map(&mut de, CatalogDocVisitor)?;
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
