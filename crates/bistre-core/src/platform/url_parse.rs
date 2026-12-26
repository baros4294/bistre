//! Lightweight URL parser over `http::Uri` without `url`, `idna`, or ICU4X tables.
//!
//! Handles scheme, authority (userinfo, ASCII/IPv4/IPv6 host, port), path, query editing,
//! RFC 3986 relative resolution, and WHATWG numeric IPv4 shorthand canonicalization for SSRF.

use std::fmt;
use std::net::Ipv4Addr;

/// Error returned when a URL string cannot be parsed or converted into an `http::Uri`.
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
    /// Validates and canonicalizes an `http`/`https` URL directly into its serialized string,
    /// avoiding intermediate component allocations on already-canonical domain URLs.
    pub(crate) fn parse_http_canonical(raw: &str) -> Option<String> {
        if raw.is_empty() || raw.bytes().any(|b| b <= 0x20 || b == 0x7F) {
            return None;
        }
        if let Some(after_scheme) = raw
            .strip_prefix("https://")
            .or_else(|| raw.strip_prefix("http://"))
            && let Some(slash) = after_scheme.find('/')
            && let Some(host) = after_scheme.get(..slash)
            && !host.is_empty()
            && host
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'.'))
            && host.bytes().any(|b| matches!(b, b'g'..=b'w' | b'y'..=b'z'))
        {
            return Some(raw.to_owned());
        }
        match Self::parse(raw) {
            Ok(parsed) if is_http_like(parsed.scheme()) && parsed.host_str().is_some() => {
                Some(parsed.into())
            }
            Ok(_) | Err(_) => None,
        }
    }

    /// Parses an absolute URL string.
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
            } else {
                path_raw.to_owned()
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

    /// Converts an `http`/`https` URL into a credential-free, fragment-free `http::Uri`.
    pub fn to_uri(&self) -> Result<http::Uri, UrlParseError> {
        if !is_http_like(&self.scheme) {
            return Err(UrlParseError("unsupported_uri_scheme"));
        }
        let host = self.host.as_deref().ok_or(UrlParseError("missing_host"))?;
        let authority = match self.port {
            Some(p) => format!("{host}:{p}"),
            None => host.to_owned(),
        };
        let path = if self.path.is_empty() {
            "/"
        } else {
            self.path.as_str()
        };
        let path_and_query = match self.query.as_deref() {
            Some(q) => format!("{path}?{q}"),
            None => path.to_owned(),
        };
        http::Uri::builder()
            .scheme(self.scheme.as_str())
            .authority(authority.as_str())
            .path_and_query(path_and_query.as_str())
            .build()
            .map_err(|_| UrlParseError("invalid_http_uri"))
    }

    fn rebuild_serialized(&mut self) {
        let cap = self.scheme.len()
            + 3
            + self.username.len()
            + self.password.as_ref().map_or(0, |p| p.len() + 2)
            + self.host.as_ref().map_or(0, String::len)
            + usize::from(self.port.is_some()) * 6
            + self.path.len()
            + self.query.as_ref().map_or(0, |q| q.len() + 1)
            + self.fragment.as_ref().map_or(0, |f| f.len() + 1);
        let mut out = String::with_capacity(cap);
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

fn is_valid_scheme(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    first.is_ascii_alphabetic()
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

fn has_scheme_prefix(s: &str) -> bool {
    s.split_once(':')
        .is_some_and(|(scheme, _)| is_valid_scheme(scheme))
}

fn is_http_like(scheme: &str) -> bool {
    matches!(scheme, "http" | "https")
}

fn default_port(scheme: &str) -> Option<u16> {
    match scheme {
        "http" | "ws" => Some(80),
        "https" | "wss" => Some(443),
        _ => None,
    }
}

type ParsedAuthority = (String, Option<String>, Option<String>, Option<u16>);

fn parse_authority(authority: &str, scheme: &str) -> Result<ParsedAuthority, UrlParseError> {
    let (userinfo, hostport) = match authority.rsplit_once('@') {
        Some((u, hp)) => (Some(u), hp),
        None => (None, authority),
    };
    let (username, password) = match userinfo {
        Some(u) => match u.split_once(':') {
            Some((user, pass)) => (user.to_owned(), Some(pass.to_owned())),
            None => (u.to_owned(), None),
        },
        None => (String::new(), None),
    };
    if hostport.is_empty() {
        if is_http_like(scheme) {
            return Err(UrlParseError("missing_host"));
        }
        return Ok((username, password, None, None));
    }
    let (raw_host, port) = if hostport.starts_with('[') {
        let close = hostport
            .find(']')
            .ok_or(UrlParseError("unclosed_ipv6_bracket"))?;
        let (bracketed, after) = hostport
            .split_at_checked(close + 1)
            .ok_or(UrlParseError("invalid_ipv6_host"))?;
        let port = parse_optional_port(after)?;
        (bracketed, port)
    } else {
        match hostport.rsplit_once(':') {
            Some((h, p)) => (h, Some(parse_port_digits(p)?)),
            None => (hostport, None),
        }
    };
    if raw_host.is_empty() {
        return Err(UrlParseError("missing_host"));
    }
    let normalized_host = normalize_host(raw_host)?;
    Ok((username, password, Some(normalized_host), port))
}

fn parse_optional_port(after: &str) -> Result<Option<u16>, UrlParseError> {
    if after.is_empty() {
        return Ok(None);
    }
    let digits = after
        .strip_prefix(':')
        .ok_or(UrlParseError("invalid_port_separator"))?;
    Ok(Some(parse_port_digits(digits)?))
}

fn parse_port_digits(digits: &str) -> Result<u16, UrlParseError> {
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return Err(UrlParseError("invalid_port"));
    }
    digits
        .parse::<u16>()
        .map_err(|_| UrlParseError("invalid_port"))
}

fn normalize_host(raw: &str) -> Result<String, UrlParseError> {
    let lower = raw.to_ascii_lowercase();
    if lower.starts_with('[') {
        if lower.contains('%') {
            return Ok(lower);
        }
        let inner = lower.trim_start_matches('[').trim_end_matches(']');
        let ip = inner
            .parse::<std::net::Ipv6Addr>()
            .map_err(|_| UrlParseError("invalid_ipv6"))?;
        return Ok(format!("[{ip}]"));
    }
    if lower.contains(['\\', ' ', '\t', '\r', '\n', '/']) {
        return Err(UrlParseError("invalid_host"));
    }
    if let Some(ipv4) = parse_whatwg_ipv4(&lower) {
        return Ok(ipv4.to_string());
    }
    Ok(lower)
}

/// Parses WHATWG/BSD numeric IPv4 forms (`0x7f000001`, `0177.0.0.1`, `2130706433`, `127.1`)
/// into a canonical `Ipv4Addr` so obfuscated loopback/RFC1918 literals cannot bypass SSRF checks.
fn parse_whatwg_ipv4(host: &str) -> Option<Ipv4Addr> {
    let trimmed = host.strip_suffix('.').unwrap_or(host);
    if trimmed.is_empty() {
        return None;
    }
    let parts: Vec<&str> = trimmed.split('.').collect();
    if parts.len() > 4 || parts.iter().any(|p| p.is_empty()) {
        return None;
    }
    let mut nums = Vec::with_capacity(parts.len());
    for part in &parts {
        nums.push(parse_ipv4_number(part)?);
    }
    let last = *nums.last()?;
    let prefix_count = nums.len().saturating_sub(1);
    for &n in nums.get(..prefix_count)? {
        if n > 255 {
            return None;
        }
    }
    let shift = u32::try_from(4_usize.saturating_sub(prefix_count)).unwrap_or(0);
    if shift == 0 || last >= (1_u64 << (8 * shift)) {
        return None;
    }
    let mut acc = last;
    for (idx, &n) in nums.get(..prefix_count)?.iter().enumerate() {
        let octet_shift = 8 * (3_u32.saturating_sub(u32::try_from(idx).unwrap_or(0)));
        acc |= n << octet_shift;
    }
    u32::try_from(acc).map_or(None, |v| Some(Ipv4Addr::from(v)))
}

fn parse_ipv4_number(part: &str) -> Option<u64> {
    if let Some(hex) = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X")) {
        if hex.is_empty() {
            return None;
        }
        return match u64::from_str_radix(hex, 16) {
            Ok(v) => Some(v),
            Err(_) => None,
        };
    }
    if part.len() > 1 && part.starts_with('0') {
        return match u64::from_str_radix(part, 8) {
            Ok(v) => Some(v),
            Err(_) => None,
        };
    }
    match part.parse::<u64>() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn merge_relative_path(base_path: &str, rel_path: &str) -> String {
    match base_path.rfind('/') {
        Some(idx) => {
            let prefix = base_path.get(..=idx).unwrap_or("/");
            format!("{prefix}{rel_path}")
        }
        None => format!("/{rel_path}"),
    }
}

fn remove_dot_segments(path: &str) -> String {
    let mut stack: Vec<&str> = Vec::new();
    let trailing_slash = path.ends_with('/') || path.ends_with("/.") || path.ends_with("/..");
    for seg in path.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                stack.pop();
            }
            other => stack.push(other),
        }
    }
    let mut out = String::from("/");
    out.push_str(&stack.join("/"));
    if trailing_slash && out.len() > 1 {
        out.push('/');
    }
    out
}

fn percent_encode_query(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'*' => {
                out.push(char::from(b));
            }
            b' ' => out.push('+'),
            other => {
                out.push('%');
                out.push(hex_upper(other >> 4));
                out.push(hex_upper(other & 0x0F));
            }
        }
    }
    out
}

fn hex_upper(nibble: u8) -> char {
    match nibble {
        0..=9 => char::from(b'0' + nibble),
        10..=15 => char::from(b'A' + (nibble - 10)),
        _ => '0',
    }
}

fn percent_decode_plus(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0_usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'+' {
            out.push(b' ');
            i += 1;
        } else if b == b'%'
            && let (Some(&hi), Some(&lo)) = (bytes.get(i + 1), bytes.get(i + 2))
            && let (Some(h), Some(l)) = (from_hex(hi), from_hex(lo))
        {
            out.push((h << 4) | l);
            i += 3;
        } else {
            out.push(b);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn url_parse_normalizes_whatwg_ipv4_and_resolves_relative_paths() -> TestResult {
        assert_eq!(
            Url::parse("http://0x7f000001/")?.host_str(),
            Some("127.0.0.1")
        );
        assert_eq!(
            Url::parse("http://2130706433/")?.host_str(),
            Some("127.0.0.1")
        );
        assert_eq!(Url::parse("http://127.1/")?.host_str(), Some("127.0.0.1"));

        let base = Url::parse("https://example.com/a/b/page.html?x=1")?;
        assert_eq!(base.join("../c")?.as_str(), "https://example.com/a/c");
        assert_eq!(
            base.join("/root?k=v")?.as_str(),
            "https://example.com/root?k=v"
        );
        assert_eq!(
            base.join("//cdn.example.com/js")?.as_str(),
            "https://cdn.example.com/js"
        );

        let mut edited = Url::parse("https://example.com/api?a=1")?;
        edited.query_pairs_mut().append_pair("key", "a b&c");
        assert_eq!(edited.as_str(), "https://example.com/api?a=1&key=a+b%26c");
        let pairs: Vec<(String, String)> = edited
            .query_pairs()
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        assert_eq!(
            pairs,
            vec![
                ("a".to_owned(), "1".to_owned()),
                ("key".to_owned(), "a b&c".to_owned()),
            ]
        );
        Ok(())
    }

    #[test]
    fn url_debug_redacts_password() -> TestResult {
        let url = Url::parse("https://alice:super-secret@example.com/path")?;
        let rendered = format!("{url:?}");
        assert!(rendered.contains("[REDACTED]"));
        assert!(!rendered.contains("super-secret"));
        Ok(())
    }
}
