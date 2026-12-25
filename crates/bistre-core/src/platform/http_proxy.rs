//! Environment-variable HTTP/HTTPS proxy resolution and CONNECT tunneling without `url` or `idna`.
//!
//! Honors `HTTPS_PROXY`/`https_proxy`, `HTTP_PROXY`/`http_proxy`, and `NO_PROXY`/`no_proxy`
//! for the provider client while keeping OTA, loopback, and public-web clients proxy-free.

use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use base64::Engine as _;
use http::Uri;
use hyper_rustls::{HttpsConnector, MaybeHttpsStream};
use hyper_util::client::legacy::connect::{Connected, Connection, HttpConnector};
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tower_service::Service;

use crate::url_parse::Url;

const MAX_CONNECT_RESPONSE_BYTES: usize = 8 * 1024;

#[derive(Debug, Clone)]
pub(crate) struct ProxyTarget {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) basic_auth: Option<String>,
}

/// Resolves the proxy for `uri` from `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` env vars.
pub(crate) fn resolve_env_proxy(uri: &Uri) -> Option<ProxyTarget> {
    let scheme = uri.scheme_str()?;
    let target_host = uri.host()?;
    let target_port = uri
        .port_u16()
        .unwrap_or(if scheme.eq_ignore_ascii_case("https") {
            443
        } else {
            80
        });
    if is_no_proxy_match(target_host, target_port) {
        return None;
    }
    let raw = if scheme.eq_ignore_ascii_case("https") {
        first_non_empty_env(&["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"])
    } else if scheme.eq_ignore_ascii_case("http") {
        first_non_empty_env(&["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"])
    } else {
        None
    }?;
    parse_proxy_url(&raw)
}

fn first_non_empty_env(names: &[&str]) -> Option<String> {
    for name in names {
        if let Ok(val) = std::env::var(name) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

pub(crate) fn parse_proxy_url(raw: &str) -> Option<ProxyTarget> {
    let candidate = if raw.contains("://") {
        raw.to_owned()
    } else {
        format!("http://{raw}")
    };
    let Ok(parsed) = Url::parse(&candidate) else {
        return None;
    };
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let host = parsed.host_str()?.trim_matches(['[', ']']).to_owned();
    let port = parsed.port_or_known_default().unwrap_or(80);
    let basic_auth = if !parsed.username().is_empty() || parsed.password().is_some() {
        let creds = format!("{}:{}", parsed.username(), parsed.password().unwrap_or(""));
        Some(format!(
            "Basic {}",
            base64::engine::general_purpose::STANDARD.encode(creds.as_bytes())
        ))
    } else {
        None
    };
    Some(ProxyTarget {
        host,
        port,
        basic_auth,
    })
}

fn is_no_proxy_match(host: &str, port: u16) -> bool {
    let Some(raw) = first_non_empty_env(&["NO_PROXY", "no_proxy"]) else {
        return false;
    };
    matches_no_proxy_list(&raw, host, port)
}

pub(crate) fn matches_no_proxy_list(no_proxy: &str, host: &str, port: u16) -> bool {
    let clean_host = host.trim_matches(['[', ']']).to_ascii_lowercase();
    for entry in no_proxy.split(',') {
        let token = entry.trim().to_ascii_lowercase();
        if token.is_empty() {
            continue;
        }
        if token == "*" {
            return true;
        }
        let (pattern_host, pattern_port) = split_no_proxy_host_port(&token);
        if let Some(p) = pattern_port
            && p != port
        {
            continue;
        }
        let pat = pattern_host.trim_start_matches('.');
        if pat.is_empty() {
            continue;
        }
        if clean_host == pat || clean_host.ends_with(&format!(".{pat}")) {
            return true;
        }
    }
    false
}

fn split_no_proxy_host_port(token: &str) -> (&str, Option<u16>) {
    if let Some(rest) = token.strip_prefix('[')
        && let Some((host, after)) = rest.split_once(']')
    {
        let port = after
            .strip_prefix(':')
            .and_then(|p| match p.parse::<u16>() {
                Ok(v) => Some(v),
                Err(_) => None,
            });
        return (host, port);
    }
    if let Some((host, p)) = token.rsplit_once(':')
        && !host.contains(':')
        && let Ok(port) = p.parse::<u16>()
    {
        return (host, Some(port));
    }
    (token, None)
}

/// Connector supporting both direct HTTPS/HTTP (via `hyper-rustls`) and env-var HTTP/CONNECT proxies.
#[derive(Clone)]
pub(crate) struct AppConnector<R> {
    https: HttpsConnector<HttpConnector<R>>,
    tls_config: Arc<rustls::ClientConfig>,
    use_env_proxy: bool,
    connect_timeout: std::time::Duration,
}

impl<R> std::fmt::Debug for AppConnector<R> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppConnector")
            .field("use_env_proxy", &self.use_env_proxy)
            .field("connect_timeout", &self.connect_timeout)
            .finish_non_exhaustive()
    }
}

impl<R> AppConnector<R> {
    pub(crate) fn new(
        https: HttpsConnector<HttpConnector<R>>,
        tls_config: Arc<rustls::ClientConfig>,
        use_env_proxy: bool,
        connect_timeout: std::time::Duration,
    ) -> Self {
        Self {
            https,
            tls_config,
            use_env_proxy,
            connect_timeout,
        }
    }
}

/// Wrapper implementing `hyper_util::client::legacy::connect::Connection` with explicit proxy metadata.
pub(crate) struct AppStream {
    inner: MaybeHttpsStream<TokioIo<TcpStream>>,
    is_proxied: bool,
}

impl std::fmt::Debug for AppStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppStream")
            .field("is_proxied", &self.is_proxied)
            .finish_non_exhaustive()
    }
}

impl Connection for AppStream {
    fn connected(&self) -> Connected {
        let base = self.inner.connected();
        if self.is_proxied {
            base.proxy(true)
        } else {
            base
        }
    }
}

impl hyper::rt::Read for AppStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: hyper::rt::ReadBufCursor<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl hyper::rt::Write for AppStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write_vectored(cx, bufs)
    }
}

type BoxError = Box<dyn std::error::Error + Send + Sync>;

impl<R> Service<Uri> for AppConnector<R>
where
    HttpsConnector<HttpConnector<R>>:
        Service<Uri, Response = MaybeHttpsStream<TokioIo<TcpStream>>, Error = BoxError> + Clone,
    <HttpsConnector<HttpConnector<R>> as Service<Uri>>::Future: Send + 'static,
    R: Send + Sync + 'static,
{
    type Response = AppStream;
    type Error = BoxError;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn poll_ready(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        self.https.poll_ready(cx)
    }

    fn call(&mut self, uri: Uri) -> Self::Future {
        if self.use_env_proxy
            && let Some(proxy) = resolve_env_proxy(&uri)
        {
            let tls_config = Arc::clone(&self.tls_config);
            let timeout = self.connect_timeout;
            return Box::pin(
                async move { connect_via_proxy(uri, proxy, tls_config, timeout).await },
            );
        }
        let fut = self.https.call(uri);
        Box::pin(async move {
            let inner = fut.await?;
            Ok(AppStream {
                inner,
                is_proxied: false,
            })
        })
    }
}

async fn connect_via_proxy(
    uri: Uri,
    proxy: ProxyTarget,
    tls_config: Arc<rustls::ClientConfig>,
    timeout: std::time::Duration,
) -> Result<AppStream, BoxError> {
    let mut tcp = tokio::time::timeout(
        timeout,
        TcpStream::connect((proxy.host.as_str(), proxy.port)),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "proxy_connect_timeout"))??;
    let is_https = uri
        .scheme_str()
        .is_some_and(|s| s.eq_ignore_ascii_case("https"));
    if !is_https {
        return Ok(AppStream {
            inner: MaybeHttpsStream::Http(TokioIo::new(tcp)),
            is_proxied: true,
        });
    }
    let target_host = uri
        .host()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "proxy_missing_target_host"))?;
    let target_port = uri.port_u16().unwrap_or(443);
    let authority = format!("{target_host}:{target_port}");
    let mut req = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
    if let Some(auth) = &proxy.basic_auth {
        req.push_str("Proxy-Authorization: ");
        req.push_str(auth);
        req.push_str("\r\n");
    }
    req.push_str("\r\n");
    tokio::time::timeout(timeout, async {
        tcp.write_all(req.as_bytes()).await?;
        read_connect_ok(&mut tcp).await
    })
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "proxy_tunnel_timeout"))??;

    let server_name = ServerName::try_from(target_host.trim_matches(['[', ']']).to_owned())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid_tls_server_name"))?;
    let tls = TlsConnector::from(tls_config)
        .connect(server_name, TokioIo::new(TokioIo::new(tcp)))
        .await?;
    Ok(AppStream {
        inner: MaybeHttpsStream::Https(TokioIo::new(tls)),
        is_proxied: false,
    })
}

async fn read_connect_ok(tcp: &mut TcpStream) -> io::Result<()> {
    let mut buf = Vec::with_capacity(256);
    let mut byte = [0_u8; 1];
    while buf.len() < MAX_CONNECT_RESPONSE_BYTES {
        let n = tcp.read(&mut byte).await?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "proxy_connect_eof",
            ));
        }
        let [b] = byte;
        buf.push(b);
        if buf.ends_with(b"\r\n\r\n") {
            let line = String::from_utf8_lossy(&buf);
            let status_ok = line
                .lines()
                .next()
                .and_then(|l| l.split_ascii_whitespace().nth(1))
                .is_some_and(|code| code.starts_with('2'));
            return if status_ok {
                Ok(())
            } else {
                Err(io::Error::new(
                    io::ErrorKind::ConnectionRefused,
                    "proxy_connect_rejected",
                ))
            };
        }
    }
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        "proxy_connect_response_too_large",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_proxy_and_proxy_url_parsing_behave_as_expected() {
        assert!(matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "localhost",
            80
        ));
        assert!(matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "api.internal.corp",
            8443
        ));
        assert!(!matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "api.internal.corp",
            443
        ));
        assert!(matches_no_proxy_list("*", "example.com", 443));

        let target = parse_proxy_url("http://user:pass@proxy.local:8080");
        assert!(target.is_some());
        if let Some(p) = target {
            assert_eq!(p.host, "proxy.local");
            assert_eq!(p.port, 8080);
            assert_eq!(p.basic_auth.as_deref(), Some("Basic dXNlcjpwYXNz"));
        }
    }
}
