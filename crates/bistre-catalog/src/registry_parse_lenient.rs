//! Lenient field visitors for streaming `OpenRouter` catalog JSON without DOM allocation.

use std::fmt;

use serde::Deserialize;
use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::registry::{ModalitySet, parse_decimal_scaled};

const MICRO_SCALE: u32 = 12;
const MICRO_FACTOR: i64 = 1_000_000_000_000;

pub(super) fn drain_seq<'de, A: SeqAccess<'de>>(mut seq: A) -> Result<(), A::Error> {
    while seq.next_element::<IgnoredAny>()?.is_some() {}
    Ok(())
}

pub(super) fn drain_map<'de, A: MapAccess<'de>>(mut map: A) -> Result<(), A::Error> {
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
pub(super) struct LenientString(pub(super) Option<String>);

impl_lenient!(LenientString, skip(bool, i64, u64, f64, unit, seq, map), {
    fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LenientString(Some(v.to_owned())))
    }
    fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
        Ok(LenientString(Some(v)))
    }
});

#[derive(Default)]
pub(super) struct LenientCount(pub(super) Option<u32>);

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
pub(super) struct LenientSupportedParams(pub(super) Option<(bool, bool)>);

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
pub(super) struct LenientFirstVoice(pub(super) Option<String>);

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
pub(super) struct ParsedPricing {
    pub(super) prompt: Option<i64>,
    pub(super) completion: Option<i64>,
    pub(super) input_cache_read: Option<i64>,
    pub(super) input_cache_write: Option<i64>,
    pub(super) input_cache_write_1h: Option<i64>,
    pub(super) internal_reasoning: Option<i64>,
}

#[derive(Default)]
pub(super) struct LenientPricing(pub(super) Option<ParsedPricing>);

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
pub(super) struct ParsedArchitecture {
    modality: Option<String>,
    input_modalities: Option<ModalitySet>,
    output_modalities: Option<ModalitySet>,
}

impl ParsedArchitecture {
    pub(super) fn into_modalities(self) -> (Option<ModalitySet>, Option<ModalitySet>) {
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
pub(super) struct LenientArchitecture(pub(super) Option<ParsedArchitecture>);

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
pub(super) struct ParsedTopProvider {
    pub(super) context_length: Option<u32>,
    pub(super) max_completion_tokens: Option<u32>,
}

#[derive(Default)]
pub(super) struct LenientTopProvider(pub(super) ParsedTopProvider);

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
