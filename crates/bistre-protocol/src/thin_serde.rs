//! Size-minimal `serde_json` deserialization helpers.
//!
//! 1. [`from_json_value`] converts a [`serde_json::Value`] through `serde_json::from_str`
//!    so callers never monomorphize `<serde_json::Value as serde::Deserializer>` alongside
//!    `serde_json::de::StrRead`.
//! 2. [`reorder_tagged_json`] supports out-of-order tag keys in hand-written internally-tagged
//!    enum deserializers without pulling in `serde::private::de::ContentDeserializer`.

use std::borrow::Cow;

use serde::Serialize;
use serde::de::{DeserializeOwned, MapAccess};
use serde_json::Value;

/// Zero-allocation string wrapper for JSON map keys and enum tags on borrowed `&str` inputs.
#[derive(Debug)]
pub struct CowStr<'de>(pub Cow<'de, str>);

impl CowStr<'_> {
    #[must_use]
    pub fn as_str(&self) -> &str {
        self.0.as_ref()
    }

    #[must_use]
    pub fn into_owned(self) -> String {
        self.0.into_owned()
    }
}

impl<'de> serde::Deserialize<'de> for CowStr<'de> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct CowStrVisitor;

        impl<'de> serde::de::Visitor<'de> for CowStrVisitor {
            type Value = CowStr<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a string")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(CowStr(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(CowStr(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(CowStr(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_str(CowStrVisitor)
    }
}

/// Cold error constructor for missing required fields in `ThinDeserialize` / `impl_tagged_deserialize!`.
#[cold]
#[inline(never)]
pub fn missing_field<E: serde::de::Error>(field: &'static str) -> E {
    E::missing_field(field)
}

/// Cold error constructor for unexpected fields in `ThinDeserialize` (`deny_unknown_fields`).
#[cold]
#[inline(never)]
pub fn unknown_field<E: serde::de::Error>(field: &str, expected: &'static [&'static str]) -> E {
    E::unknown_field(field, expected)
}

/// Cold error constructor for duplicate fields in `ThinDeserialize`.
#[cold]
#[inline(never)]
pub fn duplicate_field<E: serde::de::Error>(field: &'static str) -> E {
    E::duplicate_field(field)
}

/// Shared non-inlined key reader for `ThinDeserialize` visitors so `next_key::<CowStr>`
/// is monomorphized once per `MapAccess` type instead of once per struct.
#[inline(never)]
pub fn next_key<'de, A: MapAccess<'de>>(map: &mut A) -> Result<Option<CowStr<'de>>, A::Error> {
    map.next_key::<CowStr<'de>>()
}

/// Shared non-inlined unknown-field skipper for `ThinDeserialize` visitors so
/// `next_value::<IgnoredAny>` is monomorphized once per `MapAccess` type.
#[inline(never)]
pub fn skip_value<'de, A: MapAccess<'de>>(map: &mut A) -> Result<(), A::Error> {
    map.next_value::<serde::de::IgnoredAny>()?;
    Ok(())
}

/// Cold error constructor for unrecognized variant tags in `impl_tagged_deserialize!`.
#[cold]
#[inline(never)]
pub fn unknown_variant<E: serde::de::Error>(other: &str, enum_name: &'static str) -> E {
    E::custom(format!("unknown variant `{other}` for {enum_name}"))
}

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
                        let Some(first_key) = map.next_key::<$crate::thin_serde::CowStr<'de>>()? else {
                            return Err($crate::thin_serde::missing_field($tag_key));
                        };
                        if first_key.as_str() != $tag_key {
                            let first_val: serde_json::Value = map.next_value()?;
                            let entries = $crate::thin_serde::collect_map_entries(
                                first_key.into_owned(),
                                first_val,
                                &mut map,
                            )?;
                            return $crate::thin_serde::reorder_tagged_json($tag_key, &entries)
                                .map_err(serde::de::Error::custom);
                        }
                        let tag = map.next_value::<$crate::thin_serde::CowStr<'de>>()?;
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
        while let Some(key) = $map.next_key::<$crate::thin_serde::CowStr<'de>>()? {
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
        $field.ok_or_else(|| $crate::thin_serde::missing_field(stringify!($field)))?
    };

    (@unknown $enum_name:ident, $map:ident, $_other:ident, $unknown_variant:ident) => {{
        $crate::thin_serde::drain_map(&mut $map)?;
        Ok($enum_name::$unknown_variant)
    }};

    (@unknown $enum_name:ident, $_map:ident, $other:ident) => {
        Err($crate::thin_serde::unknown_variant($other, stringify!($enum_name)))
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
    fn cow_str_borrows_unescaped_owns() -> Result<(), serde_json::Error> {
        let borrowed: CowStr<'_> = serde_json::from_str("\"thread_id\"")?;
        assert!(matches!(borrowed.0, Cow::Borrowed("thread_id")));
        assert_eq!(borrowed.as_str(), "thread_id");

        let escaped: CowStr<'_> = serde_json::from_str("\"line1\\nline2\"")?;
        assert!(matches!(escaped.0, Cow::Owned(_)));
        assert_eq!(escaped.as_str(), "line1\nline2");
        Ok(())
    }

    #[test]
    fn from_json_val_deserializes() -> Result<(), serde_json::Error> {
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
    fn reorder_tagged_json_moves_tag() -> Result<(), String> {
        let entries = vec![
            ("value".to_owned(), serde_json::json!(9)),
            ("kind".to_owned(), serde_json::json!("beta")),
        ];
        let parsed: Sample = reorder_tagged_json("kind", &entries)?;
        assert_eq!(parsed.kind, "beta");
        assert_eq!(parsed.value, 9);
        Ok(())
    }

    const fn default_port() -> u16 {
        8080
    }

    fn de_uppercase<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
        let s: String = Deserialize::deserialize(d)?;
        Ok(s.to_uppercase())
    }

    #[test]
    fn thin_deserialize_rename_alias() -> Result<(), serde_json::Error> {
        #[derive(Debug, PartialEq, Eq, crate::ThinDeserialize)]
        #[thin_serde(rename_all = "camelCase")]
        struct CamelWire {
            display_name: String,
            #[thin_serde(rename = "custom-key", alias = "legacyKey")]
            renamed: u32,
            #[thin_serde(default)]
            flag: bool,
            #[thin_serde(default = "default_port")]
            port: u16,
            opt: Option<String>,
            #[thin_serde(skip_deserializing)]
            skipped: u8,
            #[thin_serde(default, deserialize_with = "de_uppercase")]
            tag: String,
        }

        let parsed: CamelWire = serde_json::from_str(
            r#"{"display\u004eame":"hi","legacyKey":5,"tag":"abc","extra":[1,2,3]}"#,
        )?;
        assert_eq!(
            parsed,
            CamelWire {
                display_name: "hi".to_owned(),
                renamed: 5,
                flag: false,
                port: 8080,
                opt: None,
                skipped: 0,
                tag: "ABC".to_owned(),
            }
        );

        let via_primary: CamelWire = serde_json::from_str(
            r#"{"displayName":"ok","custom-key":9,"flag":true,"port":9000,"opt":"x"}"#,
        )?;
        assert_eq!(via_primary.renamed, 9);
        assert!(via_primary.flag);
        assert_eq!(via_primary.port, 9000);
        assert_eq!(via_primary.opt.as_deref(), Some("x"));
        Ok(())
    }

    #[test]
    fn thin_deserialize_borrow_bound() -> Result<(), serde_json::Error> {
        #[derive(Debug, Default, crate::ThinDeserialize)]
        #[thin_serde(default, rename_all = "snake_case", bound(deserialize = "'de: 'a"))]
        struct BorrowedWire<'a> {
            #[thin_serde(borrow)]
            text: Cow<'a, str>,
            raw: Option<&'a serde_json::value::RawValue>,
        }

        let input = r#"{"text":"hello","raw":{"k":1}}"#;
        let parsed: BorrowedWire<'_> = serde_json::from_str(input)?;
        assert!(matches!(parsed.text, Cow::Borrowed("hello")));
        assert_eq!(
            parsed.raw.map(serde_json::value::RawValue::get),
            Some("{\"k\":1}")
        );

        let empty: BorrowedWire<'_> = serde_json::from_str("{}")?;
        assert_eq!(empty.text.as_ref(), "");
        assert!(empty.raw.is_none());
        Ok(())
    }

    #[test]
    fn thin_deserialize_errs_missing() {
        #[derive(Debug, crate::ThinDeserialize)]
        #[thin_serde(deny_unknown_fields)]
        struct StrictWire {
            req: u32,
        }

        let ok = serde_json::from_str::<StrictWire>(r#"{"req":7}"#);
        assert!(matches!(ok, Ok(StrictWire { req: 7 })));

        let missing = serde_json::from_str::<StrictWire>("{}");
        assert!(missing.is_err());
        assert!(
            missing
                .err()
                .is_some_and(|e| e.to_string().contains("missing field `req`"))
        );

        let unknown = serde_json::from_str::<StrictWire>(r#"{"req":1,"bogus":2}"#);
        assert!(unknown.is_err());
        assert!(
            unknown
                .err()
                .is_some_and(|e| e.to_string().contains("unknown field `bogus`"))
        );

        let dup = serde_json::from_str::<StrictWire>(r#"{"req":1,"req":2}"#);
        assert!(dup.is_err());
        assert!(
            dup.err()
                .is_some_and(|e| e.to_string().contains("duplicate field `req`"))
        );
    }
}
