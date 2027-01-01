//! User-supplied custom provider headers and body fields.
//!
//! Parsed once at the boundary into types that cannot hold an invalid header: a
//! [`CustomHeader`] can only be built by [`parse_custom_headers`], which rejects reserved and
//! credential headers, non-token names, control characters (line breaks are injection), and
//! values that are not printable ASCII after zero-width characters are removed. An invalid entry is an error, never silently dropped.

use std::fmt;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};

use crate::credentials::sanitize_header_value;
use bistre_platform::http_types::{HeaderName, HeaderValue};

/// Most custom headers one provider may send.
pub(crate) const MAX_CUSTOM_HEADERS: usize = 32;
/// Longest custom header value, in bytes.
pub(crate) const MAX_CUSTOM_HEADER_VALUE: usize = 4096;
/// Longest custom body (`body_json`), in bytes.
pub(crate) const MAX_CUSTOM_BODY: usize = 64 * 1024;

/// Headers Bistre sets itself, that carry credentials, or that control the connection.
const RESERVED: &str = "accept anthropic-beta anthropic-version api-key authorization connection content-length content-type cookie host keep-alive proxy-authorization te transfer-encoding upgrade x-api-key x-goog-api-key";

/// One validated custom header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CustomHeader {
    name: HeaderName,
    value: HeaderValue,
}

impl CustomHeader {
    pub(crate) const fn name(&self) -> &HeaderName {
        &self.name
    }

    pub(crate) const fn value(&self) -> &HeaderValue {
        &self.value
    }
}

fn invalid(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderHeadersInvalid, detail)
}

/// RFC 9110 `token` characters.
fn is_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b)
}

struct TextValue(Option<String>);

impl<'de> serde::Deserialize<'de> for TextValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct TextOrNonText;

        impl<'de> Visitor<'de> for TextOrNonText {
            type Value = TextValue;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON string or non-text value")
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(TextValue(Some(v.to_owned())))
            }

            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(TextValue(Some(v)))
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(TextValue(None))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(TextValue(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(TextValue(None))
            }
        }

        deserializer.deserialize_any(TextOrNonText)
    }
}

fn validate_header(name: &str, value: &str) -> BistreResult<CustomHeader> {
    // A line break or other control character is header injection, not paste noise:
    // refuse it rather than strip it. Zero-width characters and a BOM are removed.
    if value.chars().any(char::is_control) {
        return Err(invalid(&format!("header_value_invalid:{name}")));
    }
    let clean = sanitize_header_value(value);
    if clean.len() > MAX_CUSTOM_HEADER_VALUE || !clean.bytes().all(|b| (0x20..=0x7e).contains(&b)) {
        return Err(invalid(&format!("header_value_invalid:{name}")));
    }
    let header_name =
        HeaderName::from_bytes(name.as_bytes()).map_err(|_| invalid("header_name_invalid"))?;
    let header_value = HeaderValue::from_str(&clean)
        .map_err(|_| invalid(&format!("header_value_invalid:{name}")))?;
    Ok(CustomHeader {
        name: header_name,
        value: header_value,
    })
}

struct CustomHeadersSeed<'a> {
    err: &'a mut Option<BistreError>,
}

impl<'de> DeserializeSeed<'de> for CustomHeadersSeed<'_> {
    type Value = Vec<CustomHeader>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_map(self)
    }
}

impl<'de> Visitor<'de> for CustomHeadersSeed<'_> {
    type Value = Vec<CustomHeader>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object of custom headers")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut headers = Vec::new();
        while let Some(raw_name) = map.next_key::<String>()? {
            if headers.len() >= MAX_CUSTOM_HEADERS {
                *self.err = Some(invalid("too_many_headers"));
                return Err(serde::de::Error::custom("too_many_headers"));
            }
            let name = raw_name.trim().to_ascii_lowercase();
            if name.is_empty() || !name.bytes().all(is_token_char) {
                *self.err = Some(invalid("header_name_invalid"));
                return Err(serde::de::Error::custom("header_name_invalid"));
            }
            if RESERVED.split_ascii_whitespace().any(|r| r == name) {
                *self.err = Some(invalid(&format!("header_reserved:{name}")));
                return Err(serde::de::Error::custom("header_reserved"));
            }
            let Some(value) = map.next_value::<TextValue>()?.0 else {
                *self.err = Some(invalid(&format!("header_value_not_text:{name}")));
                return Err(serde::de::Error::custom("header_value_not_text"));
            };
            let header = match validate_header(&name, &value) {
                Ok(h) => h,
                Err(err) => {
                    *self.err = Some(err);
                    return Err(serde::de::Error::custom("header_value_invalid"));
                }
            };
            headers.push(header);
        }
        Ok(headers)
    }
}

/// Parses the `headers_json` text: an empty string is no headers; anything else must be a
/// JSON object of string names to string values that all pass validation.
pub(crate) fn parse_custom_headers(raw: &str) -> BistreResult<Vec<CustomHeader>> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let mut de = serde_json::Deserializer::from_str(trimmed);
    let mut validation_err = None;
    let parsed = CustomHeadersSeed {
        err: &mut validation_err,
    }
    .deserialize(&mut de);
    if let Some(err) = validation_err {
        return Err(err);
    }
    match (parsed, de.end()) {
        (Ok(mut headers), Ok(())) => {
            headers.sort_by(|a, b| a.name().as_str().cmp(b.name().as_str()));
            Ok(headers)
        }
        _ => Err(invalid("headers_not_object")),
    }
}

/// Parses the `body_json` text: empty means no extra fields; otherwise a JSON object.
pub(crate) fn parse_custom_body(raw: &str) -> BistreResult<Option<Map<String, Value>>> {
    let bad = |d| BistreError::with_detail(DiagnosticKey::ProviderBodyInvalid, d);
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() > MAX_CUSTOM_BODY {
        return Err(bad("body_too_large"));
    }
    match serde_json::from_str::<Value>(trimmed) {
        Ok(Value::Object(m)) if m.is_empty() => Ok(None),
        Ok(Value::Object(m)) => Ok(Some(m)),
        _ => Err(bad("body_not_object")),
    }
}

/// `scheme://host[:port]` of a base URL; `None` when it does not parse.
pub(crate) fn origin_of(base_url: &str) -> Option<String> {
    let Ok(url) = bistre_protocol::url_parse::Url::parse(base_url.trim()) else {
        return None;
    };
    let host = url.host_str()?;
    Some(match url.port_or_known_default() {
        Some(port) => format!("{}://{host}:{port}", url.scheme()),
        None => format!("{}://{host}", url.scheme()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn detail(raw: &str) -> Option<String> {
        parse_custom_headers(raw).err().and_then(|e| e.detail_code)
    }

    #[test]
    fn valid_headers_parse_invisible_characters_are_removed() -> BistreResult<()> {
        let parsed =
            parse_custom_headers("{\"X-Team\":\" a\u{200b}b \",\"HTTP-Referer\":\"https://x\"}")?;
        let pairs: Vec<_> = parsed
            .iter()
            .map(|h| {
                (
                    h.name().as_str().to_owned(),
                    h.value().to_str().unwrap_or("?").to_owned(),
                )
            })
            .collect();
        assert_eq!(
            pairs,
            [
                ("http-referer".to_owned(), "https://x".to_owned()),
                ("x-team".to_owned(), "ab".to_owned())
            ]
        );
        assert_eq!(parse_custom_headers("  ")?.len(), 0);
        Ok(())
    }

    #[test]
    fn reserved_credential_malformed_headers_are_errors() {
        assert_eq!(
            detail(r#"{"Authorization":"x"}"#).as_deref(),
            Some("header_reserved:authorization")
        );
        assert_eq!(
            detail(r#"{"x-goog-api-key":"x"}"#).as_deref(),
            Some("header_reserved:x-goog-api-key")
        );
        assert_eq!(
            detail(r#"{"Bad Name":"x"}"#).as_deref(),
            Some("header_name_invalid")
        );
        assert_eq!(
            detail(r#"{"X-A":"line\nX-B: 1"}"#).as_deref(),
            Some("header_value_invalid:x-a")
        );
        assert_eq!(
            detail(r#"{"X-A":"café"}"#).as_deref(),
            Some("header_value_invalid:x-a")
        );
        assert_eq!(
            detail(r#"{"X-A":1}"#).as_deref(),
            Some("header_value_not_text:x-a")
        );
        assert_eq!(detail("X-A: b").as_deref(), Some("headers_not_object"));
        let many: String = (0..=MAX_CUSTOM_HEADERS)
            .map(|i| format!("\"x-{i}\":\"v\""))
            .collect::<Vec<_>>()
            .join(",");
        assert_eq!(
            detail(&format!("{{{many}}}")).as_deref(),
            Some("too_many_headers")
        );
    }

    #[test]
    fn body_must_be_an_object_origin_ignores_paths() {
        assert!(parse_custom_body("").is_ok_and(|b| b.is_none()));
        assert!(parse_custom_body(r#"{"seed":42}"#).is_ok_and(|b| b.is_some()));
        assert!(parse_custom_body("[1]").is_err());
        assert_eq!(
            origin_of("https://api.example.com/v1/"),
            Some("https://api.example.com:443".to_owned())
        );
        assert_eq!(
            origin_of("http://127.0.0.1:11434/v1"),
            Some("http://127.0.0.1:11434".to_owned())
        );
        assert_eq!(origin_of("not a url"), None);
    }
}
