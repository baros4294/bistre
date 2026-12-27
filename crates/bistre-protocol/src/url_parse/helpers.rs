//! Authority, host normalization, RFC 3986 path, and query encoding helpers for [`super::Url`].

use std::net::{Ipv4Addr, Ipv6Addr};

use super::UrlParseError;

pub(super) fn is_valid_scheme(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    first.is_ascii_alphabetic()
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

pub(super) fn has_scheme_prefix(s: &str) -> bool {
    s.split_once(':')
        .is_some_and(|(scheme, _)| is_valid_scheme(scheme))
}

pub(super) fn is_http_like(scheme: &str) -> bool {
    matches!(scheme, "http" | "https")
}

pub(super) fn default_port(scheme: &str) -> Option<u16> {
    match scheme {
        "http" | "ws" => Some(80),
        "https" | "wss" => Some(443),
        _ => None,
    }
}

pub(super) type ParsedAuthority = (String, Option<String>, Option<String>, Option<u16>);

pub(super) fn parse_authority(
    authority: &str,
    scheme: &str,
) -> Result<ParsedAuthority, UrlParseError> {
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
    let normalized_host = normalize_url_host(raw_host)?;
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

fn normalize_url_host(raw: &str) -> Result<String, UrlParseError> {
    let lower = raw.to_ascii_lowercase();
    if lower.starts_with('[') {
        let inner = lower
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .ok_or(UrlParseError("invalid_ipv6"))?;
        if inner.contains(['[', ']']) || inner.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return Err(UrlParseError("invalid_ipv6"));
        }
        if inner.contains('%') {
            return Ok(lower);
        }
        let ip = inner
            .parse::<Ipv6Addr>()
            .map_err(|_| UrlParseError("invalid_ipv6"))?;
        return Ok(format!("[{ip}]"));
    }
    if lower.contains(['[', ']', '\\', ' ', '\t', '\r', '\n', '/', '?', '#', '@'])
        || lower.chars().any(char::is_control)
    {
        return Err(UrlParseError("invalid_host"));
    }
    if let Some(ipv4) = parse_whatwg_ipv4(&lower) {
        return Ok(ipv4.to_string());
    }
    Ok(lower)
}

/// Canonicalizes a hostname, WHATWG numeric IPv4 literal, or bare/bracketed IPv6 literal
/// for security boundary checks (`[ip]` for IPv6). Rejects control characters, whitespace,
/// credentials, path/query/fragment delimiters, zone-ID `%` smuggling, and malformed brackets.
pub fn normalize_host(raw: &str) -> Option<String> {
    if raw.chars().any(char::is_control) {
        return None;
    }
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.chars().any(char::is_whitespace)
        || trimmed.contains(['/', '\\', '?', '#', '@', '%'])
    {
        return None;
    }
    if trimmed.contains(['[', ']']) {
        let inner = trimmed
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))?;
        return match inner.parse::<Ipv6Addr>() {
            Ok(ip) => Some(format!("[{ip}]")),
            Err(_) => None,
        };
    }
    if trimmed.contains(':') {
        return match trimmed.parse::<Ipv6Addr>() {
            Ok(ip) => Some(format!("[{ip}]")),
            Err(_) => None,
        };
    }
    let stripped = trimmed.trim_end_matches('.');
    if stripped.is_empty() {
        return None;
    }
    let lower = stripped.to_ascii_lowercase();
    if let Some(ipv4) = parse_whatwg_ipv4(&lower) {
        return Some(ipv4.to_string());
    }
    Some(lower)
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

pub(super) fn merge_relative_path(base_path: &str, rel_path: &str) -> String {
    match base_path.rfind('/') {
        Some(idx) => {
            let prefix = base_path.get(..=idx).unwrap_or("/");
            format!("{prefix}{rel_path}")
        }
        None => format!("/{rel_path}"),
    }
}

pub(super) fn remove_dot_segments(path: &str) -> String {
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

pub(super) fn percent_encode_query(input: &str) -> String {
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

pub(super) fn percent_decode_plus(input: &str) -> String {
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
