//! Size-minimal `serde_json` deserialization helpers.
//!
//! 1. [`from_json_value`] converts a [`serde_json::Value`] through `serde_json::from_str`
//!    so callers never monomorphize `<serde_json::Value as serde::Deserializer>` alongside
//!    `serde_json::de::StrRead`.
//! 2. [`reorder_tagged_json`] supports out-of-order tag keys in hand-written internally-tagged
//!    enum deserializers without pulling in `serde::private::de::ContentDeserializer`.

use serde::Serialize;
use serde::de::{DeserializeOwned, MapAccess};
use serde_json::Value;

/// Deserializes `T` from a [`serde_json::Value`] via `StrRead` to avoid duplicating
/// `Deserialize` monomorphizations for `serde_json::Value`.
#[inline(never)]
pub fn from_json_value<T: DeserializeOwned>(value: &Value) -> Result<T, serde_json::Error> {
    let raw = value.to_string();
    serde_json::from_str(&raw)
}

/// Serializes `T` into a [`serde_json::Value`] via `serde_json::to_string` to avoid duplicating
/// `Serialize` monomorphizations for `serde_json::value::Serializer`.
#[inline(never)]
pub fn to_json_value<T: Serialize>(value: &T) -> Result<Value, serde_json::Error> {
    let raw = serde_json::to_string(value)?;
    serde_json::from_str(&raw)
}

/// Collects the remaining entries of a JSON object after reading a non-tag first key/value pair.
#[cold]
#[inline(never)]
pub fn collect_map_entries<'de, A: MapAccess<'de>>(
    first_key: String,
    first_val: Value,
    map: &mut A,
) -> Result<Vec<(String, Value)>, A::Error> {
    let mut entries = vec![(first_key, first_val)];
    while let Some((k, v)) = map.next_entry::<String, Value>()? {
        entries.push((k, v));
    }
    Ok(entries)
}

/// Re-serializes `entries` into a JSON object with `tag_key` placed first and parses `T`
/// via `serde_json::from_str`. Used only on the cold path where an internally-tagged JSON
/// object did not place its tag key first.
#[cold]
#[inline(never)]
pub fn reorder_tagged_json<T: DeserializeOwned>(
    tag_key: &str,
    entries: &[(String, Value)],
) -> Result<T, String> {
    let tag_pos = entries
        .iter()
        .position(|(k, _)| k == tag_key)
        .ok_or_else(|| format!("missing field `{tag_key}`"))?;
    let mut buf = String::from("{");
    if let Some((tk, tv)) = entries.get(tag_pos) {
        append_json_pair(&mut buf, tk, tv, true)?;
    }
    for (idx, (k, v)) in entries.iter().enumerate() {
        if idx == tag_pos {
            continue;
        }
        append_json_pair(&mut buf, k, v, false)?;
    }
    buf.push('}');
    serde_json::from_str(&buf).map_err(|err| err.to_string())
}

fn append_json_pair(buf: &mut String, key: &str, val: &Value, first: bool) -> Result<(), String> {
    if !first {
        buf.push(',');
    }
    let key_json = serde_json::to_string(key).map_err(|err| err.to_string())?;
    let val_json = serde_json::to_string(val).map_err(|err| err.to_string())?;
    buf.push_str(&key_json);
    buf.push(':');
    buf.push_str(&val_json);
    Ok(())
}

/// Skips all remaining key/value pairs in a `MapAccess` (used for forward-compatible `Unknown`
/// variants of internally-tagged enums).
#[cold]
#[inline(never)]
pub fn drain_map<'de, A: MapAccess<'de>>(map: &mut A) -> Result<(), A::Error> {
    while map
        .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
        .is_some()
    {}
    Ok(())
}

/// Generates a compact `serde::Deserialize` implementation for an internally-tagged enum
/// without using `serde::private::de::Content` / `ContentDeserializer`.
///
/// Fast path (tag key first, 100% of Rust-serialized JSON) streams every field directly from
/// `MapAccess` using the caller's existing `Deserializer` (e.g. `serde_json::de::StrRead`).
/// Cold path (tag key not first) reorders the JSON object via [`reorder_tagged_json`].
#[macro_export]
macro_rules! impl_tagged_deserialize {
    (
        $enum_name:ident,
        tag = $tag_key:literal,
        $(unknown = $unknown_variant:ident,)?
        variants = {
            $(
                $variant:ident => $tag_val:literal $({
                    $(
                        $(#[$fattr:ident])?
                        $field:ident : $fty:ty
                    ),* $(,)?
                })?
            ),* $(,)?
        }
    ) => {
        impl<'de> serde::Deserialize<'de> for $enum_name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct TaggedVisitor;

                impl<'de> serde::de::Visitor<'de> for TaggedVisitor {
                    type Value = $enum_name;

                    fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                        f.write_str(concat!("a JSON object for ", stringify!($enum_name)))
                    }

                    fn visit_map<A: serde::de::MapAccess<'de>>(
                        self,
                        mut map: A,
                    ) -> Result<Self::Value, A::Error> {
                        let Some(first_key) = map.next_key::<String>()? else {
                            return Err(serde::de::Error::missing_field($tag_key));
                        };
                        if first_key != $tag_key {
                            let first_val: serde_json::Value = map.next_value()?;
                            let entries = $crate::thin_serde::collect_map_entries(
                                first_key, first_val, &mut map,
                            )?;
                            return $crate::thin_serde::reorder_tagged_json($tag_key, &entries)
                                .map_err(serde::de::Error::custom);
                        }
                        let tag: String = map.next_value()?;
                        match tag.as_str() {
                            $(
                                $tag_val => $crate::impl_tagged_deserialize!(
                                    @variant $enum_name, $variant, map $(, { $($(#[$fattr])? $field : $fty),* })?
                                ),
                            )*
                            _other => $crate::impl_tagged_deserialize!(
                                @unknown $enum_name, map, _other $(, $unknown_variant)?
                            ),
                        }
                    }
                }

                deserializer.deserialize_map(TaggedVisitor)
            }
        }
    };

    (@variant $enum_name:ident, $variant:ident, $map:ident) => {{
        $crate::thin_serde::drain_map(&mut $map)?;
        Ok($enum_name::$variant)
    }};

    (@variant $enum_name:ident, $variant:ident, $map:ident, { $($(#[$fattr:ident])? $field:ident : $fty:ty),* }) => {{
        $(let mut $field: Option<$fty> = None;)*
        while let Some(key) = $map.next_key::<String>()? {
            match key.as_str() {
                $(
                    stringify!($field) => {
                        $field = Some($map.next_value::<$fty>()?);
                    }
                )*
                _ => {
                    let _: serde::de::IgnoredAny = $map.next_value()?;
                }
            }
        }
        Ok($enum_name::$variant {
            $(
                $field: $crate::impl_tagged_deserialize!(@finish $field $(, #[$fattr])?),
            )*
        })
    }};

    (@finish $field:ident, #[default]) => {
        $field.unwrap_or_default()
    };

    (@finish $field:ident) => {
        $field.ok_or_else(|| serde::de::Error::missing_field(stringify!($field)))?
    };

    (@unknown $enum_name:ident, $map:ident, $_other:ident, $unknown_variant:ident) => {{
        $crate::thin_serde::drain_map(&mut $map)?;
        Ok($enum_name::$unknown_variant)
    }};

    (@unknown $enum_name:ident, $_map:ident, $other:ident) => {
        Err(serde::de::Error::custom(format!(
            "unknown variant `{}` for {}",
            $other,
            stringify!($enum_name)
        )))
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
    struct Sample {
        kind: String,
        value: u32,
    }

    #[test]
    fn from_json_value_deserializes_struct() -> Result<(), serde_json::Error> {
        let val = serde_json::json!({"kind": "alpha", "value": 7});
        let parsed: Sample = from_json_value(&val)?;
        assert_eq!(
            parsed,
            Sample {
                kind: "alpha".to_owned(),
                value: 7,
            }
        );
        Ok(())
    }

    #[test]
    fn to_json_value_serializes_struct() -> Result<(), serde_json::Error> {
        let sample = Sample {
            kind: "gamma".to_owned(),
            value: 11,
        };
        let encoded = to_json_value(&sample)?;
        assert_eq!(encoded, serde_json::json!({"kind": "gamma", "value": 11}));
        Ok(())
    }

    #[test]
    fn reorder_tagged_json_moves_tag_first() -> Result<(), String> {
        let entries = vec![
            ("value".to_owned(), serde_json::json!(9)),
            ("kind".to_owned(), serde_json::json!("beta")),
        ];
        let parsed: Sample = reorder_tagged_json("kind", &entries)?;
        assert_eq!(parsed.kind, "beta");
        assert_eq!(parsed.value, 9);
        Ok(())
    }
}
