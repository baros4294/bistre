//! The only place that builds `reqwest` clients (`clippy.toml` bans the builders elsewhere).
//!
//! Four policies exist, each built lazily per engine:
//! - **provider**: the shared provider client (OS verifier, keepalive, 300 s first-token read),
//!   wrapped in a generation-tracked [`SwappableHttpPool`] so OS sleep/wake evicts stale sockets.
//!   It follows **no** redirects: a cross-host redirect would carry `x-api-key` /
//!   `x-goog-api-key` and, for 307/308, the request body.
//! - **OTA**: update feeds and artifacts; credential-free, `.no_proxy()`, public-only DNS
//!   resolution, and at most [`MAX_OTA_REDIRECTS`] redirects rejecting HTTPS->HTTP downgrades,
//!   loopback, and RFC1918 / non-public targets (`A-079`).
//! - **loopback**: local MCP servers and local-server discovery (no proxy, no redirects).
//! - **public web**: model-directed fetches through `PublicWebTransport` (public-IP pinning).
#![expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned module for constructing reqwest clients"
)]

#[cfg(test)]
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use reqwest::dns::Resolve;

use crate::providers::ensure_tls_provider;
use crate::sse::INITIAL_LINE_TIMEOUT;

const USER_AGENT: &str = concat!("Bistre/", env!("CARGO_PKG_VERSION"));

/// Hard global ceiling on bodies read through [`read_body_capped`] (`A-135`).
pub(crate) const MAX_CAPPED_BODY_BYTES: usize = 256 * 1024 * 1024;

/// Monotonic generation bumped on OS wake / network restoration so idle TCP/HTTP2 pools drop.
static HTTP_POOL_GENERATION: AtomicU64 = AtomicU64::new(0);

/// Process-wide swappable provider pool cleared immediately on OS sleep/wake (`D5-4`).
static SHARED_PROVIDER_POOL: LazyLock<SwappableHttpPool> =
    LazyLock::new(|| SwappableHttpPool::with_optional_client(None, provider_client));

/// Returns the current HTTP keepalive pool generation counter.
pub(crate) fn http_pool_generation() -> u64 {
    HTTP_POOL_GENERATION.load(Ordering::Acquire)
}

/// Evicts idle HTTP keepalive pools by bumping the global pool generation and dropping the
/// cached default provider client so post-wake requests open fresh sockets (`D5-4`).
pub(crate) fn evict_idle_http_pools() -> u64 {
    let next = HTTP_POOL_GENERATION
        .fetch_add(1, Ordering::AcqRel)
        .wrapping_add(1);
    SHARED_PROVIDER_POOL.evict();
    next
}

/// Generation-tracked lazy HTTP client holder that rebuilds its `reqwest::Client` whenever
/// [`evict_idle_http_pools`] advances the generation. Pre-seeded clients stay pinned.
pub(crate) struct SwappableHttpPool {
    builder: fn() -> BistreResult<reqwest::Client>,
    pinned: bool,
    slot: Mutex<Option<(u64, reqwest::Client)>>,
}

impl std::fmt::Debug for SwappableHttpPool {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SwappableHttpPool")
            .field("pinned", &self.pinned)
            .finish_non_exhaustive()
    }
}

impl SwappableHttpPool {
    /// Creates a lazy pool; when `preseeded` is `Some`, that client stays pinned across wakes.
    pub(crate) fn with_optional_client(
        preseeded: Option<reqwest::Client>,
        builder: fn() -> BistreResult<reqwest::Client>,
    ) -> Self {
        let pinned = preseeded.is_some();
        let initial = preseeded.map(|c| (http_pool_generation(), c));
        Self {
            builder,
            pinned,
            slot: Mutex::new(initial),
        }
    }

    /// Returns a live `reqwest::Client` for the current wake generation, rebuilding on demand.
    pub(crate) fn get(&self) -> BistreResult<reqwest::Client> {
        let current_gen = http_pool_generation();
        {
            let guard = lock_or_recover(&self.slot, "http_pool");
            if let Some((cached_gen, client)) = guard.as_ref()
                && (self.pinned || *cached_gen == current_gen)
            {
                return Ok(client.clone());
            }
        }
        let fresh = (self.builder)()?;
        let mut guard = lock_or_recover(&self.slot, "http_pool");
        if let Some((cached_gen, existing)) = guard.as_ref()
            && (self.pinned || *cached_gen == current_gen)
        {
            return Ok(existing.clone());
        }
        *guard = Some((current_gen, fresh.clone()));
        Ok(fresh)
    }

    /// Drops any cached unpinned client so idle sockets close immediately.
    pub(crate) fn evict(&self) {
        if self.pinned {
            return;
        }
        let dropped = lock_or_recover(&self.slot, "http_pool").take();
        drop(dropped);
    }
}

/// Returns the shared generation-tracked provider client, freshly rebuilt after OS wake.
pub(crate) fn shared_provider_client() -> BistreResult<reqwest::Client> {
    SHARED_PROVIDER_POOL.get()
}

/// Builds a fresh provider client. The socket read timeout equals the 300 s first-token
/// budget; the tighter 90 s idle budget between chunks is enforced by the stream loop.
pub(crate) fn provider_client() -> BistreResult<reqwest::Client> {
    provider_client_builder()
        .build()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "http_client_init"))
}

/// The provider client for tests, resolving `host` to a loopback mock server so a request is
/// treated as a paid, non-local provider.
#[cfg(test)]
pub(crate) fn provider_client_resolving(
    host: &str,
    addr: SocketAddr,
) -> BistreResult<reqwest::Client> {
    provider_client_builder()
        .resolve(host, addr)
        .build()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "http_client_init"))
}

fn provider_client_builder() -> reqwest::ClientBuilder {
    ensure_tls_provider();
    reqwest::Client::builder()
        .user_agent(USER_AGENT)
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(INITIAL_LINE_TIMEOUT)
        .tcp_keepalive(Duration::from_secs(15))
        .pool_idle_timeout(Duration::from_secs(60))
        .http2_keep_alive_interval(Some(Duration::from_secs(20)))
        .http2_keep_alive_timeout(Duration::from_secs(10))
        .http2_keep_alive_while_idle(false)
}

/// Most redirects an OTA feed or artifact request follows.
pub(crate) const MAX_OTA_REDIRECTS: usize = 6;

/// Validates an initial OTA feed or artifact URL before issuing a request (`A-079`).
/// Accepts public `https://` URLs and loopback `http://` test feeds; refuses RFC1918,
/// link-local, loopback `https://`, embedded credentials, and non-HTTP(S) schemes.
pub(crate) fn validate_ota_initial_url(url: &reqwest::Url) -> Result<(), &'static str> {
    if !url.username().is_empty() || url.password().is_some() {
        return Err("ota_embedded_credentials");
    }
    match url.scheme() {
        "https" => {
            if crate::ssrf::validate_public_url_host(url).is_ok() {
                Ok(())
            } else {
                Err("ota_non_public_host")
            }
        }
        "http" => {
            if crate::net::is_loopback_url(url.as_str()) {
                Ok(())
            } else {
                Err("ota_insecure_http")
            }
        }
        _ => Err("ota_invalid_scheme"),
    }
}

/// Validates one OTA redirect hop from `origin` to `target` (`A-079`).
///
/// - Rejects hop counts at or above [`MAX_OTA_REDIRECTS`].
/// - Rejects any HTTPS->HTTP downgrade unconditionally.
/// - Rejects loopback, `localhost`, RFC1918, link-local, ULA, and embedded-credential targets
///   for all `https://` origins.
/// - Permits `http://` loopback -> `http://` loopback strictly for local loopback test feeds
///   while still rejecting RFC1918 and plain-HTTP public hosts.
pub(crate) fn validate_ota_redirect(
    origin: &reqwest::Url,
    target: &reqwest::Url,
    hop_count: usize,
) -> Result<(), &'static str> {
    if hop_count >= MAX_OTA_REDIRECTS {
        return Err("too many OTA redirects");
    }
    if !target.username().is_empty() || target.password().is_some() {
        return Err("ota redirect credentials refused");
    }
    if origin.scheme() == "https" {
        if target.scheme() != "https" {
            return Err("ota https downgrade refused");
        }
        if crate::ssrf::validate_public_url_host(target).is_err() {
            return Err("ota non-public redirect refused");
        }
        return Ok(());
    }
    if origin.scheme() == "http" && crate::net::is_loopback_url(origin.as_str()) {
        if target.scheme() == "https" && crate::ssrf::validate_public_url_host(target).is_ok() {
            return Ok(());
        }
        if target.scheme() == "http" && crate::net::is_loopback_url(target.as_str()) {
            return Ok(());
        }
    }
    Err("insecure OTA redirect")
}

/// Builds the hardened OTA client: credential-free, `.no_proxy()`, public-only DNS resolver,
/// and strict redirect validation rejecting downgrades, loopback, and RFC1918 targets (`A-079`).
pub(crate) fn ota_client() -> BistreResult<reqwest::Client> {
    ensure_tls_provider();
    reqwest::Client::builder()
        .user_agent(USER_AGENT)
        .no_proxy()
        .dns_resolver(Arc::new(crate::ssrf::PublicOnlyDnsResolver::ota()))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let Some(origin) = attempt.previous().first() else {
                return attempt.error("missing OTA redirect origin");
            };
            match validate_ota_redirect(origin, attempt.url(), attempt.previous().len()) {
                Ok(()) => attempt.follow(),
                Err(reason) => attempt.error(reason),
            }
        }))
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(60))
        .build()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_client_init"))
}

/// Builds a loopback-only client: no proxy, redirects refused, `timeout` per request.
pub(crate) fn loopback_client(
    connect: Duration,
    timeout: Duration,
) -> BistreResult<reqwest::Client> {
    ensure_tls_provider();
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(connect)
        .timeout(timeout)
        .build()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "loopback_client_init"))
}

/// Builds the snapshot sync HTTP client (`WebDAV` and S3-compatible endpoints).
/// Redirects are refused so Basic Auth and AWS `SigV4` credentials never leak cross-host.
pub(crate) fn sync_client() -> BistreResult<reqwest::Client> {
    ensure_tls_provider();
    reqwest::Client::builder()
        .user_agent(USER_AGENT)
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(60))
        .timeout(Duration::from_secs(300))
        .build()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sync_client_init"))
}

/// The public-web rules: a DNS resolver that admits only public addresses, no proxy, no
/// redirects, and a 10 s connect timeout.
fn public_builder(resolver: Arc<dyn Resolve>) -> reqwest::ClientBuilder {
    ensure_tls_provider();
    reqwest::Client::builder()
        .user_agent(USER_AGENT)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .dns_resolver(resolver)
        .connect_timeout(Duration::from_secs(10))
}

/// Builds the public-web client: 30 s per read and 60 s per request.
pub(crate) fn public_web_client(
    resolver: Arc<dyn Resolve>,
) -> Result<reqwest::Client, reqwest::Error> {
    public_builder(resolver)
        .read_timeout(Duration::from_secs(30))
        .timeout(Duration::from_secs(60))
        .build()
}

/// Builds the public-web client for streams that may stay silent: no read timeout, so each
/// request sets its own total timeout.
pub(crate) fn public_stream_client(
    resolver: Arc<dyn Resolve>,
) -> Result<reqwest::Client, reqwest::Error> {
    public_builder(resolver).build()
}

/// Reads the post-decompression body of `resp` up to `min(max_bytes, MAX_CAPPED_BODY_BYTES)`:
/// returns `broken` on I/O error and `too_large` as soon as the decompressed stream exceeds cap (`A-135`).
pub(crate) async fn read_body_capped(
    mut resp: reqwest::Response,
    max_bytes: usize,
    broken: BistreError,
    too_large: BistreError,
) -> BistreResult<Vec<u8>> {
    let cap = max_bytes.min(MAX_CAPPED_BODY_BYTES);
    let encoded = resp
        .headers()
        .contains_key(reqwest::header::CONTENT_ENCODING);
    if !encoded
        && resp
            .content_length()
            .is_some_and(|len| len > u64::try_from(cap).unwrap_or(u64::MAX))
    {
        return Err(too_large);
    }
    let prealloc = match resp.content_length().map(usize::try_from) {
        Some(Ok(len)) => len.min(cap).min(64 * 1024),
        Some(Err(_)) | None => 0,
    };
    let mut body = Vec::with_capacity(prealloc);
    loop {
        match resp.chunk().await {
            Ok(Some(chunk)) => {
                if body.len().saturating_add(chunk.len()) > cap {
                    return Err(too_large);
                }
                body.extend_from_slice(&chunk);
            }
            Ok(None) => return Ok(body),
            Err(err) => {
                tracing::debug!(%err, "response body broke off");
                return Err(broken);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{MockServer, Scripted};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// The OTA client follows redirects (GitHub release links) but never to plain `http` on a
    /// public host or RFC1918 targets.
    #[tokio::test]
    async fn ota_redirects_only_to_https_or_loopback() -> TestResult {
        let target = MockServer::start(vec![Scripted::status(200)]).await?;
        let origin = MockServer::start(vec![
            Scripted::status(302).with_header("Location", &format!("{}/asset", target.base())),
            Scripted::status(302).with_header("Location", "http://example.com/asset"),
            Scripted::status(302).with_header("Location", "https://10.0.0.1/asset"),
            Scripted::status(302).with_header("Location", "https://192.168.1.5/asset"),
        ])
        .await?;
        let client = ota_client()?;
        let followed = client.get(format!("{}/feed", origin.base())).send().await?;
        assert_eq!(followed.status(), 200, "loopback redirect is followed");
        assert!(
            client
                .get(format!("{}/feed", origin.base()))
                .send()
                .await
                .is_err(),
            "plain http on a public host is refused"
        );
        assert!(
            client
                .get(format!("{}/feed", origin.base()))
                .send()
                .await
                .is_err(),
            "RFC1918 10/8 redirect is refused"
        );
        assert!(
            client
                .get(format!("{}/feed", origin.base()))
                .send()
                .await
                .is_err(),
            "RFC1918 192.168/16 redirect is refused"
        );
        drop((origin.finish().await, target.finish().await));
        Ok(())
    }

    #[test]
    fn ota_redirect_policy_blocks_downgrade_loopback_and_rfc1918() -> TestResult {
        let origin = reqwest::Url::parse("https://github.com/baros4294/bistre/releases/latest")?;
        let public_ok = reqwest::Url::parse("https://objects.githubusercontent.com/pkg.AppImage")?;
        assert!(validate_ota_redirect(&origin, &public_ok, 1).is_ok());
        assert!(validate_ota_redirect(&origin, &public_ok, MAX_OTA_REDIRECTS).is_err());
        for blocked in [
            "http://objects.githubusercontent.com/pkg.AppImage",
            "http://127.0.0.1:8080/pkg",
            "https://127.0.0.1/pkg",
            "https://[::1]/pkg",
            "https://localhost/pkg",
            "https://sub.localhost/pkg",
            "https://10.0.0.1/pkg",
            "https://172.16.4.2/pkg",
            "https://192.168.1.1/pkg",
            "https://169.254.169.254/latest/meta-data",
            "https://[::ffff:127.0.0.1]/pkg",
            "https://user:pass@example.com/pkg",
        ] {
            let url = reqwest::Url::parse(blocked)?;
            assert!(
                validate_ota_redirect(&origin, &url, 1).is_err(),
                "{blocked} must be refused"
            );
        }
        let http_public_origin = reqwest::Url::parse("http://example.com/releases/latest")?;
        assert!(
            validate_ota_redirect(&http_public_origin, &public_ok, 1).is_err(),
            "non-loopback http origin must be refused"
        );
        let http_loopback_origin = reqwest::Url::parse("http://127.0.0.1:8080/feed")?;
        assert!(validate_ota_redirect(&http_loopback_origin, &public_ok, 1).is_ok());
        let https_loopback = reqwest::Url::parse("https://127.0.0.1/pkg")?;
        assert!(validate_ota_redirect(&http_loopback_origin, &https_loopback, 1).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn read_body_capped_enforces_post_decompression_ceiling() -> TestResult {
        // 40-byte valid RFC 1952 gzip payload that expands to 4096 bytes of 'a'.
        const GZIP_4096_A: [u8; 40] = [
            31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 237, 193, 1, 13, 0, 0, 0, 194, 160, 172, 239, 95,
            194, 30, 14, 40, 0, 0, 0, 224, 221, 0, 115, 220, 153, 156, 0, 16, 0, 0,
        ];
        let server = MockServer::start(vec![
            Scripted::bytes(&GZIP_4096_A).with_header("Content-Encoding", "gzip"),
            Scripted::bytes(&GZIP_4096_A).with_header("Content-Encoding", "gzip"),
        ])
        .await?;
        let client = loopback_client(Duration::from_secs(5), Duration::from_secs(5))?;
        let broken = BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "broken");
        let too_large = BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "too_large");

        let resp1 = client.get(format!("{}/bomb", server.base())).send().await?;
        let err = read_body_capped(resp1, 512, broken.clone(), too_large.clone())
            .await
            .err()
            .ok_or("decompressed overflow must fail")?;
        assert_eq!(err.detail_code.as_deref(), Some("too_large"));

        let resp2 = client.get(format!("{}/ok", server.base())).send().await?;
        let body = read_body_capped(resp2, 4096, broken, too_large).await?;
        assert_eq!(body.len(), 4096);
        assert!(body.iter().all(|&b| b == b'a'));
        drop(server.finish().await);
        Ok(())
    }

    #[test]
    fn evict_idle_http_pools_rotates_swappable_pool_and_preserves_pinned() -> TestResult {
        let dynamic = SwappableHttpPool::with_optional_client(None, provider_client);
        let pinned_client = provider_client()?;
        let pinned = SwappableHttpPool::with_optional_client(Some(pinned_client), provider_client);

        let before_gen = http_pool_generation();
        let _c1 = dynamic.get()?;
        let _p1 = pinned.get()?;

        let after_gen = evict_idle_http_pools();
        assert!(after_gen > before_gen);
        assert!(http_pool_generation() >= after_gen);

        let _c2 = dynamic.get()?;
        let cached_gen = lock_or_recover(&dynamic.slot, "http_pool")
            .as_ref()
            .map(|(g, _)| *g);
        assert!(cached_gen.is_some_and(|g| g >= after_gen));

        pinned.evict();
        assert!(lock_or_recover(&pinned.slot, "http_pool").is_some());
        Ok(())
    }

    #[test]
    fn validate_public_url_host_rejects_empty_and_missing_hosts() -> TestResult {
        for raw in [
            "custom:///path",
            "file:///etc/passwd",
            "mailto:user@example.com",
        ] {
            let parsed = reqwest::Url::parse(raw)?;
            let err = crate::ssrf::validate_public_url_host(&parsed)
                .err()
                .ok_or("empty or missing host must be rejected")?;
            assert_eq!(err.key, DiagnosticKey::NetworkDestinationBlocked);
            assert_eq!(err.detail_code.as_deref(), Some("missing_host"));
        }
        Ok(())
    }

    #[tokio::test]
    async fn dns_resolver_emits_generic_and_ota_diagnostic_details() -> TestResult {
        let cases = [
            (
                crate::ssrf::PublicOnlyDnsResolver::generic(),
                "localhost",
                "localhost",
            ),
            (
                crate::ssrf::PublicOnlyDnsResolver::generic(),
                "127.0.0.1",
                "no_public_address",
            ),
            (
                crate::ssrf::PublicOnlyDnsResolver::ota(),
                "sub.localhost",
                "ota_localhost",
            ),
            (
                crate::ssrf::PublicOnlyDnsResolver::ota(),
                "127.0.0.1",
                "ota_no_public_address",
            ),
        ];
        for (resolver, host, expected_detail) in cases {
            let name: reqwest::dns::Name = host.parse()?;
            let err = resolver
                .resolve(name)
                .await
                .err()
                .ok_or("non-public lookup must fail")?;
            let bistre_err = err
                .downcast_ref::<BistreError>()
                .ok_or("error must be BistreError")?;
            assert_eq!(bistre_err.key, DiagnosticKey::NetworkDestinationBlocked);
            assert_eq!(bistre_err.detail_code.as_deref(), Some(expected_detail));
        }
        Ok(())
    }
}
