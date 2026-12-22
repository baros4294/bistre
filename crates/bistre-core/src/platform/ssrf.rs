//! `PublicWebTransport`: the only HTTP client allowed for model-directed fetches (Spec 04 / 06).
//!
//! - Public-IP pinning at connect time: a custom DNS resolver drops every non-public address,
//!   so DNS rebinding cannot swap a validated name for `127.0.0.1` between check and connect.
//! - `.no_proxy()` (proxy env vars never reroute model traffic) and `Policy::none()` redirects;
//!   up to [`MAX_REDIRECT_HOPS`] redirects are followed manually and each hop is re-validated.
//! - Full IANA special-purpose IPv4/IPv6 exclusions (incl. CGNAT, ULA, documentation ranges,
//!   6to4/Teredo, NAT64 and IPv4-mapped unwrapping), scoped `%zone` hosts, `*.localhost`, and
//!   URLs with embedded credentials are rejected.
//! - Bodies stream into a hard byte cap instead of buffering the whole response.
//! - Fail-closed: if the hardened client cannot be built, every request errors; it never falls
//!   back to the provider client.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, OnceLock};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use reqwest::{Method, StatusCode, Url};

/// Maximum manually followed redirects.
pub(crate) const MAX_REDIRECT_HOPS: usize = 6;
/// Global hard ceiling on post-decompression bytes read by `PublicWebTransport` (`A-135`).
pub(crate) const MAX_PUBLIC_DECOMPRESSED_BYTES: usize = 16 * 1024 * 1024;

/// Request body payload sent through [`PublicWebTransport::send_strict`].
pub(crate) enum PublicBody<'a> {
    Empty,
    Json(&'a serde_json::Value),
    Form(&'a [(String, String)]),
}

/// A fetched public page (body truncated at the caller's cap).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PublicFetch {
    pub final_url: String,
    pub status: u16,
    pub content_type: String,
    pub body: Vec<u8>,
    pub truncated: bool,
}

#[derive(Debug, Default)]
struct LazyPublicClients {
    client: OnceLock<Result<reqwest::Client, BistreError>>,
    stream_client: OnceLock<Result<reqwest::Client, BistreError>>,
}

/// Hardened transport for model-directed web traffic (lazy-initialized on first use).
#[derive(Debug, Clone)]
pub(crate) struct PublicWebTransport {
    clients: Arc<LazyPublicClients>,
}

impl Default for PublicWebTransport {
    fn default() -> Self {
        Self::new()
    }
}

fn blocked(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::NetworkDestinationBlocked, detail)
}

impl PublicWebTransport {
    /// Creates a lazy-initialized hardened transport; clients build on first request and stay fail-closed on failure.
    pub(crate) fn new() -> Self {
        Self {
            clients: Arc::new(LazyPublicClients::default()),
        }
    }

    fn lazy_init(
        slot: &OnceLock<Result<reqwest::Client, BistreError>>,
        build: fn(Arc<dyn Resolve>) -> Result<reqwest::Client, reqwest::Error>,
    ) -> BistreResult<&reqwest::Client> {
        slot.get_or_init(|| {
            build(Arc::new(PublicOnlyDnsResolver))
                .map_err(|_| blocked("public_transport_init_failed"))
        })
        .as_ref()
        .map_err(Clone::clone)
    }

    fn client(&self) -> BistreResult<&reqwest::Client> {
        Self::lazy_init(&self.clients.client, crate::http_clients::public_web_client)
    }

    fn stream_client(&self) -> BistreResult<&reqwest::Client> {
        Self::lazy_init(
            &self.clients.stream_client,
            crate::http_clients::public_stream_client,
        )
    }

    /// `GET` with manual redirect validation and a streamed `max_bytes` body cap.
    pub(crate) async fn get(&self, url: &str, max_bytes: usize) -> BistreResult<PublicFetch> {
        self.get_with_headers(url, &reqwest::header::HeaderMap::new(), max_bytes)
            .await
    }

    /// `GET` with explicit request headers, manual redirect validation, and a streamed
    /// `max_bytes` body cap. Cross-origin redirects forward ONLY a minimal safe header allowlist
    /// (`accept`, `accept-language`, `user-agent`), stripping credentials and custom headers (`A-145`).
    pub(crate) async fn get_with_headers(
        &self,
        url: &str,
        headers: &reqwest::header::HeaderMap,
        max_bytes: usize,
    ) -> BistreResult<PublicFetch> {
        let client = self.client()?;
        let mut current = validate_public_url(url)?;
        let mut active_headers = headers.clone();
        for _ in 0..=MAX_REDIRECT_HOPS {
            let resp = client
                .get(current.clone())
                .headers(active_headers.clone())
                .send()
                .await
                .map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "web_fetch")
                })?;
            if resp.status().is_redirection() {
                let location = resp
                    .headers()
                    .get(reqwest::header::LOCATION)
                    .ok_or_else(|| blocked("redirect_without_location"))?
                    .to_str()
                    .map_err(|_| blocked("redirect_without_location"))?;
                let next = current
                    .join(location)
                    .map_err(|_| blocked("redirect_invalid"))?;
                let validated = validate_public_url(next.as_str())?;
                let same_origin = validated.scheme() == current.scheme()
                    && validated.host_str() == current.host_str()
                    && validated.port_or_known_default() == current.port_or_known_default();
                if !same_origin {
                    active_headers = filter_cross_origin_redirect_headers(&active_headers);
                }
                current = validated;
                continue;
            }
            return read_capped_mode(resp, current.as_str(), max_bytes, false).await;
        }
        Err(blocked("too_many_redirects"))
    }

    /// Sends a JSON request with redirects disabled and a strict post-decompression body cap.
    pub(crate) async fn send_json(
        &self,
        method: Method,
        url: &str,
        headers: reqwest::header::HeaderMap,
        body: &serde_json::Value,
        max_bytes: usize,
    ) -> BistreResult<(StatusCode, reqwest::header::HeaderMap, Vec<u8>)> {
        self.send_strict(method, url, headers, PublicBody::Json(body), max_bytes)
            .await
    }

    /// Sends an empty, JSON, or form-encoded request with redirects disabled and a strict
    /// post-decompression body cap (`A-135`), failing closed on truncation.
    pub(crate) async fn send_strict(
        &self,
        method: Method,
        url: &str,
        headers: reqwest::header::HeaderMap,
        body: PublicBody<'_>,
        max_bytes: usize,
    ) -> BistreResult<(StatusCode, reqwest::header::HeaderMap, Vec<u8>)> {
        let mut req = self
            .client()?
            .request(method, validate_public_url(url)?)
            .headers(headers);
        req = match body {
            PublicBody::Empty => req,
            PublicBody::Json(v) => req.json(v),
            PublicBody::Form(pairs) => req
                .header(
                    reqwest::header::CONTENT_TYPE,
                    "application/x-www-form-urlencoded",
                )
                .body(encode_form_urlencoded(pairs)),
        };
        let resp = req.send().await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_connect")
        })?;
        let status = resp.status();
        if status.is_redirection() {
            return Err(blocked("redirect_refused"));
        }
        let resp_headers = resp.headers().clone();
        let fetched = read_capped_mode(resp, url, max_bytes, true).await?;
        Ok((status, resp_headers, fetched.body))
    }

    /// `POST`s JSON (when `body` is `Some`) or `GET`s (when `None`) and returns the response
    /// before its body is read, redirects refused and exchange limited to `max_open`.
    pub(crate) async fn open_json_stream(
        &self,
        url: &str,
        headers: reqwest::header::HeaderMap,
        body: Option<&serde_json::Value>,
        max_open: std::time::Duration,
    ) -> BistreResult<reqwest::Response> {
        let client = self.stream_client()?;
        let parsed = validate_public_url(url)?;
        let req = match body {
            Some(b) => client.post(parsed).headers(headers).json(b),
            None => client.get(parsed).headers(headers),
        };
        let resp = req.timeout(max_open).send().await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_connect")
        })?;
        if resp.status().is_redirection() {
            return Err(blocked("redirect_refused"));
        }
        Ok(resp)
    }
}

/// Encodes `(key, value)` pairs as `application/x-www-form-urlencoded` without requiring extra reqwest features.
pub(crate) fn encode_form_urlencoded(pairs: &[(String, String)]) -> String {
    match Url::parse_with_params("https://x.invalid/", pairs) {
        Ok(u) => u.query().unwrap_or_default().to_owned(),
        Err(_) => String::new(),
    }
}

/// Streams post-decompression bytes from `resp` up to `min(max_bytes, MAX_PUBLIC_DECOMPRESSED_BYTES)`.
/// When `fail_on_truncate` is true, overflow fails closed with `response_too_large` (`A-135`).
pub(crate) async fn read_capped_mode(
    mut resp: reqwest::Response,
    final_url: &str,
    max_bytes: usize,
    fail_on_truncate: bool,
) -> BistreResult<PublicFetch> {
    let cap = max_bytes.min(MAX_PUBLIC_DECOMPRESSED_BYTES);
    let status = resp.status().as_u16();
    let content_type = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| match v.to_str() {
            Ok(s) => Some(s.to_owned()),
            Err(_) => None,
        })
        .unwrap_or_default();
    let mut body = Vec::new();
    let mut truncated = false;
    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "body_read"))?
    {
        let room = cap.saturating_sub(body.len());
        if chunk.len() > room {
            if fail_on_truncate {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "response_too_large",
                ));
            }
            if let Some(head) = chunk.get(..room) {
                body.extend_from_slice(head);
            }
            truncated = true;
            break;
        }
        body.extend_from_slice(&chunk);
    }
    Ok(PublicFetch {
        final_url: final_url.to_owned(),
        status,
        content_type,
        body,
        truncated,
    })
}

/// Parses and validates a URL for public egress (scheme, credentials, host, literal IPs).
pub(crate) fn validate_public_url(raw: &str) -> BistreResult<Url> {
    let url = Url::parse(raw.trim()).map_err(|_| blocked("invalid_url"))?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err(blocked("scheme"));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(blocked("embedded_credentials"));
    }
    let host = url.host_str().ok_or_else(|| blocked("missing_host"))?;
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
    Ok(url)
}

/// Returns a filtered copy of `headers` keeping ONLY the minimal safe non-sensitive header
/// allowlist for cross-origin redirects (`accept`, `accept-language`, `user-agent`) (`A-145`).
pub fn filter_cross_origin_redirect_headers(
    headers: &reqwest::header::HeaderMap,
) -> reqwest::header::HeaderMap {
    let mut safe = reqwest::header::HeaderMap::new();
    for name in [
        reqwest::header::ACCEPT,
        reqwest::header::ACCEPT_LANGUAGE,
        reqwest::header::USER_AGENT,
    ] {
        for value in headers.get_all(&name) {
            safe.append(name.clone(), value.clone());
        }
    }
    safe
}

/// Returns `true` only for globally routable unicast addresses (unmapping IPv4-mapped IPv6
/// `::ffff:0:0/96` BEFORE policy evaluation [`A-145`]).
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_public_v4(v4),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => is_public_v4(v4),
            None => is_public_v6(v6),
        },
    }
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
const BLOCKED_V6: [([u16; 8], u32); 12] = [
    ([0, 0, 0, 0, 0, 0, 0, 0], 96), // unspecified, loopback, IPv4-compatible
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
    !BLOCKED_V6
        .iter()
        .any(|&(net, prefix)| in_v6(ip, net, prefix))
}

/// DNS resolver that only ever hands public addresses to the connector.
#[derive(Debug, Clone, Copy)]
struct PublicOnlyDnsResolver;

impl Resolve for PublicOnlyDnsResolver {
    fn resolve(&self, name: Name) -> Resolving {
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let lower = host.trim_end_matches('.').to_ascii_lowercase();
            if lower == "localhost" || lower.ends_with(".localhost") {
                return Err(
                    Box::new(blocked("localhost")) as Box<dyn std::error::Error + Send + Sync>
                );
            }
            let resolved: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                .await
                .map_err(|e| Box::new(e) as Box<dyn std::error::Error + Send + Sync>)?
                .filter(|addr| is_public_ip(addr.ip()))
                .collect();
            if resolved.is_empty() {
                return Err(Box::new(blocked("no_public_address"))
                    as Box<dyn std::error::Error + Send + Sync>);
            }
            Ok(Box::new(resolved.into_iter()) as Addrs)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED))
    }

    #[test]
    fn iana_special_purpose_ranges_are_blocked() {
        for blocked_ip in [
            "0.0.0.0",
            "10.1.2.3",
            "100.64.0.1",
            "100.127.255.254",
            "127.0.0.1",
            "169.254.169.254",
            "172.16.0.1",
            "172.31.255.255",
            "192.0.0.8",
            "192.0.2.1",
            "192.168.1.1",
            "198.18.0.1",
            "198.51.100.7",
            "203.0.113.9",
            "224.0.0.1",
            "240.0.0.1",
            "255.255.255.255",
            "::",
            "::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "64:ff9b::a00:1",
            "2001:db8::1",
            "2001::1",
            "2002::1",
            "3fff::1",
            "fc00::1",
            "fd12:3456::1",
            "fe80::1",
            "ff02::1",
        ] {
            assert!(
                !is_public_ip(ip(blocked_ip)),
                "{blocked_ip} must be blocked"
            );
        }
        for public_ip in [
            "1.1.1.1",
            "8.8.8.8",
            "100.128.0.1",
            "172.32.0.1",
            "2606:4700::1111",
            "64:ff9b::808:808",
            "::ffff:8.8.8.8",
        ] {
            assert!(is_public_ip(ip(public_ip)), "{public_ip} must be allowed");
        }
    }

    #[test]
    fn url_validation_rejects_local_credential_and_scoped_targets() {
        assert!(validate_public_url("https://example.com/page").is_ok());
        for bad in [
            "file:///etc/passwd",
            "ftp://example.com",
            "http://localhost:8080",
            "http://api.localhost/",
            "http://127.0.0.1/",
            "http://[::1]/",
            "http://[fe80::1%25eth0]/",
            "http://user:pass@example.com/",
            "http://169.254.169.254/latest/meta-data",
            "http://0x7f000001/",
        ] {
            assert!(validate_public_url(bad).is_err(), "{bad} must be rejected");
        }
    }

    #[tokio::test]
    async fn transport_refuses_loopback_even_via_dns_names() {
        let transport = PublicWebTransport::new();
        let res = transport.get("http://127.0.0.1:9/", 1024).await;
        assert_eq!(
            res.err().map(|e| e.key),
            Some(DiagnosticKey::NetworkDestinationBlocked)
        );
        assert!(transport.get("http://localhost:9/", 1024).await.is_err());
    }

    proptest::proptest! {
        #[test]
        fn rfc1918_and_link_local_ipv4_are_never_public(
            a in 0_u8..=255,
            b in 0_u8..=255,
            c in 0_u8..=255,
        ) {
            assert!(!is_public_ip(IpAddr::V4(Ipv4Addr::new(10, a, b, c))));
            assert!(!is_public_ip(IpAddr::V4(Ipv4Addr::new(127, a, b, c))));
            assert!(!is_public_ip(IpAddr::V4(Ipv4Addr::new(169, 254, b, c))));
            assert!(!is_public_ip(IpAddr::V4(Ipv4Addr::new(192, 168, b, c))));
            let mapped = Ipv4Addr::new(10, a, b, c).to_ipv6_mapped();
            assert!(!is_public_ip(IpAddr::V6(mapped)));
        }
    }
}
