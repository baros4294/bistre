//! Windows OS-native HTTP/1.1 transport backed by `windows-sys` `WinHTTP`.

use std::net::IpAddr;
use std::sync::Arc;

use bytes::Bytes;
use http::StatusCode;
use http::header::{HOST, HeaderMap, HeaderName, HeaderValue, PROXY_AUTHORIZATION};
use tokio::sync::{mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::winhttp_ffi::{
    WinHttpHandle, add_request_headers, configure_timeouts_and_no_redirects, connect, open_request,
    open_session, query_raw_headers, query_status_code, read_data, send_and_receive,
    set_named_proxy,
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
        let session = Arc::new(open_session(super::USER_AGENT)?);
        Ok(Self { session, cfg })
    }

    pub(super) async fn send(&self, req: TransportRequest) -> Result<TransportResponse, HttpError> {
        let session = Arc::clone(&self.session);
        let cfg = self.cfg.clone();
        let (resp_tx, resp_rx) = oneshot::channel();
        crate::task_spawn::spawn_blocking_erased(move || {
            execute_winhttp_blocking(&session, &cfg, &req, resp_tx);
        });
        resp_rx
            .await
            .map_err(|_| HttpError::msg("winhttp_response_dropped"))?
    }
}

fn execute_winhttp_blocking(
    session: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
    resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
) {
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    match open_and_send_winhttp(session, cfg, req) {
        Ok((_conn, request, status, headers)) => {
            let resp = TransportResponse {
                status,
                headers,
                body: body_rx,
                unpause: None,
            };
            if resp_tx.send(Ok(resp)).is_err() {
                return;
            }
            stream_winhttp_body(&request, &body_tx);
        }
        Err(err) => {
            if resp_tx.send(Err(err)).is_err() {
                tracing::trace!("winhttp error dropped after receiver closed");
            }
        }
    }
}

fn open_and_send_winhttp(
    session: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
) -> Result<(WinHttpHandle, WinHttpHandle, StatusCode, HeaderMap), HttpError> {
    let orig_host = req
        .url
        .host_str()
        .ok_or_else(|| HttpError::msg("missing_host"))?;
    let port = req.url.port_or_known_default().unwrap_or(80);
    let is_https = req.url.scheme().eq_ignore_ascii_case("https");
    let connect_host =
        if !is_https && let Some(first) = req.resolved_addrs.as_ref().and_then(|v| v.first()) {
            first.ip().to_string()
        } else {
            orig_host.trim_matches(['[', ']']).to_owned()
        };
    let conn = connect(session, &connect_host, port)?;
    let path_q = match req.url.query() {
        Some(q) => format!("{}?{q}", req.url.path()),
        None => req.url.path().to_owned(),
    };
    let request = open_request(&conn, req.method.as_str(), &path_q, is_https)?;
    configure_winhttp_request(&request, cfg, req, orig_host, connect_host != orig_host)?;
    let require_public_ip = req.require_public_ip && !is_loopback_literal(orig_host);
    send_and_receive(&request, &req.body, require_public_ip)?;
    let code = query_status_code(&request)?;
    let status = StatusCode::from_u16(code).map_err(|_| HttpError::msg("invalid_status_code"))?;
    let headers = parse_winhttp_headers(&query_raw_headers(&request)?);
    Ok((conn, request, status, headers))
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
) -> Result<(), HttpError> {
    let connect_ms = i32::try_from(cfg.connect_timeout.as_millis()).unwrap_or(15_000);
    let read_ms = req
        .read_timeout
        .map_or(0, |d| i32::try_from(d.as_millis()).unwrap_or(60_000));
    configure_timeouts_and_no_redirects(request, connect_ms, read_ms);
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

fn stream_winhttp_body(request: &WinHttpHandle, body_tx: &mpsc::Sender<Result<Bytes, HttpError>>) {
    let mut buf = vec![0_u8; READ_CHUNK_SIZE];
    loop {
        match read_data(request, &mut buf) {
            Ok(0) => return,
            Ok(n) => {
                let chunk = Bytes::copy_from_slice(buf.get(..n).unwrap_or(&[]));
                if body_tx.blocking_send(Ok(chunk)).is_err() {
                    return;
                }
            }
            Err(err) => {
                if body_tx.blocking_send(Err(err)).is_err() {
                    tracing::trace!("winhttp read error dropped after receiver closed");
                }
                return;
            }
        }
    }
}
