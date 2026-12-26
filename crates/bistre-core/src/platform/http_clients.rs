//! The only place that builds `hyper` HTTP clients (`clippy.toml` bans the builders elsewhere).
//!
//! Four policies exist, each built lazily per engine:
//! - **provider**: the shared provider client (OS verifier, keepalive, no socket read timeout;
//!   streaming enforces [`StreamIdleTracker`] and control-plane calls set explicit request timeouts),
//!   wrapped in a generation-tracked [`SwappableHttpPool`] so OS sleep/wake evicts stale sockets.
//!   It follows **no** redirects: a cross-host redirect would carry `x-api-key` /
//!   `x-goog-api-key` and, for 307/308, the request body.
//! - **OTA**: update feeds and artifacts; credential-free, no proxy, public-only DNS
//!   resolution, and at most [`MAX_OTA_REDIRECTS`] redirects rejecting HTTPS->HTTP downgrades,
//!   loopback, and RFC1918 / non-public targets.
//! - **loopback**: local MCP servers and local-server discovery (no proxy, no redirects).
//! - **public web**: model-directed fetches through `PublicWebTransport` (public-IP pinning).
#![expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned module for constructing hyper legacy HTTP clients"
)]

use std::fmt;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, lock_or_recover};
use bytes::Bytes;
use http::header::{
    ACCEPT_ENCODING, CONTENT_ENCODING, CONTENT_LENGTH, HeaderMap, HeaderName, HeaderValue,
    LOCATION, PROXY_AUTHORIZATION, RANGE, USER_AGENT as HEADER_USER_AGENT,
};
use http::{Method, Request, StatusCode};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper_rustls::HttpsConnectorBuilder;
use hyper_util::client::legacy::Client as HyperClient;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::client::legacy::connect::dns::Name as DnsName;
use hyper_util::rt::TokioExecutor;
use rustls::ClientConfig;
use rustls_platform_verifier::Verifier;
use tower_service::Service;

use crate::platform::http_gzip::GzipStreamDecoder;
use crate::platform::http_proxy::{AppConnector, resolve_env_proxy};
use crate::providers::ensure_tls_provider;
use crate::tool_spill::err_internal;
use crate::url_parse::{Url, UrlParseError};

const USER_AGENT: &str = concat!("Bistre/", env!("CARGO_PKG_VERSION"));

/// Hard global ceiling on bodies read through [`read_body_capped`].
pub(crate) const MAX_CAPPED_BODY_BYTES: usize = 256 * 1024 * 1024;

/// Most redirects an OTA feed or artifact request follows.
pub(crate) const MAX_OTA_REDIRECTS: usize = 6;

type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// Resolved socket addresses returned by a [`DnsResolver`].
pub(crate) type DnsAddrs = Box<dyn Iterator<Item = SocketAddr> + Send>;

/// Boxed future returned by [`DnsResolver::resolve`].
pub(crate) type DnsResolving = Pin<Box<dyn Future<Output = Result<DnsAddrs, BoxError>> + Send>>;

/// Custom DNS resolver abstraction used for SSRF public-IP pinning and test host overrides.
pub(crate) trait DnsResolver: Send + Sync {
    fn resolve(&self, name: DnsName) -> DnsResolving;
}

#[derive(Clone)]
struct DynDnsService(Arc<dyn DnsResolver>);

impl Service<DnsName> for DynDnsService {
    type Response = DnsAddrs;
    type Error = BoxError;
    type Future = DnsResolving;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, name: DnsName) -> Self::Future {
        self.0.resolve(name)
    }
}

struct SystemDnsResolver;

impl DnsResolver for SystemDnsResolver {
    fn resolve(&self, name: DnsName) -> DnsResolving {
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let addrs: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                .await
                .map_err(|e| Box::new(e) as BoxError)?
                .collect();
            Ok(Box::new(addrs.into_iter()) as DnsAddrs)
        })
    }
}

#[cfg(test)]
struct OverrideDnsResolver {
    host: String,
    addr: SocketAddr,
}

#[cfg(test)]
impl DnsResolver for OverrideDnsResolver {
    fn resolve(&self, name: DnsName) -> DnsResolving {
        if name.as_str().eq_ignore_ascii_case(&self.host) {
            let addr = self.addr;
            return Box::pin(async move { Ok(Box::new(std::iter::once(addr)) as DnsAddrs) });
        }
        SystemDnsResolver.resolve(name)
    }
}

/// Transport error returned by [`HttpClient`] and [`HttpResponse`].
#[derive(Debug)]
pub struct HttpError {
    message: String,
    timeout: bool,
}

impl HttpError {
    fn msg(reason: impl Into<String>) -> Self {
        Self {
            message: reason.into(),
            timeout: false,
        }
    }

    fn timeout(reason: &'static str) -> Self {
        Self {
            message: reason.to_owned(),
            timeout: true,
        }
    }

    pub fn is_timeout(&self) -> bool {
        self.timeout
    }
}

impl fmt::Display for HttpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for HttpError {}

/// Conversion into a parsed [`Url`] for [`HttpClient`] request constructors.
pub trait IntoUrl {
    fn into_url(self) -> Result<Url, UrlParseError>;
}

impl IntoUrl for Url {
    fn into_url(self) -> Result<Url, UrlParseError> {
        Ok(self)
    }
}

impl IntoUrl for &Url {
    fn into_url(self) -> Result<Url, UrlParseError> {
        Ok(self.clone())
    }
}

impl IntoUrl for &str {
    fn into_url(self) -> Result<Url, UrlParseError> {
        Url::parse(self)
    }
}

impl IntoUrl for String {
    fn into_url(self) -> Result<Url, UrlParseError> {
        Url::parse(&self)
    }
}

impl IntoUrl for &String {
    fn into_url(self) -> Result<Url, UrlParseError> {
        Url::parse(self)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RedirectPolicy {
    None,
    Ota,
}

#[derive(Debug, Clone)]
struct ClientPolicy {
    user_agent: Option<&'static str>,
    redirect_policy: RedirectPolicy,
    use_env_proxy: bool,
    read_timeout: Option<Duration>,
    total_timeout: Option<Duration>,
}

/// Thin internal HTTP/1.1 client backed by `hyper`, `hyper-util`, and `hyper-rustls`.
#[derive(Clone)]
pub struct HttpClient {
    inner: HyperClient<AppConnector<DynDnsService>, Full<Bytes>>,
    policy: ClientPolicy,
}

impl fmt::Debug for HttpClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HttpClient")
            .field("policy", &self.policy)
            .finish_non_exhaustive()
    }
}

impl HttpClient {
    pub fn get(&self, url: impl IntoUrl) -> HttpRequestBuilder {
        self.request(Method::GET, url)
    }

    pub fn post(&self, url: impl IntoUrl) -> HttpRequestBuilder {
        self.request(Method::POST, url)
    }

    pub fn delete(&self, url: impl IntoUrl) -> HttpRequestBuilder {
        self.request(Method::DELETE, url)
    }

    pub fn request(&self, method: Method, url: impl IntoUrl) -> HttpRequestBuilder {
        HttpRequestBuilder {
            client: self.clone(),
            method,
            url: url.into_url(),
            headers: HeaderMap::new(),
            header_err: None,
            body: Bytes::new(),
            timeout: None,
        }
    }
}

/// Builder for a single outbound HTTP request.
#[derive(Debug)]
pub struct HttpRequestBuilder {
    client: HttpClient,
    method: Method,
    url: Result<Url, UrlParseError>,
    headers: HeaderMap,
    header_err: Option<&'static str>,
    body: Bytes,
    timeout: Option<Duration>,
}

impl HttpRequestBuilder {
    pub fn headers(mut self, headers: HeaderMap) -> Self {
        for (name, value) in headers {
            if let Some(n) = name {
                self.headers.insert(n, value);
            }
        }
        self
    }

    pub fn header<K, V>(mut self, key: K, value: V) -> Self
    where
        K: TryInto<HeaderName>,
        V: TryInto<HeaderValue>,
    {
        match (key.try_into(), value.try_into()) {
            (Ok(k), Ok(v)) => {
                self.headers.insert(k, v);
            }
            _ => {
                self.header_err = Some("invalid_header");
            }
        }
        self
    }

    pub fn body(mut self, body: impl Into<Bytes>) -> Self {
        self.body = body.into();
        self
    }

    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = Some(timeout);
        self
    }

    /// Dispatches the request, enforcing timeouts and (for OTA) validated redirects.
    pub async fn send(self) -> Result<HttpResponse, HttpError> {
        if let Some(err) = self.header_err {
            return Err(HttpError::msg(err));
        }
        let initial_url = self.url.map_err(|e| HttpError::msg(e.to_string()))?;
        let total_timeout = self.timeout.or(self.client.policy.total_timeout);
        let fut = execute_request(
            self.client,
            self.method,
            initial_url,
            self.headers,
            self.body,
        );
        match total_timeout {
            Some(limit) => tokio::time::timeout(limit, fut)
                .await
                .map_err(|_| HttpError::timeout("request_timeout"))?,
            None => fut.await,
        }
    }
}

async fn execute_request(
    client: HttpClient,
    mut method: Method,
    initial_url: Url,
    mut headers: HeaderMap,
    mut body: Bytes,
) -> Result<HttpResponse, HttpError> {
    let origin = initial_url.clone();
    let mut current = initial_url;
    let mut hops = 0_usize;
    loop {
        let resp = send_once(&client, &method, &current, &headers, body.clone()).await?;
        if client.policy.redirect_policy == RedirectPolicy::Ota && resp.status().is_redirection() {
            hops += 1;
            let loc = resp
                .headers()
                .get(LOCATION)
                .and_then(|v| match v.to_str() {
                    Ok(s) => Some(s),
                    Err(_) => None,
                })
                .ok_or_else(|| HttpError::msg("ota_redirect_missing_location"))?;
            let next = current
                .join(loc)
                .map_err(|_| HttpError::msg("ota_redirect_invalid_location"))?;
            validate_ota_redirect(&origin, &next, hops).map_err(HttpError::msg)?;
            if matches!(
                resp.status(),
                StatusCode::MOVED_PERMANENTLY | StatusCode::FOUND | StatusCode::SEE_OTHER
            ) && method != Method::HEAD
            {
                method = Method::GET;
                body = Bytes::new();
            }
            if next.scheme() != current.scheme()
                || next.host_str() != current.host_str()
                || next.port_or_known_default() != current.port_or_known_default()
            {
                headers = crate::ssrf::filter_cross_origin_redirect_headers(&headers);
            }
            current = next;
            continue;
        }
        return Ok(resp);
    }
}

async fn send_once(
    client: &HttpClient,
    method: &Method,
    url: &Url,
    headers: &HeaderMap,
    body: Bytes,
) -> Result<HttpResponse, HttpError> {
    let uri = url.to_uri().map_err(|e| HttpError::msg(e.to_string()))?;
    let mut req_builder = Request::builder().method(method.clone()).uri(uri.clone());
    let mut out_headers = headers.clone();
    if let Some(ua) = client.policy.user_agent
        && !out_headers.contains_key(HEADER_USER_AGENT)
    {
        out_headers.insert(HEADER_USER_AGENT, HeaderValue::from_static(ua));
    }
    if !out_headers.contains_key(ACCEPT_ENCODING) && !out_headers.contains_key(RANGE) {
        out_headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("gzip"));
    }
    if client.policy.use_env_proxy
        && uri.scheme_str() == Some("http")
        && let Some(proxy) = resolve_env_proxy(&uri)
        && let Some(auth) = proxy.basic_auth
        && let Ok(val) = HeaderValue::from_str(&auth)
    {
        out_headers.insert(PROXY_AUTHORIZATION, val);
    }
    if let Some(map) = req_builder.headers_mut() {
        *map = out_headers;
    }
    let req = req_builder
        .body(Full::new(body))
        .map_err(|e| HttpError::msg(e.to_string()))?;
    let send_fut = client.inner.request(req);
    let raw_resp = match client.policy.read_timeout {
        Some(limit) => tokio::time::timeout(limit, send_fut)
            .await
            .map_err(|_| HttpError::timeout("read_timeout"))?
            .map_err(|e| HttpError::msg(e.to_string()))?,
        None => send_fut.await.map_err(|e| HttpError::msg(e.to_string()))?,
    };
    let (parts, incoming) = raw_resp.into_parts();
    let is_gzip = parts
        .headers
        .get_all(CONTENT_ENCODING)
        .iter()
        .any(|v| match v.to_str() {
            Ok(s) => s
                .split(',')
                .any(|tok| tok.trim().eq_ignore_ascii_case("gzip")),
            Err(_) => false,
        });
    Ok(HttpResponse {
        status: parts.status,
        headers: parts.headers,
        body: incoming,
        read_timeout: client.policy.read_timeout,
        gzip: if is_gzip {
            Some(GzipStreamDecoder::new())
        } else {
            None
        },
        eof: false,
    })
}

/// Streaming HTTP response with transparent bounded RFC 1952 gzip decompression.
pub struct HttpResponse {
    status: StatusCode,
    headers: HeaderMap,
    body: Incoming,
    read_timeout: Option<Duration>,
    gzip: Option<GzipStreamDecoder>,
    eof: bool,
}

impl fmt::Debug for HttpResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HttpResponse")
            .field("status", &self.status)
            .field("gzip", &self.gzip.is_some())
            .finish_non_exhaustive()
    }
}

impl HttpResponse {
    pub fn status(&self) -> StatusCode {
        self.status
    }

    pub fn headers(&self) -> &HeaderMap {
        &self.headers
    }

    pub fn content_length(&self) -> Option<u64> {
        if self.gzip.is_some() {
            return None;
        }
        let val = self.headers.get(CONTENT_LENGTH)?;
        match val.to_str() {
            Ok(s) => match s.trim().parse::<u64>() {
                Ok(n) => Some(n),
                Err(_) => None,
            },
            Err(_) => None,
        }
    }

    /// Reads the next chunk of response bytes (decompressed in bounded chunks if gzipped).
    pub async fn chunk(&mut self) -> Result<Option<Bytes>, HttpError> {
        if self.gzip.is_some() {
            return self.next_gzip_chunk().await;
        }
        self.next_raw_chunk().await
    }

    /// Collects the full response body into `Bytes`.
    pub async fn bytes(mut self) -> Result<Bytes, HttpError> {
        let mut out = Vec::new();
        while let Some(chunk) = self.chunk().await? {
            out.extend_from_slice(&chunk);
        }
        Ok(Bytes::from(out))
    }

    async fn next_raw_chunk(&mut self) -> Result<Option<Bytes>, HttpError> {
        loop {
            let next_fut = self.body.frame();
            let frame_opt = match self.read_timeout {
                Some(limit) => tokio::time::timeout(limit, next_fut)
                    .await
                    .map_err(|_| HttpError::timeout("read_timeout"))?,
                None => next_fut.await,
            };
            let Some(frame_res) = frame_opt else {
                self.eof = true;
                return Ok(None);
            };
            let frame = frame_res.map_err(|e| HttpError::msg(e.to_string()))?;
            if let Ok(data) = frame.into_data()
                && !data.is_empty()
            {
                return Ok(Some(data));
            }
        }
    }

    async fn next_gzip_chunk(&mut self) -> Result<Option<Bytes>, HttpError> {
        loop {
            if let Some(dec) = self.gzip.as_mut() {
                if let Some(chunk) = dec.next_output_chunk(self.eof).map_err(HttpError::msg)? {
                    return Ok(Some(chunk));
                }
                if dec.is_done() || self.eof {
                    return Ok(None);
                }
            } else {
                return Ok(None);
            }
            match self.next_raw_chunk().await? {
                Some(raw) => {
                    if let Some(dec) = self.gzip.as_mut() {
                        dec.push_input(&raw);
                    }
                }
                None => {
                    self.eof = true;
                }
            }
        }
    }
}

struct ClientBuildSpec {
    resolver: Arc<dyn DnsResolver>,
    policy: ClientPolicy,
    connect_timeout: Duration,
    tcp_keepalive: Option<Duration>,
    pool_idle_timeout: Option<Duration>,
}

fn build_tls_config() -> Result<Arc<ClientConfig>, HttpError> {
    ensure_tls_provider();
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let verifier =
        Verifier::new(Arc::clone(&provider)).map_err(|e| HttpError::msg(e.to_string()))?;
    let cfg = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| HttpError::msg(e.to_string()))?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    Ok(Arc::new(cfg))
}

fn build_hyper_client(spec: ClientBuildSpec) -> Result<HttpClient, HttpError> {
    let tls_config = build_tls_config()?;
    let mut http = HttpConnector::new_with_resolver(DynDnsService(spec.resolver));
    http.enforce_http(false);
    http.set_connect_timeout(Some(spec.connect_timeout));
    http.set_keepalive(spec.tcp_keepalive);
    http.set_nodelay(true);
    let https = HttpsConnectorBuilder::new()
        .with_tls_config((*tls_config).clone())
        .https_or_http()
        .enable_http1()
        .wrap_connector(http);
    let connector = AppConnector::new(
        https,
        tls_config,
        spec.policy.use_env_proxy,
        spec.connect_timeout,
    );
    let mut builder = HyperClient::builder(TokioExecutor::new());
    if let Some(idle) = spec.pool_idle_timeout {
        builder.pool_idle_timeout(idle);
    }
    Ok(HttpClient {
        inner: builder.build(connector),
        policy: spec.policy,
    })
}

/// Monotonic generation bumped on OS wake / network restoration so idle TCP/HTTP pools drop.
static HTTP_POOL_GENERATION: AtomicU64 = AtomicU64::new(0);

/// Process-wide swappable provider pool cleared immediately on OS sleep/wake (`D5-4`).
static SHARED_PROVIDER_POOL: LazyLock<SwappableHttpPool> =
    LazyLock::new(|| SwappableHttpPool::with_optional_client(None, provider_client));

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

/// Generation-tracked lazy HTTP client holder that rebuilds its [`HttpClient`] whenever
/// [`evict_idle_http_pools`] advances the generation. Pre-seeded clients stay pinned.
pub(crate) struct SwappableHttpPool {
    builder: fn() -> BistreResult<HttpClient>,
    pinned: bool,
    slot: Mutex<Option<(u64, HttpClient)>>,
    #[cfg(test)]
    fail_get: std::sync::atomic::AtomicBool,
}

impl fmt::Debug for SwappableHttpPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SwappableHttpPool")
            .field("pinned", &self.pinned)
            .finish_non_exhaustive()
    }
}

impl SwappableHttpPool {
    /// Creates a lazy pool; when `preseeded` is `Some`, that client stays pinned across wakes.
    pub(crate) fn with_optional_client(
        preseeded: Option<HttpClient>,
        builder: fn() -> BistreResult<HttpClient>,
    ) -> Self {
        let pinned = preseeded.is_some();
        let initial = preseeded.map(|c| (http_pool_generation(), c));
        Self {
            builder,
            pinned,
            slot: Mutex::new(initial),
            #[cfg(test)]
            fail_get: std::sync::atomic::AtomicBool::new(false),
        }
    }

    #[cfg(test)]
    pub(crate) fn set_fail_get_for_test(&self, fail: bool) {
        self.fail_get.store(fail, Ordering::SeqCst);
    }

    /// Returns a live [`HttpClient`] for the current wake generation, rebuilding on demand.
    pub(crate) fn get(&self) -> BistreResult<HttpClient> {
        #[cfg(test)]
        if self.fail_get.load(Ordering::SeqCst) {
            return Err(err_internal("simulated_http_init_failure"));
        }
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
pub(crate) fn shared_provider_client() -> BistreResult<HttpClient> {
    SHARED_PROVIDER_POOL.get()
}

fn provider_spec(resolver: Arc<dyn DnsResolver>) -> ClientBuildSpec {
    ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: true,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(15),
        tcp_keepalive: Some(Duration::from_secs(15)),
        pool_idle_timeout: Some(Duration::from_mins(1)),
    }
}

/// Builds a fresh provider client. Streaming timeouts are enforced solely by `StreamIdleTracker`;
/// non-streaming control-plane calls apply explicit per-request timeouts.
pub(crate) fn provider_client() -> BistreResult<HttpClient> {
    build_hyper_client(provider_spec(Arc::new(SystemDnsResolver)))
        .map_err(|_| err_internal("http_client_init"))
}

/// The provider client for tests, resolving `host` to a loopback mock server so a request is
/// treated as a paid, non-local provider.
#[cfg(test)]
pub(crate) fn provider_client_resolving(host: &str, addr: SocketAddr) -> BistreResult<HttpClient> {
    let resolver = Arc::new(OverrideDnsResolver {
        host: host.to_owned(),
        addr,
    });
    build_hyper_client(provider_spec(resolver)).map_err(|_| err_internal("http_client_init"))
}

/// Validates an initial OTA feed or artifact URL before issuing a request.
/// Accepts public `https://` URLs and loopback `http://` test feeds; refuses RFC1918,
/// link-local, loopback `https://`, embedded credentials, and non-HTTP(S) schemes.
#[cfg(feature = "desktop-host")]
pub(crate) fn validate_ota_initial_url(url: &Url) -> Result<(), &'static str> {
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

/// Validates one OTA redirect hop from `origin` to `target`.
pub(crate) fn validate_ota_redirect(
    origin: &Url,
    target: &Url,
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

/// Builds the hardened OTA client: credential-free, no proxy, public-only DNS resolver,
/// and strict redirect validation rejecting downgrades, loopback, and RFC1918 targets.
#[cfg(feature = "desktop-host")]
pub(crate) fn ota_client() -> BistreResult<HttpClient> {
    build_hyper_client(ClientBuildSpec {
        resolver: Arc::new(crate::ssrf::PublicOnlyDnsResolver::ota()),
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::Ota,
            use_env_proxy: false,
            read_timeout: Some(Duration::from_mins(1)),
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(15),
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
    .map_err(|_| err_internal("ota_client_init"))
}

/// Builds a loopback-only client: no proxy, redirects refused, `timeout` per request.
pub(crate) fn loopback_client(connect: Duration, timeout: Duration) -> BistreResult<HttpClient> {
    build_hyper_client(ClientBuildSpec {
        resolver: Arc::new(SystemDnsResolver),
        policy: ClientPolicy {
            user_agent: None,
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: None,
            total_timeout: Some(timeout),
        },
        connect_timeout: connect,
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
    .map_err(|_| err_internal("loopback_client_init"))
}

/// Builds the public-web client: 30 s per read and 60 s per request.
pub(crate) fn public_web_client(resolver: Arc<dyn DnsResolver>) -> Result<HttpClient, HttpError> {
    build_hyper_client(ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: Some(Duration::from_secs(30)),
            total_timeout: Some(Duration::from_mins(1)),
        },
        connect_timeout: Duration::from_secs(10),
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}

/// Builds the public-web client for streams that may stay silent: no read timeout, so each
/// request sets its own total timeout.
pub(crate) fn public_stream_client(
    resolver: Arc<dyn DnsResolver>,
) -> Result<HttpClient, HttpError> {
    build_hyper_client(ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(10),
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}

/// Reads the post-decompression body of `resp` up to `min(max_bytes, MAX_CAPPED_BODY_BYTES)`:
/// returns `broken` on I/O error and `too_large` as soon as the decompressed stream exceeds cap.
pub(crate) async fn read_body_capped(
    mut resp: HttpResponse,
    max_bytes: usize,
    broken: BistreError,
    too_large: BistreError,
) -> BistreResult<Vec<u8>> {
    let cap = max_bytes.min(MAX_CAPPED_BODY_BYTES);
    let encoded = resp.headers().contains_key(CONTENT_ENCODING);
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
    use crate::tool_spill::err_provider;
    use bistre_protocol::DiagnosticKey;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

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
        let origin = Url::parse("https://github.com/baros4294/bistre/releases/latest")?;
        let public_ok = Url::parse("https://objects.githubusercontent.com/pkg.AppImage")?;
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
            let url = Url::parse(blocked)?;
            assert!(
                validate_ota_redirect(&origin, &url, 1).is_err(),
                "{blocked} must be refused"
            );
        }
        let http_public_origin = Url::parse("http://example.com/releases/latest")?;
        assert!(
            validate_ota_redirect(&http_public_origin, &public_ok, 1).is_err(),
            "non-loopback http origin must be refused"
        );
        let http_loopback_origin = Url::parse("http://127.0.0.1:8080/feed")?;
        assert!(validate_ota_redirect(&http_loopback_origin, &public_ok, 1).is_ok());
        let https_loopback = Url::parse("https://127.0.0.1/pkg")?;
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
        let broken = err_provider("broken");
        let too_large = err_provider("too_large");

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
            let parsed = Url::parse(raw)?;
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
            let name: DnsName = host.parse()?;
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
