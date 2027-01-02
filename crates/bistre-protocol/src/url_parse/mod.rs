//! Zero-dependency `std`-only URL parser without `http`, `url`, `idna`, or ICU4X tables.
//!
//! Handles scheme, authority (userinfo, ASCII/IPv4/IPv6 host, port), RFC 3986 path normalization,
//! query editing, relative resolution, and WHATWG numeric IPv4 shorthand canonicalization.

mod helpers;
#[cfg(test)]
mod tests;

use std::fmt;

pub use helpers::normalize_host;

use helpers::{
    default_port, has_scheme_prefix, is_http_like, is_valid_scheme, merge_relative_path,
    parse_authority, percent_decode_plus, percent_encode_query, remove_dot_segments,
};

/// Error returned when a URL string cannot be parsed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlParseError(&'static str);

impl fmt::Display for UrlParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.0)
    }
}

impl std::error::Error for UrlParseError {}

/// Parsed URL with cheap `as_str()` access and safe mutation helpers.
#[derive(Clone, PartialEq, Eq)]
pub struct Url {
    scheme: String,
    has_authority: bool,
    username: String,
    password: Option<String>,
    host: Option<String>,
    port: Option<u16>,
    path: String,
    query: Option<String>,
    fragment: Option<String>,
    serialized: String,
}

impl fmt::Debug for Url {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Url")
            .field("scheme", &self.scheme)
            .field("has_authority", &self.has_authority)
            .field("username", &self.username)
            .field("password", &self.password.as_ref().map(|_| "[REDACTED]"))
            .field("host", &self.host)
            .field("port", &self.port)
            .field("path", &self.path)
            .field("query", &self.query)
            .field("fragment", &self.fragment)
            .finish_non_exhaustive()
    }
}

impl Url {
    /// Parses an absolute URL string, normalizing hierarchical paths via RFC 3986 dot-segment removal.
    pub fn parse(raw: &str) -> Result<Self, UrlParseError> {
        if raw.is_empty() || raw.bytes().any(|b| b <= 0x20 || b == 0x7F) {
            return Err(UrlParseError("invalid_url_chars"));
        }
        let (scheme_raw, rest) = raw.split_once(':').ok_or(UrlParseError("missing_scheme"))?;
        if !is_valid_scheme(scheme_raw) {
            return Err(UrlParseError("invalid_scheme"));
        }
        let scheme = scheme_raw.to_ascii_lowercase();
        let (before_frag, fragment) = match rest.split_once('#') {
            Some((head, frag)) => (head, Some(frag.to_owned())),
            None => (rest, None),
        };
        let (before_query, query) = match before_frag.split_once('?') {
            Some((head, q)) => (head, Some(q.to_owned())),
            None => (before_frag, None),
        };
        if let Some(after_slashes) = before_query.strip_prefix("//") {
            let (authority, path_raw) = match after_slashes.find('/') {
                Some(idx) => {
                    let (a, p) = after_slashes
                        .split_at_checked(idx)
                        .ok_or(UrlParseError("invalid_authority"))?;
                    (a, p)
                }
                None => (after_slashes, ""),
            };
            let (username, password, host, port) = parse_authority(authority, &scheme)?;
            let path = if path_raw.is_empty() && is_http_like(&scheme) {
                "/".to_owned()
            } else if path_raw.is_empty() {
                String::new()
            } else {
                remove_dot_segments(path_raw)
            };
            let mut parsed = Self {
                scheme,
                has_authority: true,
                username,
                password,
                host,
                port,
                path,
                query,
                fragment,
                serialized: String::new(),
            };
            parsed.rebuild_serialized();
            Ok(parsed)
        } else {
            if is_http_like(&scheme) {
                return Err(UrlParseError("missing_authority"));
            }
            let mut parsed = Self {
                scheme,
                has_authority: false,
                username: String::new(),
                password: None,
                host: None,
                port: None,
                path: before_query.to_owned(),
                query,
                fragment,
                serialized: String::new(),
            };
            parsed.rebuild_serialized();
            Ok(parsed)
        }
    }

    pub fn as_str(&self) -> &str {
        &self.serialized
    }

    pub fn scheme(&self) -> &str {
        &self.scheme
    }

    pub fn username(&self) -> &str {
        &self.username
    }

    pub fn password(&self) -> Option<&str> {
        self.password.as_deref()
    }

    pub fn set_username(&mut self, username: &str) -> Result<(), UrlParseError> {
        if !self.has_authority || self.host.is_none() {
            return Err(UrlParseError("missing_authority"));
        }
        username.clone_into(&mut self.username);
        self.rebuild_serialized();
        Ok(())
    }

    pub fn set_password(&mut self, password: Option<&str>) -> Result<(), UrlParseError> {
        if !self.has_authority || self.host.is_none() {
            return Err(UrlParseError("missing_authority"));
        }
        self.password = password.map(str::to_owned);
        self.rebuild_serialized();
        Ok(())
    }

    pub fn host_str(&self) -> Option<&str> {
        self.host.as_deref()
    }

    pub fn port(&self) -> Option<u16> {
        self.port
    }

    pub fn port_or_known_default(&self) -> Option<u16> {
        self.port.or_else(|| default_port(&self.scheme))
    }

    pub fn path(&self) -> &str {
        &self.path
    }

    /// Returns an iterator over path segments for hierarchical URLs.
    pub fn path_segments(&self) -> Option<std::str::Split<'_, char>> {
        if !self.has_authority {
            return None;
        }
        Some(self.path.strip_prefix('/').unwrap_or(&self.path).split('/'))
    }

    pub fn set_path(&mut self, path: &str) {
        self.path = if self.has_authority && !path.is_empty() && !path.starts_with('/') {
            format!("/{path}")
        } else {
            path.to_owned()
        };
        self.rebuild_serialized();
    }

    pub fn query(&self) -> Option<&str> {
        self.query.as_deref()
    }

    pub fn set_query(&mut self, query: Option<&str>) {
        self.query = query.map(str::to_owned);
        self.rebuild_serialized();
    }

    /// Iterates over decoded `application/x-www-form-urlencoded` query pairs.
    pub fn query_pairs(
        &self,
    ) -> impl Iterator<Item = (std::borrow::Cow<'_, str>, std::borrow::Cow<'_, str>)> + '_ {
        self.query
            .as_deref()
            .into_iter()
            .flat_map(|q| q.split('&'))
            .filter(|part| !part.is_empty())
            .map(|part| match part.split_once('=') {
                Some((k, v)) => (
                    std::borrow::Cow::Owned(percent_decode_plus(k)),
                    std::borrow::Cow::Owned(percent_decode_plus(v)),
                ),
                None => (
                    std::borrow::Cow::Owned(percent_decode_plus(part)),
                    std::borrow::Cow::Borrowed(""),
                ),
            })
    }

    /// Returns a mutable query-pair editor that re-serializes the URL on drop.
    pub fn query_pairs_mut(&mut self) -> QueryPairsMut<'_> {
        QueryPairsMut { url: self }
    }

    /// Resolves a relative or absolute URL reference against `self` (RFC 3986).
    pub fn join(&self, input: &str) -> Result<Self, UrlParseError> {
        let trimmed = input.trim();
        if trimmed.is_empty() {
            return Ok(self.clone());
        }
        if trimmed.bytes().any(|b| b <= 0x20 || b == 0x7F) {
            return Err(UrlParseError("invalid_url_chars"));
        }
        if has_scheme_prefix(trimmed) {
            return Self::parse(trimmed);
        }
        if trimmed.starts_with("//") {
            return Self::parse(&format!("{}:{trimmed}", self.scheme));
        }
        let (before_frag, fragment) = match trimmed.split_once('#') {
            Some((head, frag)) => (head, Some(frag.to_owned())),
            None => (trimmed, None),
        };
        let (path_part, query_part) = match before_frag.split_once('?') {
            Some((p, q)) => (p, Some(q.to_owned())),
            None => (before_frag, None),
        };
        let mut next = self.clone();
        next.fragment = fragment;
        if path_part.is_empty() {
            if query_part.is_some() {
                next.query = query_part;
            }
        } else {
            let merged = if path_part.starts_with('/') {
                path_part.to_owned()
            } else {
                merge_relative_path(&self.path, path_part)
            };
            next.path = remove_dot_segments(&merged);
            next.query = query_part;
        }
        next.rebuild_serialized();
        Ok(next)
    }

    fn rebuild_serialized(&mut self) {
        let mut out = String::new();
        out.push_str(&self.scheme);
        out.push(':');
        if self.has_authority {
            out.push_str("//");
            if !self.username.is_empty() || self.password.is_some() {
                out.push_str(&self.username);
                if let Some(pw) = &self.password {
                    out.push(':');
                    out.push_str(pw);
                }
                out.push('@');
            }
            if let Some(host) = &self.host {
                out.push_str(host);
            }
            if let Some(port) = self.port
                && default_port(&self.scheme) != Some(port)
            {
                out.push(':');
                out.push_str(&port.to_string());
            }
        }
        out.push_str(&self.path);
        if let Some(q) = &self.query {
            out.push('?');
            out.push_str(q);
        }
        if let Some(frag) = &self.fragment {
            out.push('#');
            out.push_str(frag);
        }
        self.serialized = out;
    }
}

impl fmt::Display for Url {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.serialized)
    }
}

impl From<Url> for String {
    fn from(url: Url) -> Self {
        url.serialized
    }
}

/// Mutable query-pair editor returned by [`Url::query_pairs_mut`].
#[derive(Debug)]
pub struct QueryPairsMut<'a> {
    url: &'a mut Url,
}

impl QueryPairsMut<'_> {
    /// Clears the query string completely.
    pub fn clear(&mut self) -> &mut Self {
        self.url.query = None;
        self
    }

    /// Appends one `key=value` pair using `application/x-www-form-urlencoded` encoding.
    pub fn append_pair(&mut self, name: &str, value: &str) -> &mut Self {
        let encoded = format!(
            "{}={}",
            percent_encode_query(name),
            percent_encode_query(value)
        );
        match &mut self.url.query {
            Some(existing) if !existing.is_empty() => {
                existing.push('&');
                existing.push_str(&encoded);
            }
            slot => {
                *slot = Some(encoded);
            }
        }
        self
    }

    /// Appends multiple `(key, value)` pairs.
    pub fn extend_pairs<I, K, V>(&mut self, iter: I) -> &mut Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: AsRef<str>,
        V: AsRef<str>,
    {
        for (k, v) in iter {
            self.append_pair(k.as_ref(), v.as_ref());
        }
        self
    }
}

impl Drop for QueryPairsMut<'_> {
    fn drop(&mut self) {
        self.url.rebuild_serialized();
    }
}
