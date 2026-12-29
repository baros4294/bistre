//! Typed streaming parser for `OpenRouter`'s unified model catalog (Spec 03).
//!
//! Entries stream out of the top-level `"data"` array one object at a time using typed
//! `serde::de::Visitor` implementations and `IgnoredAny` for unknown fields, avoiding
//! `serde_json::Value` and `serde_json::Map` allocations. An entry or field of unexpected
//! JSON type is skipped instead of failing the whole list.

use std::fmt;

use serde::Deserialize;
use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::registry::{
    CatalogEntry, Modality, ModalitySet, ModelExtras, ModelRates, parse_decimal_scaled,
};

const MICRO_SCALE: u32 = 12;
const MICRO_FACTOR: i64 = 1_000_000_000_000;

fn drain_seq<'de, A: SeqAccess<'de>>(mut seq: A) -> Result<(), A::Error> {
    while seq.next_element::<IgnoredAny>()?.is_some() {}
    Ok(())
}

fn drain_map<'de, A: MapAccess<'de>>(mut map: A) -> Result<(), A::Error> {
    while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
    Ok(())
}

macro_rules! skip_json {
    ($($kind:ident),+ $(,)?) => {
        $(skip_json!(@one $kind);)+
    };
    (@scalar $method:ident, $arg:ty) => {
        fn $method<E: serde::de::Error>(self, _: $arg) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
    };
    (@one bool) => { skip_json!(@scalar visit_bool, bool); };
    (@one i64) => { skip_json!(@scalar visit_i64, i64); };
    (@one u64) => { skip_json!(@scalar visit_u64, u64); };
    (@one f64) => { skip_json!(@scalar visit_f64, f64); };
    (@one str) => { skip_json!(@scalar visit_str, &str); };
    (@one unit) => {
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
    };
    (@one seq) => {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            drain_seq(seq)?;
            Ok(Self::Value::default())
        }
    };
    (@one map) => {
        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            drain_map(map)?;
            Ok(Self::Value::default())
        }
    };
}

macro_rules! impl_lenient {
    ($ty:ty, skip($($skip:ident),+ $(,)?), { $($body:item)+ }) => {
        impl<'de> Deserialize<'de> for $ty {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct V;
                impl<'de> Visitor<'de> for V {
                    type Value = $ty;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("any JSON value")
                    }
                    $($body)+
                    skip_json!($($skip),+);
                }
                deserializer.deserialize_any(V)
            }
        }
    };
}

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

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum PricingKey {
    Prompt,
    Completion,
    InputCacheRead,
    InputCacheWrite,
    #[serde(rename = "input_cache_write_1h")]
    InputCacheWrite1h,
    InternalReasoning,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ArchitectureKey {
    Modality,
    InputModalities,
    OutputModalities,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum TopProviderKey {
    ContextLength,
    MaxCompletionTokens,
    #[serde(other)]
    Other,
}

struct StrItemSeed<'a, F>(&'a mut F);

impl<'de, F: FnMut(&str)> DeserializeSeed<'de> for StrItemSeed<'_, F> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct V<'a, F>(&'a mut F);
        impl<'de, F: FnMut(&str)> Visitor<'de> for V<'_, F> {
            type Value = bool;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                (self.0)(v);
                Ok(true)
            }
            skip_json!(bool, i64, u64, f64, unit, seq, map);
        }
        deserializer.deserialize_any(V(self.0))
    }
}

fn read_str_seq<'de, A: SeqAccess<'de>>(
    mut seq: A,
    mut on_str: impl FnMut(&str),
) -> Result<bool, A::Error> {
    let mut valid = true;
    while let Some(is_str) = seq.next_element_seed(StrItemSeed(&mut on_str))? {
        valid &= is_str;
    }
    Ok(valid)
}

#[derive(Default)]
struct LenientString(Option<String>);

impl_lenient!(LenientString, skip(bool, i64, u64, f64, unit, seq, map), {
    fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LenientString(Some(v.to_owned())))
    }
    fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
        Ok(LenientString(Some(v)))
    }
});

#[derive(Default)]
struct LenientCount(Option<u32>);

impl_lenient!(LenientCount, skip(bool, f64, str, unit, seq, map), {
    fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
        Ok(LenientCount(crate::ok_opt(u32::try_from(v))))
    }
    fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
        Ok(LenientCount(crate::ok_opt(u32::try_from(v))))
    }
});

#[derive(Default)]
struct LenientPerMillion(Option<i64>);

impl_lenient!(LenientPerMillion, skip(bool, unit, seq, map), {
    fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LenientPerMillion(parse_decimal_scaled(v, MICRO_SCALE)))
    }
    fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
        let scaled = crate::ok_opt(i64::try_from(v)).and_then(|n| n.checked_mul(MICRO_FACTOR));
        Ok(LenientPerMillion(scaled))
    }
    fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
        let scaled = (v >= 0).then(|| v.checked_mul(MICRO_FACTOR)).flatten();
        Ok(LenientPerMillion(scaled))
    }
    fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Self::Value, E> {
        let scaled = if v.is_finite() {
            parse_decimal_scaled(&v.to_string(), MICRO_SCALE)
        } else {
            None
        };
        Ok(LenientPerMillion(scaled))
    }
});

#[derive(Default)]
struct LenientModalities(Option<ModalitySet>);

impl_lenient!(
    LenientModalities,
    skip(bool, i64, u64, f64, str, unit, map),
    {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            let mut bits = 0u8;
            let valid = read_str_seq(seq, |s| {
                bits |= std::iter::once(s).collect::<ModalitySet>().bits();
            })?;
            Ok(LenientModalities(
                valid.then(|| ModalitySet::from_bits(bits)),
            ))
        }
    }
);

#[derive(Default)]
struct LenientSupportedParams(Option<(bool, bool)>);

impl_lenient!(
    LenientSupportedParams,
    skip(bool, i64, u64, f64, str, unit, map),
    {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            let mut has_reasoning = false;
            let mut has_tools = false;
            let valid = read_str_seq(seq, |s| {
                has_reasoning |=
                    matches!(s, "reasoning" | "include_reasoning" | "reasoning_effort");
                has_tools |= matches!(s, "tools" | "tool_choice" | "parallel_tool_calls");
            })?;
            Ok(LenientSupportedParams(
                valid.then_some((has_reasoning, has_tools)),
            ))
        }
    }
);

#[derive(Default)]
struct LenientFirstVoice(Option<String>);

impl_lenient!(
    LenientFirstVoice,
    skip(bool, i64, u64, f64, str, unit, map),
    {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            let mut first = None;
            let valid = read_str_seq(seq, |s| {
                if first.is_none() {
                    first = Some(s.to_owned());
                }
            })?;
            Ok(LenientFirstVoice(if valid { first } else { None }))
        }
    }
);

#[derive(Default)]
struct ParsedPricing {
    prompt: Option<i64>,
    completion: Option<i64>,
    input_cache_read: Option<i64>,
    input_cache_write: Option<i64>,
    input_cache_write_1h: Option<i64>,
    internal_reasoning: Option<i64>,
}

#[derive(Default)]
struct LenientPricing(Option<ParsedPricing>);

impl_lenient!(LenientPricing, skip(bool, i64, u64, f64, str, unit, seq), {
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut out = ParsedPricing::default();
        while let Some(key) = map.next_key::<PricingKey>()? {
            match key {
                PricingKey::Prompt => out.prompt = map.next_value::<LenientPerMillion>()?.0,
                PricingKey::Completion => {
                    out.completion = map.next_value::<LenientPerMillion>()?.0;
                }
                PricingKey::InputCacheRead => {
                    out.input_cache_read = map.next_value::<LenientPerMillion>()?.0;
                }
                PricingKey::InputCacheWrite => {
                    out.input_cache_write = map.next_value::<LenientPerMillion>()?.0;
                }
                PricingKey::InputCacheWrite1h => {
                    out.input_cache_write_1h = map.next_value::<LenientPerMillion>()?.0;
                }
                PricingKey::InternalReasoning => {
                    out.internal_reasoning = map.next_value::<LenientPerMillion>()?.0;
                }
                PricingKey::Other => {
                    map.next_value::<IgnoredAny>()?;
                }
            }
        }
        Ok(LenientPricing(Some(out)))
    }
});

#[derive(Default)]
struct ParsedArchitecture {
    modality: Option<String>,
    input_modalities: Option<ModalitySet>,
    output_modalities: Option<ModalitySet>,
}

impl ParsedArchitecture {
    fn into_modalities(self) -> (Option<ModalitySet>, Option<ModalitySet>) {
        let (fallback_in, fallback_out) = self
            .modality
            .as_deref()
            .and_then(|s| s.split_once("->"))
            .map_or((None, None), |(lhs, rhs)| {
                (
                    Some(lhs.split('+').collect::<ModalitySet>()),
                    Some(rhs.split('+').collect::<ModalitySet>()),
                )
            });
        (
            self.input_modalities.or(fallback_in),
            self.output_modalities.or(fallback_out),
        )
    }
}

#[derive(Default)]
struct LenientArchitecture(Option<ParsedArchitecture>);

impl_lenient!(
    LenientArchitecture,
    skip(bool, i64, u64, f64, str, unit, seq),
    {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut out = ParsedArchitecture::default();
            while let Some(key) = map.next_key::<ArchitectureKey>()? {
                match key {
                    ArchitectureKey::Modality => {
                        out.modality = map.next_value::<LenientString>()?.0;
                    }
                    ArchitectureKey::InputModalities => {
                        out.input_modalities = map.next_value::<LenientModalities>()?.0;
                    }
                    ArchitectureKey::OutputModalities => {
                        out.output_modalities = map.next_value::<LenientModalities>()?.0;
                    }
                    ArchitectureKey::Other => {
                        map.next_value::<IgnoredAny>()?;
                    }
                }
            }
            Ok(LenientArchitecture(Some(out)))
        }
    }
);

#[derive(Default)]
struct ParsedTopProvider {
    context_length: Option<u32>,
    max_completion_tokens: Option<u32>,
}

#[derive(Default)]
struct LenientTopProvider(ParsedTopProvider);

impl_lenient!(
    LenientTopProvider,
    skip(bool, i64, u64, f64, str, unit, seq),
    {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut out = ParsedTopProvider::default();
            while let Some(key) = map.next_key::<TopProviderKey>()? {
                match key {
                    TopProviderKey::ContextLength => {
                        out.context_length = map.next_value::<LenientCount>()?.0;
                    }
                    TopProviderKey::MaxCompletionTokens => {
                        out.max_completion_tokens = map.next_value::<LenientCount>()?.0;
                    }
                    TopProviderKey::Other => {
                        map.next_value::<IgnoredAny>()?;
                    }
                }
            }
            Ok(LenientTopProvider(out))
        }
    }
);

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

impl_lenient!(LenientEntry, skip(bool, i64, u64, f64, str, unit, seq), {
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
                EntryKey::ContextLength => context_length = map.next_value::<LenientCount>()?.0,
                EntryKey::TopProvider => {
                    top_provider = map.next_value::<LenientTopProvider>()?.0;
                }
                EntryKey::SupportedVoices => voice = map.next_value::<LenientFirstVoice>()?.0,
                EntryKey::Other => {
                    map.next_value::<IgnoredAny>()?;
                }
            }
        }

        let (Some(id), Some(p)) = (id, pricing) else {
            return Ok(LenientEntry(None));
        };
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
});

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
    let mut de = serde_json::Deserializer::from_slice(body);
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
