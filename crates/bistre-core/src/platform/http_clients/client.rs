//! Core `hyper`-backed HTTP/1.1 client, request builder, redirect loop, and TLS wiring.

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http::header::{
    ACCEPT_ENCODING, CONTENT_ENCODING, HeaderMap, HeaderName, HeaderValue, LOCATION,
    PROXY_AUTHORIZATION, RANGE, USER_AGENT as HEADER_USER_AGENT,
};
use http::{Method, Request, StatusCode};
use http_body_util::Full;
use hyper_rustls::HttpsConnectorBuilder;
use hyper_util::client::legacy::Client as HyperClient;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::rt::TokioExecutor;
use rustls::ClientConfig;
use rustls_platform_verifier::Verifier;

use crate::platform::http_proxy::{AppConnector, resolve_env_proxy};
use crate::providers::ensure_tls_provider;
use crate::url_parse::{Url, UrlParseError};

use super::dns::{DnsResolver, DynDnsService};
use super::ota::validate_ota_redirect;
use super::response::HttpResponse;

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

    pub(super) fn timeout(reason: &'static str) -> Self {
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
pub(super) enum RedirectPolicy {
    None,
    Ota,
}

#[derive(Debug, Clone)]
pub(super) struct ClientPolicy {
    pub(super) user_agent: Option<&'static str>,
    pub(super) redirect_policy: RedirectPolicy,
    pub(super) use_env_proxy: bool,
    pub(super) read_timeout: Option<Duration>,
    pub(super) total_timeout: Option<Duration>,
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
    Ok(HttpResponse::new(
        parts.status,
        parts.headers,
        incoming,
        client.policy.read_timeout,
        is_gzip,
    ))
}

pub(super) struct ClientBuildSpec {
    pub(super) resolver: Arc<dyn DnsResolver>,
    pub(super) policy: ClientPolicy,
    pub(super) connect_timeout: Duration,
    pub(super) tcp_keepalive: Option<Duration>,
    pub(super) pool_idle_timeout: Option<Duration>,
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

#[expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned builder for hyper legacy HTTP clients"
)]
pub(super) fn build_hyper_client(spec: ClientBuildSpec) -> Result<HttpClient, HttpError> {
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
