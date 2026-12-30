//! Zero-DOM `/models` catalog payload parser across `OpenAI`, Anthropic, Google Gemini,
//! and `OpenAI`-compatible endpoints.

use bistre_protocol::ThinDeserialize;
use std::fmt;
use std::marker::PhantomData;

use bistre_protocol::finish::OptStr;
use bistre_protocol::{ProviderDialect, ProviderModelInfo};
use serde::Deserialize;
use serde::de::{Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

struct LenientObject<T>(Option<T>);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientObject<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjVisitor<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for ObjVisitor<T> {
            type Value = LenientObject<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                T::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(|v| LenientObject(Some(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientObject(None))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientObject(None))
            }
        }
        deserializer.deserialize_any(ObjVisitor(PhantomData))
    }
}

struct LenientObjectArray<T>(Option<Vec<T>>);

impl<T> Default for LenientObjectArray<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientObjectArray<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ArrVisitor<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for ArrVisitor<T> {
            type Value = LenientObjectArray<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(LenientObject(item)) = seq.next_element::<LenientObject<T>>()? {
                    if let Some(val) = item {
                        out.push(val);
                    }
                }
                Ok(LenientObjectArray(Some(out)))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientObjectArray(None))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientObjectArray(None))
            }
        }
        deserializer.deserialize_any(ArrVisitor(PhantomData))
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ModelsEnvelope<'a> {
    models: LenientObjectArray<ModelEntry<'a>>,
    data: LenientObjectArray<ModelEntry<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ModelEntry<'a> {
    id: OptStr<'a>,
    name: OptStr<'a>,
    #[thin_serde(rename = "displayName")]
    display_name_camel: OptStr<'a>,
    display_name: OptStr<'a>,
}

/// Parses live `/models` JSON directly from `&str` across Big 3 + `OpenAI`-compatible/Ollama
/// endpoints without allocating a `serde_json::Value` DOM tree.
pub(crate) fn parse_models_payload_str(
    dialect: ProviderDialect,
    raw: &str,
) -> Result<Vec<ProviderModelInfo>, serde_json::Error> {
    let mut out = Vec::new();
    match dialect {
        ProviderDialect::GoogleGemini => {
            if let LenientObject(Some(env)) =
                serde_json::from_str::<LenientObject<ModelsEnvelope<'_>>>(raw)?
                && let Some(items) = env.models.0
            {
                for item in items {
                    let Some(raw_name) = item.name.as_deref() else {
                        continue;
                    };
                    let id = raw_name.strip_prefix("models/").unwrap_or(raw_name);
                    let display = item.display_name_camel.as_deref().unwrap_or(id);
                    out.push(ProviderModelInfo::basic(id.to_owned(), display.to_owned()));
                }
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {
            if let LenientObject(Some(env)) =
                serde_json::from_str::<LenientObject<ModelsEnvelope<'_>>>(raw)?
            {
                if let Some(items) = env.data.0 {
                    for item in items {
                        let Some(id) = item.id.as_deref() else {
                            continue;
                        };
                        let display = item.display_name.as_deref().unwrap_or(id);
                        out.push(ProviderModelInfo::basic(id.to_owned(), display.to_owned()));
                    }
                } else if let Some(items) = env.models.0 {
                    for item in items {
                        let Some(id) = item.name.as_deref().or(item.id.as_deref()) else {
                            continue;
                        };
                        out.push(ProviderModelInfo::basic(id.to_owned(), id.to_owned()));
                    }
                }
            }
        }
        ProviderDialect::Unknown => {
            let _ignored: IgnoredAny = serde_json::from_str(raw)?;
        }
    }
    bistre_protocol::sort_by_thin(&mut out, &mut |a, b| a.id.cmp(&b.id));
    out.dedup_by(|a, b| a.id == b.id);
    Ok(out)
}

/// Parses live `/models` JSON from a `serde_json::Value` in tests via [`parse_models_payload_str`].
#[cfg(test)]
pub(crate) fn parse_models_payload(
    dialect: ProviderDialect,
    body: &serde_json::Value,
) -> Vec<ProviderModelInfo> {
    crate::ok_opt(parse_models_payload_str(dialect, &body.to_string())).unwrap_or_default()
}
