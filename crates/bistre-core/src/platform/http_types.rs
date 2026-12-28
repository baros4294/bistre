//! Minimal, zero-dependency HTTP primitives replacing the external `http` crate.
//!
//! Provides only the types Bistre uses: [`Method`], [`StatusCode`], [`HeaderName`],
//! [`HeaderValue`], [`HeaderMap`], and standard header name constants.

use std::borrow::Cow;
use std::fmt;

macro_rules! unit_error {
    ($(#[$meta:meta])* $name:ident, $msg:literal) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub struct $name;

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str($msg)
            }
        }

        impl std::error::Error for $name {}
    };
}

unit_error!(
    /// Error returned when a status code is outside `100..=999`.
    InvalidStatusCode,
    "invalid HTTP status code"
);
unit_error!(
    /// Error returned when a header name fails RFC 7230/9110 token validation.
    InvalidHeaderName,
    "invalid HTTP header name"
);
unit_error!(
    /// Error returned when a header value contains forbidden control bytes (CR, LF, NUL, DEL, etc.).
    InvalidHeaderValue,
    "invalid HTTP header value"
);
unit_error!(
    /// Error returned when a header value contains non-ASCII bytes and cannot be viewed as `&str`.
    ToStrError,
    "header value is not visible ASCII"
);

/// Standard HTTP request methods used by Bistre.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Method {
    Get,
    Post,
    Put,
    Delete,
    Patch,
    Head,
    Options,
}

impl Method {
    pub const GET: Self = Self::Get;
    pub const POST: Self = Self::Post;
    pub const PUT: Self = Self::Put;
    pub const DELETE: Self = Self::Delete;
    pub const PATCH: Self = Self::Patch;
    pub const HEAD: Self = Self::Head;
    pub const OPTIONS: Self = Self::Options;

    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Delete => "DELETE",
            Self::Patch => "PATCH",
            Self::Head => "HEAD",
            Self::Options => "OPTIONS",
        }
    }
}

impl fmt::Display for Method {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Compact HTTP status code (`100..=999`) without an embedded reason-phrase table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct StatusCode(u16);

impl StatusCode {
    pub const OK: Self = Self(200);
    pub const CREATED: Self = Self(201);
    pub const NO_CONTENT: Self = Self(204);
    pub const MOVED_PERMANENTLY: Self = Self(301);
    pub const FOUND: Self = Self(302);
    pub const SEE_OTHER: Self = Self(303);
    pub const NOT_MODIFIED: Self = Self(304);
    pub const BAD_REQUEST: Self = Self(400);
    pub const UNAUTHORIZED: Self = Self(401);
    pub const FORBIDDEN: Self = Self(403);
    pub const NOT_FOUND: Self = Self(404);
    pub const GONE: Self = Self(410);
    pub const TOO_MANY_REQUESTS: Self = Self(429);
    pub const INTERNAL_SERVER_ERROR: Self = Self(500);
    pub const BAD_GATEWAY: Self = Self(502);
    pub const SERVICE_UNAVAILABLE: Self = Self(503);
    pub const GATEWAY_TIMEOUT: Self = Self(504);

    pub const fn from_u16(src: u16) -> Result<Self, InvalidStatusCode> {
        if src >= 100 && src <= 999 {
            Ok(Self(src))
        } else {
            Err(InvalidStatusCode)
        }
    }

    pub const fn as_u16(self) -> u16 {
        self.0
    }

    pub const fn is_informational(self) -> bool {
        self.0 >= 100 && self.0 < 200
    }

    pub const fn is_success(self) -> bool {
        self.0 >= 200 && self.0 < 300
    }

    pub const fn is_redirection(self) -> bool {
        self.0 >= 300 && self.0 < 400
    }

    pub const fn is_client_error(self) -> bool {
        self.0 >= 400 && self.0 < 500
    }

    pub const fn is_server_error(self) -> bool {
        self.0 >= 500 && self.0 < 600
    }
}

impl PartialEq<u16> for StatusCode {
    fn eq(&self, other: &u16) -> bool {
        self.0 == *other
    }
}

impl fmt::Display for StatusCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}

const fn is_token_byte(b: u8) -> bool {
    if b.is_ascii_alphanumeric() {
        return true;
    }
    let mut rest: &[u8] = b"!#$%&'*+-.^_`|~";
    while let Some((&c, tail)) = rest.split_first() {
        if b == c {
            return true;
        }
        rest = tail;
    }
    false
}

const fn is_valid_static_header_name(src: &str) -> bool {
    let mut rest = src.as_bytes();
    if rest.is_empty() {
        return false;
    }
    while let Some((&b, tail)) = rest.split_first() {
        if !is_token_byte(b) || b.is_ascii_uppercase() {
            return false;
        }
        rest = tail;
    }
    true
}

/// Lowercase ASCII RFC 7230/9110 HTTP header name.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HeaderName(Cow<'static, str>);

impl HeaderName {
    /// Creates a [`HeaderName`] from a static lowercase ASCII token string.
    pub const fn from_static(src: &'static str) -> Self {
        assert!(
            is_valid_static_header_name(src),
            "invalid static header name"
        );
        Self(Cow::Borrowed(src))
    }

    /// Parses and lowercases an RFC 7230/9110 header name from raw bytes.
    pub fn from_bytes(src: &[u8]) -> Result<Self, InvalidHeaderName> {
        if src.is_empty() || !src.iter().copied().all(is_token_byte) {
            return Err(InvalidHeaderName);
        }
        let mut out = String::with_capacity(src.len());
        for &b in src {
            out.push(char::from(b.to_ascii_lowercase()));
        }
        Ok(Self(Cow::Owned(out)))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl AsRef<str> for HeaderName {
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Display for HeaderName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl TryFrom<&str> for HeaderName {
    type Error = InvalidHeaderName;

    fn try_from(value: &str) -> Result<Self, Self::Error> {
        Self::from_bytes(value.as_bytes())
    }
}

/// Standard HTTP header name constants used across `bistre-core`.
pub const ACCEPT: HeaderName = HeaderName::from_static("accept");
pub const ACCEPT_ENCODING: HeaderName = HeaderName::from_static("accept-encoding");
pub const ACCEPT_LANGUAGE: HeaderName = HeaderName::from_static("accept-language");
pub const AUTHORIZATION: HeaderName = HeaderName::from_static("authorization");
pub const CONTENT_ENCODING: HeaderName = HeaderName::from_static("content-encoding");
pub const CONTENT_LENGTH: HeaderName = HeaderName::from_static("content-length");
pub const CONTENT_TYPE: HeaderName = HeaderName::from_static("content-type");
pub const COOKIE: HeaderName = HeaderName::from_static("cookie");
pub const HOST: HeaderName = HeaderName::from_static("host");
pub const LOCATION: HeaderName = HeaderName::from_static("location");
pub const PROXY_AUTHORIZATION: HeaderName = HeaderName::from_static("proxy-authorization");
pub const RANGE: HeaderName = HeaderName::from_static("range");
pub const RETRY_AFTER: HeaderName = HeaderName::from_static("retry-after");
pub const USER_AGENT: HeaderName = HeaderName::from_static("user-agent");

const fn is_visible_ascii_or_tab(b: u8) -> bool {
    b == b'\t' || (b >= 0x20 && b <= 0x7e)
}

const fn is_valid_value_byte(b: u8) -> bool {
    is_visible_ascii_or_tab(b) || b >= 0x80
}

const fn is_valid_static_header_value(src: &str) -> bool {
    let mut rest = src.as_bytes();
    while let Some((&b, tail)) = rest.split_first() {
        if !is_visible_ascii_or_tab(b) {
            return false;
        }
        rest = tail;
    }
    true
}

/// Validated HTTP header field value (CR, LF, NUL, and ASCII control characters rejected).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HeaderValue(Cow<'static, [u8]>);

impl HeaderValue {
    /// Creates a [`HeaderValue`] from a static visible-ASCII string.
    pub const fn from_static(src: &'static str) -> Self {
        assert!(
            is_valid_static_header_value(src),
            "invalid static header value"
        );
        Self(Cow::Borrowed(src.as_bytes()))
    }

    /// Validates raw header value bytes, rejecting CR, LF, NUL, and other ASCII control bytes.
    pub fn from_bytes(src: &[u8]) -> Result<Self, InvalidHeaderValue> {
        if !src.iter().copied().all(is_valid_value_byte) {
            return Err(InvalidHeaderValue);
        }
        Ok(Self(Cow::Owned(src.to_vec())))
    }

    /// Validates a string header value, rejecting CR, LF, NUL, and other ASCII control bytes.
    #[expect(
        clippy::should_implement_trait,
        reason = "Provides inherent from_str constructor alongside FromStr impl."
    )]
    pub fn from_str(src: &str) -> Result<Self, InvalidHeaderValue> {
        Self::from_bytes(src.as_bytes())
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    /// Returns the value as `&str` if all bytes are visible ASCII or HTAB.
    pub fn to_str(&self) -> Result<&str, ToStrError> {
        if !self.0.iter().copied().all(is_visible_ascii_or_tab) {
            return Err(ToStrError);
        }
        std::str::from_utf8(&self.0).map_err(|_| ToStrError)
    }
}

impl TryFrom<&str> for HeaderValue {
    type Error = InvalidHeaderValue;

    fn try_from(value: &str) -> Result<Self, Self::Error> {
        Self::from_bytes(value.as_bytes())
    }
}

/// Owned header-name key accepted by [`HeaderMap::insert`] and [`HeaderMap::append`].
pub trait IntoHeaderName {
    fn into_header_name(self) -> HeaderName;
}

impl IntoHeaderName for HeaderName {
    fn into_header_name(self) -> HeaderName {
        self
    }
}

impl IntoHeaderName for &'static str {
    fn into_header_name(self) -> HeaderName {
        if is_valid_static_header_name(self) {
            HeaderName(Cow::Borrowed(self))
        } else if let Ok(name) = HeaderName::from_bytes(self.as_bytes()) {
            name
        } else {
            assert!(
                is_valid_static_header_name(self),
                "invalid static header name"
            );
            HeaderName(Cow::Borrowed(self))
        }
    }
}

/// Compact case-insensitive HTTP header multimap backed by a flat `Vec`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeaderMap {
    entries: Vec<(HeaderName, HeaderValue)>,
}

impl HeaderMap {
    pub const fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    pub const fn len(&self) -> usize {
        self.entries.len()
    }

    pub const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Replaces all existing values for `key` with `val`, returning the first replaced value.
    pub fn insert<K: IntoHeaderName>(&mut self, key: K, val: HeaderValue) -> Option<HeaderValue> {
        self.insert_inner(key.into_header_name(), val)
    }

    fn insert_inner(&mut self, name: HeaderName, val: HeaderValue) -> Option<HeaderValue> {
        let prev = self.remove_inner(name.as_str());
        self.entries.push((name, val));
        prev
    }

    /// Appends `val` under `key` without removing existing values; returns `true` if `key` already existed.
    pub fn append<K: IntoHeaderName>(&mut self, key: K, val: HeaderValue) -> bool {
        self.append_inner(key.into_header_name(), val)
    }

    fn append_inner(&mut self, name: HeaderName, val: HeaderValue) -> bool {
        let existed = self.get_inner(name.as_str()).is_some();
        self.entries.push((name, val));
        existed
    }

    /// Removes all entries matching `key` (ASCII case-insensitive), returning the first removed value.
    pub fn remove<K: AsRef<str>>(&mut self, key: K) -> Option<HeaderValue> {
        self.remove_inner(key.as_ref())
    }

    fn remove_inner(&mut self, target: &str) -> Option<HeaderValue> {
        let mut first = None;
        let mut i = 0;
        while i < self.entries.len() {
            if self
                .entries
                .get(i)
                .is_some_and(|(name, _)| name.as_str().eq_ignore_ascii_case(target))
            {
                let (_, val) = self.entries.remove(i);
                if first.is_none() {
                    first = Some(val);
                }
            } else {
                i += 1;
            }
        }
        first
    }

    /// Returns the first value associated with `key` (ASCII case-insensitive).
    pub fn get<K: AsRef<str>>(&self, key: K) -> Option<&HeaderValue> {
        self.get_inner(key.as_ref())
    }

    fn get_inner(&self, target: &str) -> Option<&HeaderValue> {
        self.entries
            .iter()
            .find(|(name, _)| name.as_str().eq_ignore_ascii_case(target))
            .map(|(_, value)| value)
    }

    /// Returns a view over all values associated with `key` (ASCII case-insensitive).
    pub fn get_all<K: AsRef<str>>(&self, key: K) -> GetAll<'_> {
        self.get_all_inner(key.as_ref())
    }

    fn get_all_inner(&self, target: &str) -> GetAll<'_> {
        GetAll {
            entries: &self.entries,
            target: target.to_owned(),
        }
    }

    pub fn contains_key<K: AsRef<str>>(&self, key: K) -> bool {
        self.get_inner(key.as_ref()).is_some()
    }

    pub fn iter(&self) -> Iter<'_> {
        Iter {
            inner: self.entries.iter(),
        }
    }
}

/// View over all values matching a header name in [`HeaderMap::get_all`].
#[derive(Debug)]
pub struct GetAll<'a> {
    entries: &'a [(HeaderName, HeaderValue)],
    target: String,
}

impl<'a> GetAll<'a> {
    pub fn iter(&self) -> GetAllIter<'a, '_> {
        GetAllIter {
            inner: self.entries.iter(),
            target: Cow::Borrowed(&self.target),
        }
    }
}

/// Iterator over matching header values returned by [`GetAll`].
#[derive(Debug)]
pub struct GetAllIter<'a, 'b> {
    inner: std::slice::Iter<'a, (HeaderName, HeaderValue)>,
    target: Cow<'b, str>,
}

impl<'a> Iterator for GetAllIter<'a, '_> {
    type Item = &'a HeaderValue;

    fn next(&mut self) -> Option<Self::Item> {
        for (name, val) in self.inner.by_ref() {
            if name.as_str().eq_ignore_ascii_case(&self.target) {
                return Some(val);
            }
        }
        None
    }
}

impl<'a> IntoIterator for GetAll<'a> {
    type Item = &'a HeaderValue;
    type IntoIter = GetAllIter<'a, 'static>;

    fn into_iter(self) -> Self::IntoIter {
        GetAllIter {
            inner: self.entries.iter(),
            target: Cow::Owned(self.target),
        }
    }
}

impl<'a, 'b> IntoIterator for &'b GetAll<'a> {
    type Item = &'a HeaderValue;
    type IntoIter = GetAllIter<'a, 'b>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

/// Borrowed iterator over `(name, value)` pairs in [`HeaderMap`].
#[derive(Debug)]
pub struct Iter<'a> {
    inner: std::slice::Iter<'a, (HeaderName, HeaderValue)>,
}

impl<'a> Iterator for Iter<'a> {
    type Item = (&'a HeaderName, &'a HeaderValue);

    fn next(&mut self) -> Option<Self::Item> {
        self.inner.next().map(|(k, v)| (k, v))
    }
}

impl IntoIterator for HeaderMap {
    type Item = (HeaderName, HeaderValue);
    type IntoIter = std::vec::IntoIter<(HeaderName, HeaderValue)>;

    fn into_iter(self) -> Self::IntoIter {
        self.entries.into_iter()
    }
}

impl<'a> IntoIterator for &'a HeaderMap {
    type Item = (&'a HeaderName, &'a HeaderValue);
    type IntoIter = Iter<'a>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

impl Extend<(HeaderName, HeaderValue)> for HeaderMap {
    fn extend<T: IntoIterator<Item = (HeaderName, HeaderValue)>>(&mut self, iter: T) {
        for (name, val) in iter {
            self.append(name, val);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn header_name_and_value_reject_injection_and_control_bytes() {
        assert!(HeaderName::from_bytes(b"").is_err());
        assert!(HeaderName::from_bytes(b"Bad Name").is_err());
        assert!(HeaderName::from_bytes(b"X-Test\r\n").is_err());
        assert!(HeaderName::from_bytes(b"X-Test:1").is_err());
        assert!(HeaderName::from_bytes(b"X-Test\0").is_err());
        let normalized = HeaderName::from_bytes(b"X-Custom-Header");
        assert!(normalized.is_ok_and(|n| n.as_str() == "x-custom-header"));

        assert!(HeaderValue::from_str("ok\r\nX-Injected: 1").is_err());
        assert!(HeaderValue::from_str("ok\nline").is_err());
        assert!(HeaderValue::from_str("ok\rline").is_err());
        assert!(HeaderValue::from_str("ok\0nul").is_err());
        assert!(HeaderValue::from_bytes(&[0x7f]).is_err());
        assert!(HeaderValue::from_bytes(&[0x01]).is_err());

        let obs = HeaderValue::from_bytes(&[0xff]);
        assert!(obs.is_ok());
        assert!(obs.is_ok_and(|v| v.to_str().is_err()));

        let ok_val = HeaderValue::from_str("text/plain; charset=utf-8\t1");
        assert!(ok_val.is_ok_and(|v| v.to_str() == Ok("text/plain; charset=utf-8\t1")));
    }

    #[test]
    fn header_map_case_insensitive_insert_append_get_all_and_remove() {
        let mut map = HeaderMap::new();
        assert!(map.is_empty());

        assert!(!map.append(
            HeaderName::from_static("set-cookie"),
            HeaderValue::from_static("a=1")
        ));
        assert!(map.append(
            HeaderName::from_static("set-cookie"),
            HeaderValue::from_static("b=2")
        ));
        assert_eq!(map.len(), 2);
        assert!(map.contains_key("Set-Cookie"));
        let all: Vec<&str> = map
            .get_all("SET-COOKIE")
            .iter()
            .filter_map(|v| match v.to_str() {
                Ok(s) => Some(s),
                Err(_) => None,
            })
            .collect();
        assert_eq!(all, vec!["a=1", "b=2"]);

        let prev = map.insert("Set-Cookie", HeaderValue::from_static("c=3"));
        assert_eq!(
            prev.as_ref().and_then(|v| match v.to_str() {
                Ok(s) => Some(s),
                Err(_) => None,
            }),
            Some("a=1")
        );
        assert_eq!(map.len(), 1);
        assert_eq!(
            map.get("set-cookie").and_then(|v| match v.to_str() {
                Ok(s) => Some(s),
                Err(_) => None,
            }),
            Some("c=3")
        );

        assert!(map.remove("SET-COOKIE").is_some());
        assert!(map.is_empty());
    }

    #[test]
    fn status_code_and_method_invariants() {
        assert!(StatusCode::from_u16(99).is_err());
        assert!(StatusCode::from_u16(1000).is_err());
        assert!(StatusCode::from_u16(100).is_ok_and(StatusCode::is_informational));
        assert!(StatusCode::OK.is_success());
        assert!(StatusCode::FOUND.is_redirection());
        assert!(StatusCode::TOO_MANY_REQUESTS.is_client_error());
        assert!(StatusCode::SERVICE_UNAVAILABLE.is_server_error());
        assert_eq!(StatusCode::CREATED.as_u16(), 201);
        assert_eq!(StatusCode::NOT_FOUND.to_string(), "404");

        assert_eq!(Method::GET.as_str(), "GET");
        assert_eq!(Method::POST.to_string(), "POST");
        assert_eq!(Method::PUT.as_str(), "PUT");
        assert_eq!(Method::DELETE.as_str(), "DELETE");
        assert_eq!(Method::PATCH.as_str(), "PATCH");
        assert_eq!(Method::HEAD.as_str(), "HEAD");
        assert_eq!(Method::OPTIONS.as_str(), "OPTIONS");
    }
}
