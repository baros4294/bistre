//! Zero-DOM provider error representations, message extraction, and retryability classification.

use crate::ThinDeserialize;
use std::borrow::Cow;

use serde::Deserialize;
use serde::de::IgnoredAny;

use super::wire_de::{OptCode, OptStr};
use super::{FinishKind, MAX_REASON_CHARS};

/// Typed zero-DOM representation of a structured provider error object.
#[derive(Debug, Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub struct WireErrorObj<'a> {
    #[thin_serde(rename = "type")]
    pub kind: OptCode<'a>,
    pub code: OptCode<'a>,
    pub status: OptCode<'a>,
    pub message: OptStr<'a>,
}

/// Typed zero-DOM representation of a provider `"error"` field (object, string, or ignored).
#[derive(Debug)]
pub enum WireError<'a> {
    Obj(WireErrorObj<'a>),
    Str(Cow<'a, str>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for WireError<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct WireErrorVisitor;

        impl<'de> serde::de::Visitor<'de> for WireErrorVisitor {
            type Value = WireError<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a provider error object, string, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Owned(v)))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                WireErrorObj::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(WireError::Obj)
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(WireError::Other(IgnoredAny))
            }
        }

        deserializer.deserialize_any(WireErrorVisitor)
    }
}

impl WireError<'_> {
    #[must_use]
    pub const fn is_object(&self) -> bool {
        matches!(self, Self::Obj(_))
    }

    #[must_use]
    pub fn is_present_error(&self) -> bool {
        match self {
            Self::Obj(_) => true,
            Self::Str(s) => !s.trim().is_empty(),
            Self::Other(_) => false,
        }
    }

    #[must_use]
    pub fn obj_message(&self) -> Option<&str> {
        match self {
            Self::Obj(obj) => obj.message.as_deref(),
            Self::Str(_) | Self::Other(_) => None,
        }
    }

    #[must_use]
    pub fn str_message(&self) -> Option<&str> {
        match self {
            Self::Str(s) => Some(s.as_ref()),
            Self::Obj(_) | Self::Other(_) => None,
        }
    }

    #[must_use]
    pub fn to_finish_kind(&self) -> FinishKind {
        match self {
            Self::Obj(obj) => error_kind_from_obj(obj),
            Self::Str(s) => error_from_raw_text(s),
            Self::Other(_) => FinishKind::Error {
                retryable: false,
                code: "error".to_owned(),
            },
        }
    }
}

/// The provider's own words about an error, bounded and stripped of control characters and of
/// the `;` and `=` separators diagnostic details use.
#[must_use]
pub fn sanitize_reason(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_control())
        .map(|c| if matches!(c, ';' | '=') { ',' } else { c })
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_REASON_CHARS)
        .collect()
}

/// The human message of a provider error body, if it has one (zero-DOM).
#[must_use]
pub fn provider_reason(body: &str) -> Option<String> {
    #[derive(Default, ThinDeserialize)]
    #[thin_serde(default, bound(deserialize = "'de: 'a"))]
    struct InnerResp<'a> {
        error: Option<WireError<'a>>,
    }
    #[derive(Default, ThinDeserialize)]
    #[thin_serde(default, bound(deserialize = "'de: 'a"))]
    struct ReasonFrame<'a> {
        error: Option<WireError<'a>>,
        response: Option<InnerResp<'a>>,
        message: OptStr<'a>,
    }
    let Ok(frame) = serde_json::from_str::<ReasonFrame<'_>>(body.trim()) else {
        return None;
    };
    let msg = extract_error_message(
        frame.error.as_ref(),
        frame.response.as_ref().and_then(|r| r.error.as_ref()),
        frame.message.as_deref(),
    )?;
    let clean = sanitize_reason(msg);
    (!clean.is_empty()).then_some(clean)
}

/// Extracts the raw human error message from already-decoded error fields without re-parsing.
#[must_use]
pub fn extract_error_message<'a>(
    top_error: Option<&'a WireError<'a>>,
    nested_error: Option<&'a WireError<'a>>,
    top_message: Option<&'a str>,
) -> Option<&'a str> {
    let non_blank = |s: &'a str| (!s.trim().is_empty()).then_some(s);
    top_error
        .and_then(WireError::obj_message)
        .and_then(non_blank)
        .or_else(|| {
            nested_error
                .and_then(WireError::obj_message)
                .and_then(non_blank)
        })
        .or_else(|| top_message.and_then(non_blank))
        .or_else(|| {
            top_error
                .and_then(WireError::str_message)
                .and_then(non_blank)
        })
        .or_else(|| {
            nested_error
                .and_then(WireError::str_message)
                .and_then(non_blank)
        })
}

const RETRYABLE_CODES: &str = "overloaded_error|api_error|timeout_error|server_error|rate_limit_exceeded|rate_limit_error|unavailable|internal|resource_exhausted|deadline_exceeded|upstream_error|service_unavailable|bad_gateway|gateway_timeout|too_many_requests";
const RETRYABLE_TEXT_MARKERS: &str = "429|500|502|503|504|529|rate limit|rate_limit|overloaded|temporarily|timeout|bad gateway|service unavailable|try again";

fn is_retryable_error_code(code: &str) -> bool {
    let trimmed = code.trim();
    if let Ok(status) = trimmed.parse::<u16>() {
        return matches!(status, 408 | 409 | 425 | 429 | 500..=599);
    }
    RETRYABLE_CODES
        .split('|')
        .any(|c| trimmed.eq_ignore_ascii_case(c))
}

/// Classifies raw provider error text into [`FinishKind::Error`].
#[must_use]
pub fn error_from_raw_text(raw: &str) -> FinishKind {
    let clean = sanitize_reason(raw);
    let lower = raw.to_ascii_lowercase();
    let retryable = is_retryable_error_code(&lower)
        || RETRYABLE_TEXT_MARKERS.split('|').any(|m| lower.contains(m));
    FinishKind::Error {
        retryable,
        code: if clean.is_empty() {
            "error".to_owned()
        } else {
            clean
        },
    }
}

/// Classifies a structured provider error object into [`FinishKind::Error`].
#[must_use]
pub fn error_kind_from_obj(err: &WireErrorObj<'_>) -> FinishKind {
    error_kind_from_parts(
        err.kind.as_deref(),
        err.code.as_deref(),
        err.status.as_deref(),
    )
}

/// Classifies optional `(type, code, status)` error fields into [`FinishKind::Error`].
#[must_use]
pub fn error_kind_from_parts(
    kind: Option<&str>,
    code: Option<&str>,
    status: Option<&str>,
) -> FinishKind {
    let fields = [kind, code, status].map(|f| f.map(str::trim).filter(|s| !s.is_empty()));
    let retryable = fields.iter().flatten().any(|c| is_retryable_error_code(c));
    let chosen = fields
        .iter()
        .flatten()
        .find(|c| !c.eq_ignore_ascii_case("error"))
        .or_else(|| fields.iter().flatten().next())
        .copied()
        .unwrap_or("error");
    FinishKind::Error {
        retryable,
        code: chosen.to_owned(),
    }
}
