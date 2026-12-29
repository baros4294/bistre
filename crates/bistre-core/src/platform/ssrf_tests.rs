//! Unit and security regression tests for `PublicWebTransport` and `is_public_ip`.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use super::*;
use crate::http_types::{AUTHORIZATION, COOKIE};

#[test]
fn url_validation_rejects_local_credential_and_scoped_targets() {
    assert!(validate_public_url("https://example.com/page").is_ok());
    for bad in [
        "file:///etc/passwd",
        "ftp://example.com",
        "http://localhost:8080",
        "http://localhost./",
        "http://api.localhost/",
        "http://127.0.0.1/",
        "http://[::1]/",
        "http://[::ffff:127.0.0.1]/",
        "http://[::ffff:169.254.169.254]/",
        "http://[64:ff9b::127.0.0.1]/",
        "http://[fe80::1%25eth0]/",
        "http://user:pass@example.com/",
        "http://169.254.169.254/latest/meta-data",
        "http://0x7f000001/",
        "http://2130706433/",
        "http://0177.0.0.1/",
        "http://127.1/",
    ] {
        assert!(validate_public_url(bad).is_err(), "{bad} must be rejected");
    }
}

#[test]
fn ipv6_special_ranges_mapped_siit_nat64_and_unassigned_are_classified_correctly() {
    // Public global unicast and NAT64 wrapping public IPv4.
    for good in [
        "93.184.216.34",
        "1.1.1.1",
        "2606:4700:4700::1111",
        "2001:4860:4860::8888",
        "::ffff:93.184.216.34",
        "64:ff9b::93.184.216.34",
    ] {
        let ip: IpAddr = good.parse().unwrap_or(IpAddr::V4(Ipv4Addr::LOCALHOST));
        assert!(is_public_ip(ip), "{good} should be public");
    }
    // Non-public IPv4, IPv4-mapped, NAT64 private, SIIT, 6to4, Teredo, ULA, docs, reserved.
    for bad in [
        "0.0.0.0",
        "100.64.0.1",
        "198.18.0.1",
        "224.0.0.1",
        "255.255.255.255",
        "::",
        "::1",
        "::127.0.0.1",
        "::ffff:127.0.0.1",
        "::ffff:10.0.0.1",
        "::ffff:0:127.0.0.1",
        "::ffff:0:93.184.216.34",
        "64:ff9b::127.0.0.1",
        "64:ff9b::169.254.169.254",
        "64:ff9b:1::1",
        "100::1",
        "2001::1",
        "2001:db8::1",
        "2002:7f00:1::1",
        "3fff::1",
        "5f00::1",
        "fc00::1",
        "fe80::1",
        "ff02::1",
        "4000::1",
        "8000::1",
    ] {
        let ip: IpAddr = bad.parse().unwrap_or(IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1)));
        assert!(!is_public_ip(ip), "{bad} must be rejected");
    }
}

#[test]
fn cross_origin_redirect_strips_credentials_and_keeps_safe_allowlist() {
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, HeaderValue::from_static("Bearer secret"));
    headers.insert(COOKIE, HeaderValue::from_static("sid=1"));
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT_LANGUAGE, HeaderValue::from_static("en-US"));
    headers.insert(USER_AGENT, HeaderValue::from_static("Bistre/1.0"));
    headers.insert("x-custom-secret", HeaderValue::from_static("leak"));

    let filtered = filter_cross_origin_redirect_headers(&headers);
    assert!(filtered.get(AUTHORIZATION).is_none());
    assert!(filtered.get(COOKIE).is_none());
    assert!(filtered.get("x-custom-secret").is_none());
    assert_eq!(filtered.len(), 3);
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

    let resolver = PublicOnlyDnsResolver::generic();
    assert!(resolver.resolve("localhost").await.is_err());
    assert!(resolver.resolve("sub.localhost.").await.is_err());
    assert!(resolver.resolve("fe80::1%eth0").await.is_err());
    assert!(resolver.resolve("127.0.0.1").await.is_err());
}

struct FixedTestDns(SocketAddr);

impl DnsResolver for FixedTestDns {
    fn resolve(&self, _host: &str) -> DnsResolving {
        let addr = self.0;
        Box::pin(async move { Ok(Box::new(std::iter::once(addr)) as DnsAddrs) })
    }
}

#[tokio::test]
async fn get_with_headers_blocks_redirect_to_disallowed_network_host_scope()
-> Result<(), Box<dyn std::error::Error>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let port = addr.port();
    let server = crate::task_spawn::spawn_erased(async move {
        for _ in 0..3 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0_u8; 1024];
            let Ok(n) = sock.read(&mut buf).await else {
                break;
            };
            let req = String::from_utf8_lossy(buf.get(..n).unwrap_or(&[]));
            let resp = if req.starts_with("GET /redirect-out ") {
                format!(
                    "HTTP/1.1 302 Found\r\nLocation: http://blocked.example:{port}/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
            } else if req.starts_with("GET /redirect-same ") {
                format!(
                    "HTTP/1.1 302 Found\r\nLocation: http://allowed.example:{port}/ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
            } else {
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    .to_owned()
            };
            if sock.write_all(resp.as_bytes()).await.is_err() {
                break;
            }
        }
    });

    let transport = PublicWebTransport::with_test_dns(Arc::new(FixedTestDns(addr)));
    let scope = NetworkHostScope::allow_hosts(["allowed.example"]);

    let blocked_err = transport
        .get_with_headers(
            &format!("http://allowed.example:{port}/redirect-out"),
            &HeaderMap::new(),
            4096,
            &scope,
        )
        .await
        .err()
        .ok_or("expected redirect to disallowed host to fail")?;
    assert_eq!(blocked_err.key, DiagnosticKey::NetworkDestinationBlocked);
    assert_eq!(
        blocked_err.detail_code.as_deref(),
        Some("capability_host_denied")
    );

    let allowed_ok = transport
        .get_with_headers(
            &format!("http://allowed.example:{port}/redirect-same"),
            &HeaderMap::new(),
            4096,
            &scope,
        )
        .await?;
    assert_eq!(allowed_ok.status, 200);
    assert_eq!(allowed_ok.body, b"ok");
    server.await?;
    Ok(())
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
        let nat64 = Ipv6Addr::new(0x64, 0xff9b, 0, 0, 0, 0, (10 << 8) | u16::from(a), (u16::from(b) << 8) | u16::from(c));
        assert!(!is_public_ip(IpAddr::V6(nat64)));
    }
}
