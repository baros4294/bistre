//! Lenient zero-DOM `serde::Deserializer` visitors for provider wire frames.
//!
//! Each visitor borrows unescaped strings directly from the input buffer (`Cow::Borrowed`) and
//! ignores `null` or wrong-typed JSON values without allocating a `serde_json::Value` tree.

use std::borrow::Cow;
use std::fmt;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

macro_rules! ignore_other_json {
    ($($fn_name:ident ($ty:ty)),* $(,)?) => {
        $(
            fn $fn_name<E>(self, _v: $ty) -> Result<Self::Value, E> {
                Ok(None)
            }
        )*

        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_some<D2>(self, d: D2) -> Result<Self::Value, D2::Error>
        where
            D2: Deserializer<'de>,
        {
            d.deserialize_any(self)
        }

        fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
        where
            A: SeqAccess<'de>,
        {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(None)
        }

        fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
        where
            A: MapAccess<'de>,
        {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok(None)
        }
    };
}

/// Lenient zero-DOM deserializer for optional strings (borrows unescaped slices, ignores wrong types).
pub fn de_opt_str<'de, D>(deserializer: D) -> Result<Option<Cow<'de, str>>, D::Error>
where
    D: Deserializer<'de>,
{
    struct OptStrVisitor;

    impl<'de> Visitor<'de> for OptStrVisitor {
        type Value = Option<Cow<'de, str>>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional string or ignored value")
        }

        fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
            Ok(Some(Cow::Borrowed(v)))
        }

        fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v.to_owned())))
        }

        fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v)))
        }

        ignore_other_json!(
            visit_bool(bool),
            visit_i64(i64),
            visit_u64(u64),
            visit_f64(f64)
        );
    }

    deserializer.deserialize_any(OptStrVisitor)
}

/// Lenient zero-DOM deserializer for optional `u64` values (ignores null or wrong JSON types).
pub fn de_opt_u64<'de, D>(deserializer: D) -> Result<Option<u64>, D::Error>
where
    D: Deserializer<'de>,
{
    struct OptU64Visitor;

    impl<'de> Visitor<'de> for OptU64Visitor {
        type Value = Option<u64>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional u64 or ignored value")
        }

        fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
            Ok(Some(v))
        }

        fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
            Ok(match u64::try_from(v) {
                Ok(n) => Some(n),
                Err(_) => None,
            })
        }

        ignore_other_json!(visit_bool(bool), visit_f64(f64), visit_str(&str));
    }

    deserializer.deserialize_any(OptU64Visitor)
}

/// Lenient zero-DOM deserializer for optional `bool` values (ignores null or wrong JSON types).
pub fn de_opt_bool<'de, D>(deserializer: D) -> Result<Option<bool>, D::Error>
where
    D: Deserializer<'de>,
{
    struct OptBoolVisitor;

    impl<'de> Visitor<'de> for OptBoolVisitor {
        type Value = Option<bool>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional bool or ignored value")
        }

        fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
            Ok(Some(v))
        }

        ignore_other_json!(
            visit_i64(i64),
            visit_u64(u64),
            visit_f64(f64),
            visit_str(&str)
        );
    }

    deserializer.deserialize_any(OptBoolVisitor)
}

/// Lenient zero-DOM deserializer for optional error code values (string, u64, or i64).
pub fn de_opt_code<'de, D>(deserializer: D) -> Result<Option<Cow<'de, str>>, D::Error>
where
    D: Deserializer<'de>,
{
    struct OptCodeVisitor;

    impl<'de> Visitor<'de> for OptCodeVisitor {
        type Value = Option<Cow<'de, str>>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional string or integer error code")
        }

        fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
            let trimmed = v.trim();
            Ok((!trimmed.is_empty()).then_some(Cow::Borrowed(trimmed)))
        }

        fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
            let trimmed = v.trim();
            Ok((!trimmed.is_empty()).then(|| Cow::Owned(trimmed.to_owned())))
        }

        fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
            let trimmed = v.trim();
            Ok((!trimmed.is_empty()).then(|| Cow::Owned(trimmed.to_owned())))
        }

        fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v.to_string())))
        }

        fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
            Ok(Some(Cow::Owned(v.to_string())))
        }

        ignore_other_json!(visit_bool(bool), visit_f64(f64));
    }

    deserializer.deserialize_any(OptCodeVisitor)
}

/// Zero-DOM deserializer that returns `true` when a field is present and non-null.
pub fn de_is_non_null<'de, D>(deserializer: D) -> Result<bool, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<IgnoredAny>::deserialize(deserializer)?.is_some())
}

/// Compact lenient optional string newtype for zero-DOM wire structs.
#[derive(Debug, Default)]
pub struct OptStr<'a>(pub Option<Cow<'a, str>>);

impl OptStr<'_> {
    #[must_use]
    pub fn as_deref(&self) -> Option<&str> {
        self.0.as_deref()
    }

    #[must_use]
    pub fn non_empty(&self) -> Option<&str> {
        self.0.as_deref().filter(|s| !s.is_empty())
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for OptStr<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        de_opt_str(deserializer).map(Self)
    }
}

/// Compact lenient optional error-code newtype (string or integer) for zero-DOM wire structs.
#[derive(Debug, Default)]
pub struct OptCode<'a>(pub Option<Cow<'a, str>>);

impl OptCode<'_> {
    #[must_use]
    pub fn as_deref(&self) -> Option<&str> {
        self.0.as_deref()
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for OptCode<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        de_opt_code(deserializer).map(Self)
    }
}

/// Compact lenient optional `u64` newtype for zero-DOM wire structs.
#[derive(Debug, Default, Clone, Copy)]
pub struct OptU64(pub Option<u64>);

impl OptU64 {
    #[must_use]
    pub const fn get(self) -> Option<u64> {
        self.0
    }
}

impl<'de> Deserialize<'de> for OptU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        de_opt_u64(deserializer).map(Self)
    }
}

/// Compact lenient optional `bool` newtype for zero-DOM wire structs.
#[derive(Debug, Default, Clone, Copy)]
pub struct OptBool(pub Option<bool>);

impl OptBool {
    #[must_use]
    pub const fn get(self) -> Option<bool> {
        self.0
    }

    #[must_use]
    pub const fn is_true(self) -> bool {
        matches!(self.0, Some(true))
    }
}

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        de_opt_bool(deserializer).map(Self)
    }
}

/// Compact presence-only newtype that is `true` when a JSON field is present and non-null.
#[derive(Debug, Default, Clone, Copy)]
pub struct IsNonNull(pub bool);

impl<'de> Deserialize<'de> for IsNonNull {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        de_is_non_null(deserializer).map(Self)
    }
}
