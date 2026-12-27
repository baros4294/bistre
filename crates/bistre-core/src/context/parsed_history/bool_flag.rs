//! Zero-DOM streaming lookup for a top-level boolean metadata flag in JSON objects.

use std::fmt;

use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

/// Streaming, zero-DOM check for a top-level JSON object boolean flag equal to `true`.
///
/// Matches `serde_json::from_str::<Value>(raw).is_ok_and(|v| v.get(key) == Some(&Value::Bool(true)))`
/// without allocating a `serde_json::Value` tree.
#[must_use]
pub(crate) fn json_has_true_bool_flag(raw: &str, key: &str) -> bool {
    if !raw.contains("true") || (!raw.contains(key) && !raw.contains('\\')) {
        return false;
    }
    let mut de = serde_json::Deserializer::from_str(raw);
    match TopLevelBoolFlag(key).deserialize(&mut de) {
        Ok(found) => de.end().is_ok() && found,
        Err(_) => false,
    }
}

struct TopLevelBoolFlag<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for TopLevelBoolFlag<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        deserializer.deserialize_map(self)
    }
}

impl<'de> Visitor<'de> for TopLevelBoolFlag<'_> {
    type Value = bool;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
        let mut matched = false;
        while let Some(is_target) = map.next_key_seed(MatchKey(self.0))? {
            if is_target {
                matched = map.next_value_seed(StrictTrueBoolSeed)?;
            } else {
                map.next_value::<IgnoredAny>()?;
            }
        }
        Ok(matched)
    }
}

struct MatchKey<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for MatchKey<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        deserializer.deserialize_str(MatchKeyVisitor(self.0))
    }
}

struct MatchKeyVisitor<'a>(&'a str);

impl Visitor<'_> for MatchKeyVisitor<'_> {
    type Value = bool;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object key")
    }

    fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<bool, E> {
        Ok(v == self.0)
    }
}

struct StrictTrueBoolSeed;

impl<'de> DeserializeSeed<'de> for StrictTrueBoolSeed {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        deserializer.deserialize_any(StrictTrueBoolVisitor)
    }
}

struct StrictTrueBoolVisitor;

impl<'de> Visitor<'de> for StrictTrueBoolVisitor {
    type Value = bool;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON value")
    }

    fn visit_bool<E>(self, v: bool) -> Result<bool, E> {
        Ok(v)
    }

    fn visit_i64<E>(self, _: i64) -> Result<bool, E> {
        Ok(false)
    }

    fn visit_u64<E>(self, _: u64) -> Result<bool, E> {
        Ok(false)
    }

    fn visit_f64<E>(self, _: f64) -> Result<bool, E> {
        Ok(false)
    }

    fn visit_str<E>(self, _: &str) -> Result<bool, E> {
        Ok(false)
    }

    fn visit_unit<E>(self) -> Result<bool, E> {
        Ok(false)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<bool, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(false)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(false)
    }
}
