//! Minimal, zero-dependency HTTP primitives replacing the external `http` crate.
//!
//! Provides only the types Bistre uses: [`Method`], [`StatusCode`], [`HeaderName`],
//! [`HeaderValue`], [`HeaderMap`], and standard header name constants.

use std::borrow::Cow;
use std::fmt;

pub use super::http_headers::{GetAll, GetAllIter, HeaderMap, IntoHeaderName, Iter};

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

pub(super) const fn is_valid_static_header_name(src: &str) -> bool {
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

    pub(super) const fn from_borrowed_validated(src: &'static str) -> Self {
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

#[cfg(test)]
#[path = "http_types_tests.rs"]
mod tests;
