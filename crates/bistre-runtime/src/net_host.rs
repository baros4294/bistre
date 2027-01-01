//! Pure IANA special-purpose IPv4/IPv6 routability and public URL host validation.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use bistre_protocol::url_parse::Url;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Returns `true` only for globally routable unicast addresses (unmapping IPv4-mapped IPv6
/// `::ffff:0:0/96` and well-known NAT64 `64:ff9b::/96` before policy evaluation).
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_public_v4(v4),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => is_public_v4(v4),
            None => is_public_v6(v6),
        },
    }
}

fn blocked(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::NetworkDestinationBlocked, detail)
}

/// Validates that `url` carries no embedded credentials, no scoped IPv6 zone, no localhost host,
/// and no non-public literal IP address.
pub fn validate_public_url_host(url: &Url) -> BistreResult<()> {
    if !url.username().is_empty() || url.password().is_some() {
        return Err(blocked("embedded_credentials"));
    }
    let host = url
        .host_str()
        .filter(|h| !h.is_empty())
        .ok_or_else(|| blocked("missing_host"))?;
    if host.contains('%') {
        return Err(blocked("scoped_address"));
    }
    let lower = host.trim_end_matches('.').to_ascii_lowercase();
    if lower == "localhost" || lower.ends_with(".localhost") {
        return Err(blocked("localhost"));
    }
    let literal = lower.trim_start_matches('[').trim_end_matches(']');
    if let Ok(ip) = literal.parse::<IpAddr>()
        && !is_public_ip(ip)
    {
        return Err(blocked("non_public_ip"));
    }
    Ok(())
}

/// Parses and validates a URL for public egress (scheme, credentials, host, literal IPs).
pub fn validate_public_url(raw: &str) -> BistreResult<Url> {
    let url = Url::parse(raw.trim()).map_err(|_| blocked("invalid_url"))?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err(blocked("scheme"));
    }
    validate_public_url_host(&url)?;
    Ok(url)
}

fn in_v4(ip: Ipv4Addr, net: [u8; 4], prefix: u32) -> bool {
    let mask = if prefix == 0 {
        0
    } else {
        u32::MAX << (32 - prefix)
    };
    (u32::from(ip) & mask) == (u32::from(Ipv4Addr::from(net)) & mask)
}

fn is_public_v4(ip: Ipv4Addr) -> bool {
    const BLOCKED: [([u8; 4], u32); 16] = [
        ([0, 0, 0, 0], 8),       // "this network"
        ([10, 0, 0, 0], 8),      // RFC 1918
        ([100, 64, 0, 0], 10),   // CGNAT shared address space
        ([127, 0, 0, 0], 8),     // loopback
        ([169, 254, 0, 0], 16),  // link-local (cloud metadata)
        ([172, 16, 0, 0], 12),   // RFC 1918
        ([192, 0, 0, 0], 24),    // IETF protocol assignments
        ([192, 0, 2, 0], 24),    // TEST-NET-1
        ([192, 31, 196, 0], 24), // AS112-v4
        ([192, 52, 193, 0], 24), // AMT
        ([192, 88, 99, 0], 24),  // deprecated 6to4 relay anycast
        ([192, 168, 0, 0], 16),  // RFC 1918
        ([198, 18, 0, 0], 15),   // benchmarking
        ([198, 51, 100, 0], 24), // TEST-NET-2
        ([203, 0, 113, 0], 24),  // TEST-NET-3
        ([224, 0, 0, 0], 3),     // multicast (224/4) + reserved (240/4) + broadcast
    ];
    !BLOCKED.iter().any(|&(net, prefix)| in_v4(ip, net, prefix))
}

fn in_v6(ip: Ipv6Addr, net: [u16; 8], prefix: u32) -> bool {
    let mask = if prefix == 0 {
        0
    } else {
        u128::MAX << (128 - prefix)
    };
    (u128::from(ip) & mask) == (u128::from(Ipv6Addr::from(net)) & mask)
}

/// IANA special-purpose IPv6 blocks (beyond IPv4-mapped / NAT64 handling).
const BLOCKED_V6: [([u16; 8], u32); 13] = [
    ([0, 0, 0, 0, 0, 0, 0, 0], 96), // unspecified, loopback, IPv4-compatible
    ([0, 0, 0, 0, 0xffff, 0, 0, 0], 96), // SIIT IPv4-translated (RFC 2765)
    ([0x64, 0xff9b, 1, 0, 0, 0, 0, 0], 48), // local-use NAT64
    ([0x100, 0, 0, 0, 0, 0, 0, 0], 64), // discard-only
    ([0x2001, 0, 0, 0, 0, 0, 0, 0], 23), // IETF protocol assignments (incl. Teredo)
    ([0x2001, 0xdb8, 0, 0, 0, 0, 0, 0], 32), // documentation
    ([0x2002, 0, 0, 0, 0, 0, 0, 0], 16), // 6to4
    ([0x3fff, 0, 0, 0, 0, 0, 0, 0], 20), // documentation (RFC 9637)
    ([0x5f00, 0, 0, 0, 0, 0, 0, 0], 16), // segment routing SIDs
    ([0xfc00, 0, 0, 0, 0, 0, 0, 0], 7), // unique local
    ([0xfe80, 0, 0, 0, 0, 0, 0, 0], 10), // link-local
    ([0xfec0, 0, 0, 0, 0, 0, 0, 0], 10), // deprecated site-local
    ([0xff00, 0, 0, 0, 0, 0, 0, 0], 8), // multicast
];

fn is_public_v6(ip: Ipv6Addr) -> bool {
    // NAT64 well-known prefix embeds an IPv4 destination in the low 32 bits.
    if in_v6(ip, [0x64, 0xff9b, 0, 0, 0, 0, 0, 0], 96) {
        let low = u32::try_from(u128::from(ip) & 0xffff_ffff).unwrap_or(0);
        return is_public_v4(Ipv4Addr::from(low));
    }
    // Only IANA Global Unicast (2000::/3) is globally routable outside NAT64.
    if !in_v6(ip, [0x2000, 0, 0, 0, 0, 0, 0, 0], 3) {
        return false;
    }
    !BLOCKED_V6
        .iter()
        .any(|&(net, prefix)| in_v6(ip, net, prefix))
}
