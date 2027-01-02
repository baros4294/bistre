//! Windows OS-native asynchronous HTTP/2 + HTTP/1.1 transport backed by `windows-sys` `WinHTTP`.

use std::net::IpAddr;
use std::sync::Arc;

use bytes::Bytes;
use tokio::sync::mpsc;

use crate::http_types::{
    CONTENT_LENGTH, HOST, HeaderMap, HeaderName, HeaderValue, Method, PROXY_AUTHORIZATION,
    StatusCode,
};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::winhttp_async::AsyncWinHttpRequest;
use super::winhttp_ffi::{
    WinHttpHandle, add_request_headers, configure_timeouts_and_no_redirects, connect, enable_http2,
    open_async_session, open_request, set_named_proxy, should_enable_winhttp_http2,
};

const BODY_CHANNEL_CAP: usize = 32;
const READ_CHUNK_SIZE: usize = 16 * 1024;

#[derive(Clone)]
pub(super) struct PlatformTransport {
    session: Arc<WinHttpHandle>,
    cfg: TransportConfig,
}

impl PlatformTransport {
    pub(super) fn new(cfg: TransportConfig) -> Result<Self, HttpError> {
        let session = Arc::new(open_async_session(super::USER_AGENT)?);
        Ok(Self { session, cfg })
    }

    pub(super) async fn send(&self, req: TransportRequest) -> Result<TransportResponse, HttpError> {
        let method = req.method;
        let async_req = prepare_async_request(Arc::clone(&self.session), &self.cfg, req)?;
        async_req.send_request().await?;
        match async_req.receive_response().await {
            Ok(()) => {
                let (status, headers) = read_status_and_headers(&async_req)?;
                let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
                if !is_bodiless_response(method, status) {
                    let expected_len = expected_body_len(&headers);
                    bistre_runtime::task_spawn::spawn_erased(stream_winhttp_body(
                        async_req,
                        body_tx,
                        expected_len,
                    ));
                }
                Ok(TransportResponse {
                    status,
                    headers,
                    body: body_rx,
                    unpause: None,
                })
            }
            Err(err) => {
                if let Ok((status, headers)) = read_status_and_headers(&async_req) {
                    let (body_tx, body_rx) = mpsc::channel(1);
                    if body_tx.try_send(Err(err)).is_err() {
                        tracing::trace!("winhttp post-header error dropped");
                    }
                    return Ok(TransportResponse {
                        status,
                        headers,
                        body: body_rx,
                        unpause: None,
                    });
                }
                Err(err)
            }
        }
    }
}

fn prepare_async_request(
    session: Arc<WinHttpHandle>,
    cfg: &TransportConfig,
    req: TransportRequest,
) -> Result<AsyncWinHttpRequest, HttpError> {
    let orig_host = req
        .url
        .host_str()
        .ok_or_else(|| HttpError::msg("missing_host"))?
        .to_owned();
    let port = req.url.port_or_known_default().unwrap_or(80);
    let is_https = req.url.scheme().eq_ignore_ascii_case("https");
    let pinned_ip = if is_https {
        None
    } else {
        req.resolved_addrs
            .as_ref()
            .and_then(|v| v.first())
            .map(|a| a.ip().to_string())
    };
    let connect_host = pinned_ip
        .clone()
        .unwrap_or_else(|| orig_host.trim_matches(['[', ']']).to_owned());
    let conn = connect(&session, &connect_host, port)?;
    let path_q = match req.url.query() {
        Some(q) => format!("{}?{q}", req.url.path()),
        None => req.url.path().to_owned(),
    };
    let request = open_request(&conn, req.method.as_str(), &path_q, is_https)?;
    configure_winhttp_request(
        &request,
        cfg,
        &req,
        &orig_host,
        connect_host != orig_host,
        is_https,
    )?;
    // Enforce CONNECTED_TO_SERVER public-IP check only when WinHTTP performs its own DNS lookup
    // (HTTPS or unpinned requests); plain HTTP with a pinned DnsResolver already validated the IP.
    let require_public_ip =
        req.require_public_ip && pinned_ip.is_none() && !is_loopback_literal(&orig_host);
    AsyncWinHttpRequest::attach(session, conn, request, req.body, require_public_ip)
}

fn read_status_and_headers(
    request: &AsyncWinHttpRequest,
) -> Result<(StatusCode, HeaderMap), HttpError> {
    let code = request.query_status_code()?;
    let status = StatusCode::from_u16(code).map_err(|_| HttpError::msg("invalid_status_code"))?;
    let headers = parse_winhttp_headers(&request.query_raw_headers()?);
    Ok((status, headers))
}

fn is_bodiless_response(method: Method, status: StatusCode) -> bool {
    method == Method::HEAD
        || status == StatusCode::NO_CONTENT
        || status == StatusCode::NOT_MODIFIED
        || status.is_informational()
}

fn expected_body_len(headers: &HeaderMap) -> Option<u64> {
    let val = headers.get(CONTENT_LENGTH)?;
    match val.to_str() {
        Ok(s) => match s.trim().parse::<u64>() {
            Ok(n) => Some(n),
            Err(_) => None,
        },
        Err(_) => None,
    }
}

fn is_loopback_literal(host: &str) -> bool {
    host.trim_matches(['[', ']'])
        .parse::<IpAddr>()
        .is_ok_and(|ip| ip.is_loopback())
}

fn configure_winhttp_request(
    request: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
    orig_host: &str,
    override_host_header: bool,
    is_https: bool,
) -> Result<(), HttpError> {
    let connect_ms = i32::try_from(cfg.connect_timeout.as_millis())
        .unwrap_or(15_000)
        .max(1);
    let read_ms = req
        .read_timeout
        .map_or(0, |d| i32::try_from(d.as_millis()).unwrap_or(60_000).max(1));
    configure_timeouts_and_no_redirects(request, connect_ms, read_ms);
    if should_enable_winhttp_http2(is_https, false) {
        enable_http2(request);
    }
    if let Some(proxy) = &req.proxy {
        set_named_proxy(request, &format!("{}:{}", proxy.host, proxy.port));
    }
    let mut hdr_block = String::new();
    if override_host_header && !req.headers.contains_key(HOST) {
        hdr_block.push_str("Host: ");
        hdr_block.push_str(orig_host);
        hdr_block.push_str("\r\n");
    }
    if let Some(auth) = req.proxy.as_ref().and_then(|p| p.basic_auth.as_deref())
        && !req.headers.contains_key(PROXY_AUTHORIZATION)
    {
        hdr_block.push_str("Proxy-Authorization: ");
        hdr_block.push_str(auth);
        hdr_block.push_str("\r\n");
    }
    for (name, val) in &req.headers {
        let v = val
            .to_str()
            .map_err(|_| HttpError::msg("invalid_header_val"))?;
        hdr_block.push_str(name.as_str());
        hdr_block.push_str(": ");
        hdr_block.push_str(v);
        hdr_block.push_str("\r\n");
    }
    add_request_headers(request, &hdr_block)
}

fn parse_winhttp_headers(raw: &str) -> HeaderMap {
    let mut map = HeaderMap::new();
    for line in raw.split("\r\n").skip(1) {
        if let Some((k, v)) = line.split_once(':')
            && let Ok(name) = HeaderName::from_bytes(k.trim().as_bytes())
            && let Ok(val) = HeaderValue::from_str(v.trim())
        {
            map.append(name, val);
        }
    }
    map
}

async fn stream_winhttp_body(
    request: AsyncWinHttpRequest,
    body_tx: mpsc::Sender<Result<Bytes, HttpError>>,
    expected_len: Option<u64>,
) {
    let mut bytes_read: u64 = 0;
    loop {
        let avail_res = tokio::select! {
            biased;
            () = body_tx.closed() => return,
            res = request.query_data_available() => res,
        };
        let avail = match avail_res {
            Ok(0) => {
                if expected_len.is_some_and(|exp| bytes_read < exp)
                    && body_tx
                        .send(Err(HttpError::msg("winhttp_truncated_body")))
                        .await
                        .is_err()
                {
                    tracing::trace!("winhttp truncated body error dropped");
                }
                return;
            }
            Ok(n) => usize::try_from(n)
                .unwrap_or(READ_CHUNK_SIZE)
                .min(READ_CHUNK_SIZE),
            Err(err) => {
                if body_tx.send(Err(err)).await.is_err() {
                    tracing::trace!("winhttp query error dropped after receiver closed");
                }
                return;
            }
        };
        let read_res = tokio::select! {
            biased;
            () = body_tx.closed() => return,
            res = request.read_data(avail) => res,
        };
        match read_res {
            Ok(chunk) if chunk.is_empty() => {
                if expected_len.is_some_and(|exp| bytes_read < exp)
                    && body_tx
                        .send(Err(HttpError::msg("winhttp_truncated_body")))
                        .await
                        .is_err()
                {
                    tracing::trace!("winhttp truncated body error dropped");
                }
                return;
            }
            Ok(chunk) => {
                bytes_read = bytes_read.saturating_add(u64::try_from(chunk.len()).unwrap_or(0));
                if body_tx.send(Ok(chunk)).await.is_err() {
                    return;
                }
            }
            Err(err) => {
                if body_tx.send(Err(err)).await.is_err() {
                    tracing::trace!("winhttp read error dropped after receiver closed");
                }
                return;
            }
        }
    }
}
