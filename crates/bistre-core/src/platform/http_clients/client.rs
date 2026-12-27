//! OS-native HTTP/1.1 client, request builder, redirect loop, and transport dispatch.

use std::fmt;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http::header::{
    ACCEPT_ENCODING, CONTENT_ENCODING, HeaderMap, HeaderName, HeaderValue, LOCATION, RANGE,
    USER_AGENT as HEADER_USER_AGENT,
};
use http::{Method, StatusCode};
use tokio::sync::mpsc;
#[cfg(target_os = "linux")]
use tokio::sync::oneshot;

use crate::platform::http_proxy::{ProxyTarget, resolve_env_proxy};
use crate::url_parse::{Url, UrlParseError};

use super::dns::DnsResolver;
use super::ota::validate_ota_redirect;
#[cfg(any(target_os = "linux", target_os = "android"))]
use super::response::CancelHook;
use super::response::{HttpResponse, UnpauseHook};
#[cfg(target_os = "android")]
use super::transport_android::PlatformTransport;
#[cfg(target_os = "linux")]
use super::transport_linux::PlatformTransport;
#[cfg(windows)]
use super::transport_windows::PlatformTransport;

/// Transport error returned by [`HttpClient`] and [`HttpResponse`].
#[derive(Debug)]
pub struct HttpError {
    message: String,
    timeout: bool,
}

impl HttpError {
    pub(super) fn msg(reason: impl Into<String>) -> Self {
        Self {
            message: reason.into(),
            timeout: false,
        }
    }

    pub(super) fn timeout(reason: impl Into<String>) -> Self {
        Self {
            message: reason.into(),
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
pub(super) enum RedirectPolicy {
    None,
    Ota,
}

#[derive(Debug, Clone)]
pub(super) struct ClientPolicy {
    pub(super) user_agent: Option<&'static str>,
    pub(super) redirect_policy: RedirectPolicy,
    pub(super) use_env_proxy: bool,
    #[cfg(windows)]
    pub(super) require_public_ip: bool,
    pub(super) read_timeout: Option<Duration>,
    pub(super) total_timeout: Option<Duration>,
}

#[derive(Debug, Clone)]
pub(super) struct TransportConfig {
    pub(super) connect_timeout: Duration,
    #[cfg(target_os = "linux")]
    pub(super) tcp_keepalive: Option<Duration>,
    #[cfg(target_os = "linux")]
    pub(super) pool_idle_timeout: Option<Duration>,
}

pub(super) struct TransportRequest {
    pub(super) method: Method,
    pub(super) url: Url,
    pub(super) headers: HeaderMap,
    pub(super) body: Bytes,
    pub(super) proxy: Option<ProxyTarget>,
    pub(super) resolved_addrs: Option<Vec<SocketAddr>>,
    #[cfg(windows)]
    pub(super) require_public_ip: bool,
    #[cfg(not(target_os = "linux"))]
    pub(super) read_timeout: Option<Duration>,
}

pub(super) struct TransportResponse {
    pub(super) status: StatusCode,
    pub(super) headers: HeaderMap,
    pub(super) body: mpsc::Receiver<Result<Bytes, HttpError>>,
    #[cfg(target_os = "linux")]
    pub(super) terminal_err: Option<oneshot::Receiver<HttpError>>,
    pub(super) unpause: Option<UnpauseHook>,
    #[cfg(any(target_os = "linux", target_os = "android"))]
    pub(super) cancel: Option<CancelHook>,
}

/// Thin internal HTTP/1.1 client backed by OS-native transports (`WinHTTP`, Android JNI, libcurl).
#[derive(Clone)]
pub struct HttpClient {
    transport: PlatformTransport,
    resolver: Option<Arc<dyn DnsResolver>>,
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

/// Converts an `http`/`https` URL into a credential-free, fragment-free `http::Uri`.
fn url_to_uri(url: &Url) -> Result<http::Uri, &'static str> {
    if !matches!(url.scheme(), "http" | "https") {
        return Err("unsupported_uri_scheme");
    }
    let host = url.host_str().ok_or("missing_host")?;
    let authority = match url.port() {
        Some(p) => format!("{host}:{p}"),
        None => host.to_owned(),
    };
    let path = if url.path().is_empty() {
        "/"
    } else {
        url.path()
    };
    let path_and_query = match url.query() {
        Some(q) => format!("{path}?{q}"),
        None => path.to_owned(),
    };
    http::Uri::builder()
        .scheme(url.scheme())
        .authority(authority.as_str())
        .path_and_query(path_and_query.as_str())
        .build()
        .map_err(|_| "invalid_http_uri")
}

async fn send_once(
    client: &HttpClient,
    method: &Method,
    url: &Url,
    headers: &HeaderMap,
    body: Bytes,
) -> Result<HttpResponse, HttpError> {
    let uri = url_to_uri(url).map_err(HttpError::msg)?;
    let mut out_headers = headers.clone();
    if let Some(ua) = client.policy.user_agent
        && !out_headers.contains_key(HEADER_USER_AGENT)
    {
        out_headers.insert(HEADER_USER_AGENT, HeaderValue::from_static(ua));
    }
    if !out_headers.contains_key(ACCEPT_ENCODING) && !out_headers.contains_key(RANGE) {
        out_headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("gzip"));
    }
    let proxy = if client.policy.use_env_proxy {
        resolve_env_proxy(&uri)
    } else {
        None
    };
    let resolved_addrs =
        super::dns::resolve_pinned_addrs(client.resolver.as_ref(), url, proxy.is_some()).await?;
    let req = TransportRequest {
        method: method.clone(),
        url: url.clone(),
        headers: out_headers,
        body,
        proxy,
        resolved_addrs,
        #[cfg(windows)]
        require_public_ip: client.policy.require_public_ip,
        #[cfg(not(target_os = "linux"))]
        read_timeout: client.policy.read_timeout,
    };
    let send_fut = client.transport.send(req);
    let raw_resp = match client.policy.read_timeout {
        Some(limit) => tokio::time::timeout(limit, send_fut)
            .await
            .map_err(|_| HttpError::timeout("read_timeout"))??,
        None => send_fut.await?,
    };
    let is_gzip = raw_resp
        .headers
        .get_all(CONTENT_ENCODING)
        .iter()
        .any(|v| match v.to_str() {
            Ok(s) => s
                .split(',')
                .any(|tok| tok.trim().eq_ignore_ascii_case("gzip")),
            Err(_) => false,
        });
    #[cfg(target_os = "linux")]
    let terminal_err = raw_resp.terminal_err;
    #[cfg(not(target_os = "linux"))]
    let terminal_err = None;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let cancel = raw_resp.cancel;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let cancel = None;
    Ok(HttpResponse::new(
        raw_resp.status,
        raw_resp.headers,
        raw_resp.body,
        raw_resp.unpause,
        client.policy.read_timeout,
        is_gzip,
    )
    .with_terminal_err(terminal_err)
    .with_cancel(cancel))
}

pub(super) struct ClientBuildSpec {
    pub(super) resolver: Option<Arc<dyn DnsResolver>>,
    pub(super) policy: ClientPolicy,
    pub(super) connect_timeout: Duration,
    #[cfg(target_os = "linux")]
    pub(super) tcp_keepalive: Option<Duration>,
    #[cfg(target_os = "linux")]
    pub(super) pool_idle_timeout: Option<Duration>,
}

pub(super) fn build_http_client(spec: ClientBuildSpec) -> Result<HttpClient, HttpError> {
    let transport = PlatformTransport::new(TransportConfig {
        connect_timeout: spec.connect_timeout,
        #[cfg(target_os = "linux")]
        tcp_keepalive: spec.tcp_keepalive,
        #[cfg(target_os = "linux")]
        pool_idle_timeout: spec.pool_idle_timeout,
    })?;
    Ok(HttpClient {
        transport,
        resolver: spec.resolver,
        policy: spec.policy,
    })
}
