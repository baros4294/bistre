//! Lossy zero-DOM `serde::de::Visitor` primitives for `render_row::meta_de`.
//!
//! Each wrapper tolerates mismatched JSON types by draining them with `IgnoredAny`
//! and yielding its default value instead of aborting the enclosing object parse.

use std::borrow::Cow;
use std::fmt;

use serde::Deserialize;
use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::meta::ParsedToolCall;

macro_rules! ignore_primitives {
    ($default:expr) => {
        fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
    };
}

macro_rules! impl_lossy_any {
    ($vis:vis $wrapper:ident($inner:ty), $visitor:ident, { $($methods:tt)* }) => {
        #[derive(Default)]
        $vis struct $wrapper($vis $inner);

        impl<'de> Deserialize<'de> for $wrapper {
            fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                d.deserialize_any($visitor)
            }
        }

        struct $visitor;

        impl<'de> Visitor<'de> for $visitor {
            type Value = $wrapper;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            $($methods)*
        }
    };
}

macro_rules! impl_lossy_scalar {
    ($vis:vis $wrapper:ident($inner:ty), $visitor:ident, $default:expr, { $($methods:tt)* }) => {
        impl_lossy_any!($vis $wrapper($inner), $visitor, {
            $($methods)*
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok($wrapper($default))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok($wrapper($default))
            }
        });
    };
}

impl_lossy_any!(pub(super) RawToolCallSlot(Option<ParsedToolCall>), RawToolCallSlotVisitor, {
    ignore_primitives!(RawToolCallSlot(None));
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(RawToolCallSlot(None))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let (mut id, mut name, mut args) = (None, None, None);
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            match key.as_ref() {
                "call_id" => id = map.next_value::<LossyString>()?.0,
                "name" => name = map.next_value::<LossyString>()?.0,
                "arguments_json" => args = map.next_value::<LossyString>()?.0,
                _ => {
                    let _ignored: IgnoredAny = map.next_value()?;
                }
            }
        }
        let Some(id) = id.filter(|s| !s.is_empty()) else {
            return Ok(RawToolCallSlot(None));
        };
        let Some(name) = name.filter(|s| !s.is_empty()) else {
            return Ok(RawToolCallSlot(None));
        };
        Ok(RawToolCallSlot(Some(ParsedToolCall {
            id,
            name,
            arguments_json: args.unwrap_or_default(),
        })))
    }
});

impl_lossy_any!(pub(super) ReasoningBlocksHasSignature(bool), ReasoningBlocksVisitor, {
    ignore_primitives!(ReasoningBlocksHasSignature(false));
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(ReasoningBlocksHasSignature(false))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut found = false;
        while let Some(ReasoningBlockSig(has_sig)) = seq.next_element()? {
            found |= has_sig;
        }
        Ok(ReasoningBlocksHasSignature(found))
    }
});

impl_lossy_any!(ReasoningBlockSig(bool), ReasoningBlockSigVisitor, {
    ignore_primitives!(ReasoningBlockSig(false));
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(ReasoningBlockSig(false))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut has_sig = false;
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            if key.as_ref() == "signature" {
                has_sig = map.next_value::<LossyNonEmptyStr>()?.0;
            } else {
                let _ignored: IgnoredAny = map.next_value()?;
            }
        }
        Ok(ReasoningBlockSig(has_sig))
    }
});

impl_lossy_any!(pub(super) LossyStringVec(Vec<String>), LossyStringVecVisitor, {
    ignore_primitives!(LossyStringVec(Vec::new()));
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(LossyStringVec(Vec::new()))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut out = Vec::new();
        while let Some(LossyString(opt)) = seq.next_element()? {
            if let Some(s) = opt {
                let trimmed = s.trim();
                if !trimmed.is_empty() {
                    out.push(trimmed.to_owned());
                }
            }
        }
        Ok(LossyStringVec(out))
    }
});

impl_lossy_scalar!(pub(super) LossyString(Option<String>), LossyStringVisitor, None, {
    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
        Ok(LossyString(None))
    }
    fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
        Ok(LossyString(None))
    }
    fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
        Ok(LossyString(None))
    }
    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(LossyString(None))
    }
    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(LossyString(None))
    }
    fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LossyString(Some(v.to_owned())))
    }
    fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
        Ok(LossyString(Some(v)))
    }
});

impl_lossy_scalar!(pub(super) LossyNonEmptyStr(bool), LossyNonEmptyStrVisitor, false, {
    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(false))
    }
    fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(false))
    }
    fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(false))
    }
    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(false))
    }
    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(false))
    }
    fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(!v.is_empty()))
    }
    fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
        Ok(LossyNonEmptyStr(!v.is_empty()))
    }
});

impl_lossy_scalar!(pub(super) LossyBool(Option<bool>), LossyBoolVisitor, None, {
    fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
        Ok(LossyBool(Some(v)))
    }
    fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
        Ok(LossyBool(None))
    }
    fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
        Ok(LossyBool(None))
    }
    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(LossyBool(None))
    }
    fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
        Ok(LossyBool(None))
    }
    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(LossyBool(None))
    }
});

impl_lossy_scalar!(pub(super) LossyU64(Option<u64>), LossyU64Visitor, None, {
    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
        Ok(LossyU64(None))
    }
    fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
        Ok(LossyU64(Some(v)))
    }
    fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
        Ok(LossyU64(match u64::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        }))
    }
    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(LossyU64(None))
    }
    fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
        Ok(LossyU64(None))
    }
    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(LossyU64(None))
    }
});

impl_lossy_scalar!(pub(super) LossyI64(Option<i64>), LossyI64Visitor, None, {
    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
        Ok(LossyI64(None))
    }
    fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
        Ok(LossyI64(Some(v)))
    }
    fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
        Ok(LossyI64(match i64::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        }))
    }
    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(LossyI64(None))
    }
    fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
        Ok(LossyI64(None))
    }
    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(LossyI64(None))
    }
});
