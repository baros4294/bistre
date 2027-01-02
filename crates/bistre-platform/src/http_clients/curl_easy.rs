//! Per-request `libcurl` easy handle configuration, header/body callbacks, and `CURLOPT_RESOLVE`.

use std::ffi::{CString, c_long};
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bytes::Bytes;
use tokio::sync::{Notify, mpsc, oneshot};

use crate::http_types::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::curl_ffi::{
    CURL_HTTP_VERSION_1_1, CURL_HTTP_VERSION_2TLS, CURL_WRITEFUNC_PAUSE, CURLOPT_CONNECTTIMEOUT_MS,
    CURLOPT_CUSTOMREQUEST, CURLOPT_FOLLOWLOCATION, CURLOPT_HTTP_VERSION, CURLOPT_HTTPHEADER,
    CURLOPT_MAXAGE_CONN, CURLOPT_NOBODY, CURLOPT_NOSIGNAL, CURLOPT_PIPEWAIT, CURLOPT_POSTFIELDSIZE,
    CURLOPT_PROXY, CURLOPT_PROXYUSERPWD, CURLOPT_RESOLVE, CURLOPT_SSL_VERIFYHOST,
    CURLOPT_SSL_VERIFYPEER, CURLOPT_SUPPRESS_CONNECT_HEADERS, CURLOPT_TCP_KEEPALIVE,
    CURLOPT_TCP_KEEPIDLE, CURLOPT_TCP_KEEPINTVL, CURLOPT_TCP_NODELAY, CURLOPT_URL, CurlLib,
    CurlTransferSink, MAX_RESPONSE_HEADER_BYTES, MAX_RESPONSE_HEADERS, OwnedSlist, SafeEasy,
    preferred_curl_http_version,
};
use super::transport_linux::{DriverCmd, send_cancel};

const BODY_CHANNEL_CAP: usize = 32;

pub(super) struct TransferCtx {
    pub(super) id: usize,
    pub(super) status: Option<StatusCode>,
    pub(super) headers: HeaderMap,
    pub(super) header_bytes: usize,
    pub(super) resp_tx: Option<oneshot::Sender<Result<TransportResponse, HttpError>>>,
    pub(super) body_tx: mpsc::Sender<Result<Bytes, HttpError>>,
    pub(super) body_rx: Option<mpsc::Receiver<Result<Bytes, HttpError>>>,
    pub(super) terminal_err_tx: Option<oneshot::Sender<HttpError>>,
    pub(super) terminal_err_rx: Option<oneshot::Receiver<HttpError>>,
    pub(super) cancel_tx: mpsc::WeakSender<DriverCmd>,
    pub(super) unpause_notify: Arc<Notify>,
    pub(super) paused: Arc<AtomicBool>,
}

impl CurlTransferSink for TransferCtx {
    fn on_header(&mut self, line: &[u8]) -> bool {
        process_header_line(self, line)
    }

    fn on_write(&mut self, chunk: &[u8]) -> usize {
        match self.body_tx.try_send(Ok(Bytes::copy_from_slice(chunk))) {
            Ok(()) => chunk.len(),
            Err(mpsc::error::TrySendError::Full(item)) => {
                self.paused.store(true, Ordering::SeqCst);
                match self.body_tx.try_send(item) {
                    Ok(()) => {
                        self.paused.store(false, Ordering::SeqCst);
                        chunk.len()
                    }
                    Err(mpsc::error::TrySendError::Full(_)) => CURL_WRITEFUNC_PAUSE,
                    Err(mpsc::error::TrySendError::Closed(_)) => {
                        self.paused.store(false, Ordering::SeqCst);
                        0
                    }
                }
            }
            Err(mpsc::error::TrySendError::Closed(_)) => 0,
        }
    }
}

pub(super) struct ActiveTransfer {
    // Field order guarantees `SafeEasy` drops (calling `curl_easy_cleanup`) before `ctx`, slists, and body.
    pub(super) easy: SafeEasy,
    pub(super) ctx: Box<TransferCtx>,
    _headers_slist: Option<OwnedSlist>,
    _resolve_slist: Option<OwnedSlist>,
    _body: Bytes,
}

fn process_header_line(ctx: &mut TransferCtx, raw: &[u8]) -> bool {
    ctx.header_bytes = ctx.header_bytes.saturating_add(raw.len());
    if ctx.header_bytes > MAX_RESPONSE_HEADER_BYTES {
        tracing::warn!(
            id = ctx.id,
            bytes = ctx.header_bytes,
            "response headers exceeded byte budget"
        );
        return false;
    }
    let line = std::str::from_utf8(raw)
        .unwrap_or("")
        .trim_end_matches(['\r', '\n']);
    if line.is_empty() {
        if let Some(status) = ctx.status {
            if status.is_informational() {
                ctx.status = None;
                ctx.headers.clear();
                ctx.header_bytes = 0;
                return true;
            }
            if let (Some(tx), Some(body_rx)) = (ctx.resp_tx.take(), ctx.body_rx.take()) {
                let id = ctx.id;
                let paused = Arc::clone(&ctx.paused);
                let unpause_notify = Arc::clone(&ctx.unpause_notify);
                let unpause = Box::new(move || {
                    if paused.load(Ordering::SeqCst) {
                        unpause_notify.notify_one();
                    }
                });
                let cancel_tx = ctx.cancel_tx.clone();
                let cancel = Box::new(move || {
                    send_cancel(&cancel_tx, id);
                });
                let resp = TransportResponse {
                    status,
                    headers: std::mem::take(&mut ctx.headers),
                    body: body_rx,
                    terminal_err: ctx.terminal_err_rx.take(),
                    unpause: Some(unpause),
                    cancel: Some(cancel),
                };
                if tx.send(Ok(resp)).is_err() {
                    tracing::trace!(id, "http response receiver dropped before headers");
                }
            }
        }
        return true;
    }
    if line.starts_with("HTTP/") {
        if let Some(code_str) = line.split_ascii_whitespace().nth(1)
            && let Ok(code) = code_str.parse::<u16>()
            && let Ok(status) = StatusCode::from_u16(code)
        {
            ctx.status = Some(status);
            ctx.headers.clear();
            ctx.header_bytes = raw.len();
        }
        return true;
    }
    if ctx.headers.len() >= MAX_RESPONSE_HEADERS {
        tracing::warn!(
            id = ctx.id,
            count = ctx.headers.len(),
            "response header count exceeded budget"
        );
        return false;
    }
    if let Some((k, v)) = line.split_once(':')
        && let Ok(name) = HeaderName::from_bytes(k.trim().as_bytes())
        && let Ok(val) = HeaderValue::from_str(v.trim())
    {
        ctx.headers.append(name, val);
    }
    true
}

fn format_resolve_entry(host: &str, port: u16, addrs: &[SocketAddr]) -> String {
    let ips: Vec<String> = addrs
        .iter()
        .map(|a| match a.ip() {
            std::net::IpAddr::V4(v4) => v4.to_string(),
            std::net::IpAddr::V6(v6) => format!("[{v6}]"),
        })
        .collect();
    format!("{host}:{port}:{}", ips.join(","))
}

pub(super) fn build_easy_handle(
    lib: &'static CurlLib,
    cfg: &TransportConfig,
    id: usize,
    req: TransportRequest,
    cancel_tx: mpsc::WeakSender<DriverCmd>,
    unpause_notify: Arc<Notify>,
) -> Result<ActiveTransfer, HttpError> {
    let easy = SafeEasy::new(lib).ok_or_else(|| HttpError::msg("curl_easy_init_failed"))?;
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    let (terminal_err_tx, terminal_err_rx) = oneshot::channel();
    let mut ctx = Box::new(TransferCtx {
        id,
        status: None,
        headers: HeaderMap::new(),
        header_bytes: 0,
        resp_tx: None,
        body_tx,
        body_rx: Some(body_rx),
        terminal_err_tx: Some(terminal_err_tx),
        terminal_err_rx: Some(terminal_err_rx),
        cancel_tx,
        unpause_notify,
        paused: Arc::new(AtomicBool::new(false)),
    });
    let (headers_slist, resolve_slist) = configure_easy(lib, &easy, cfg, &req, &mut ctx)?;
    Ok(ActiveTransfer {
        easy,
        ctx,
        _headers_slist: headers_slist,
        _resolve_slist: resolve_slist,
        _body: req.body,
    })
}

fn configure_easy(
    lib: &'static CurlLib,
    easy: &SafeEasy,
    cfg: &TransportConfig,
    req: &TransportRequest,
    ctx: &mut TransferCtx,
) -> Result<(Option<OwnedSlist>, Option<OwnedSlist>), HttpError> {
    let url_c = CString::new(req.url.as_str()).map_err(|_| HttpError::msg("invalid_url_nul"))?;
    let method_c =
        CString::new(req.method.as_str()).map_err(|_| HttpError::msg("invalid_method_nul"))?;
    let mut headers_slist = OwnedSlist::new(lib);
    headers_slist.append("Expect:").map_err(HttpError::msg)?;
    for (name, val) in &req.headers {
        let v = val
            .to_str()
            .map_err(|_| HttpError::msg("invalid_header_val"))?;
        headers_slist
            .append(&format!("{name}: {v}"))
            .map_err(HttpError::msg)?;
    }
    let resolve_slist = build_resolve_slist(lib, req)?;
    let proxy_c = match &req.proxy {
        Some(p) => CString::new(p.curl_url()).map_err(|_| HttpError::msg("invalid_proxy_nul"))?,
        None => CString::new("").map_err(|_| HttpError::msg("invalid_proxy_nul"))?,
    };
    let proxy_auth_c = match req.proxy.as_ref().and_then(|p| p.userpwd.as_deref()) {
        Some(u) => Some(CString::new(u).map_err(|_| HttpError::msg("invalid_proxy_auth_nul"))?),
        None => None,
    };
    easy.setopt_cstr(CURLOPT_URL, &url_c)
        .map_err(HttpError::msg)?;
    easy.setopt_cstr(CURLOPT_CUSTOMREQUEST, &method_c)
        .map_err(HttpError::msg)?;
    if req.method == Method::HEAD {
        easy.setopt_long(CURLOPT_NOBODY, 1)
            .map_err(HttpError::msg)?;
    }
    if !req.body.is_empty() {
        easy.setopt_postfields(&req.body).map_err(HttpError::msg)?;
    } else if matches!(req.method, Method::POST | Method::PUT | Method::PATCH) {
        easy.setopt_long(CURLOPT_POSTFIELDSIZE, 0)
            .map_err(HttpError::msg)?;
    }
    easy.setopt_slist(CURLOPT_HTTPHEADER, &headers_slist)
        .map_err(HttpError::msg)?;
    easy.setopt_cstr(CURLOPT_PROXY, &proxy_c)
        .map_err(HttpError::msg)?;
    if let Some(auth) = &proxy_auth_c {
        easy.setopt_cstr(CURLOPT_PROXYUSERPWD, auth)
            .map_err(HttpError::msg)?;
    }
    if let Some(slist) = &resolve_slist {
        easy.setopt_slist(CURLOPT_RESOLVE, slist)
            .map_err(HttpError::msg)?;
    }
    let is_https = req.url.scheme().eq_ignore_ascii_case("https");
    apply_easy_policy_opts(easy, cfg, ctx, is_https)?;
    Ok((Some(headers_slist), resolve_slist))
}

fn build_resolve_slist(
    lib: &'static CurlLib,
    req: &TransportRequest,
) -> Result<Option<OwnedSlist>, HttpError> {
    let Some(addrs) = &req.resolved_addrs else {
        return Ok(None);
    };
    if addrs.is_empty() {
        return Ok(None);
    }
    let Some(host) = req.url.host_str() else {
        return Ok(None);
    };
    let port = req.url.port_or_known_default().unwrap_or(80);
    let mut slist = OwnedSlist::new(lib);
    slist
        .append(&format!("-{host}:{port}"))
        .map_err(HttpError::msg)?;
    slist
        .append(&format_resolve_entry(host, port, addrs))
        .map_err(HttpError::msg)?;
    Ok(Some(slist))
}

fn apply_easy_policy_opts(
    easy: &SafeEasy,
    cfg: &TransportConfig,
    ctx: &mut TransferCtx,
    is_https: bool,
) -> Result<(), HttpError> {
    easy.setopt_long(CURLOPT_FOLLOWLOCATION, 0)
        .map_err(HttpError::msg)?;
    let preferred_ver = preferred_curl_http_version(is_https);
    if let Err(err) = easy.setopt_long(CURLOPT_HTTP_VERSION, preferred_ver) {
        if preferred_ver == CURL_HTTP_VERSION_2TLS {
            tracing::debug!(
                %err,
                "libcurl HTTP/2 over TLS unavailable; falling back to HTTP/1.1"
            );
            easy.setopt_long(CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1)
                .map_err(HttpError::msg)?;
        } else {
            return Err(HttpError::msg(err));
        }
    }
    if is_https && let Err(err) = easy.setopt_long(CURLOPT_PIPEWAIT, 1) {
        tracing::debug!(%err, "libcurl CURLOPT_PIPEWAIT unavailable");
    }
    easy.setopt_long(CURLOPT_NOSIGNAL, 1)
        .map_err(HttpError::msg)?;
    easy.setopt_long(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1)
        .map_err(HttpError::msg)?;
    easy.setopt_long(CURLOPT_TCP_NODELAY, 1)
        .map_err(HttpError::msg)?;
    easy.setopt_long(CURLOPT_SSL_VERIFYPEER, 1)
        .map_err(HttpError::msg)?;
    easy.setopt_long(CURLOPT_SSL_VERIFYHOST, 2)
        .map_err(HttpError::msg)?;
    let connect_ms = c_long::try_from(cfg.connect_timeout.as_millis()).unwrap_or(15_000);
    easy.setopt_long(CURLOPT_CONNECTTIMEOUT_MS, connect_ms)
        .map_err(HttpError::msg)?;
    if let Some(ka) = cfg.tcp_keepalive {
        let secs = c_long::try_from(ka.as_secs().max(1)).unwrap_or(15);
        easy.setopt_long(CURLOPT_TCP_KEEPALIVE, 1)
            .map_err(HttpError::msg)?;
        easy.setopt_long(CURLOPT_TCP_KEEPIDLE, secs)
            .map_err(HttpError::msg)?;
        easy.setopt_long(CURLOPT_TCP_KEEPINTVL, secs)
            .map_err(HttpError::msg)?;
    }
    if let Some(idle) = cfg.pool_idle_timeout {
        let secs = c_long::try_from(idle.as_secs().max(1)).unwrap_or(60);
        easy.setopt_long(CURLOPT_MAXAGE_CONN, secs)
            .map_err(HttpError::msg)?;
    }
    easy.set_transfer_sink(ctx).map_err(HttpError::msg)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

    use tokio::sync::{Notify, mpsc, oneshot};

    use super::{
        MAX_RESPONSE_HEADER_BYTES, MAX_RESPONSE_HEADERS, TransferCtx, process_header_line,
    };
    use crate::http_types::HeaderMap;

    fn test_ctx() -> TransferCtx {
        let (body_tx, body_rx) = mpsc::channel(4);
        let (terminal_err_tx, terminal_err_rx) = oneshot::channel();
        let (cmd_tx, _cmd_rx) = mpsc::channel(1);
        TransferCtx {
            id: 1,
            status: None,
            headers: HeaderMap::new(),
            header_bytes: 0,
            resp_tx: None,
            body_tx,
            body_rx: Some(body_rx),
            terminal_err_tx: Some(terminal_err_tx),
            terminal_err_rx: Some(terminal_err_rx),
            cancel_tx: cmd_tx.downgrade(),
            unpause_notify: Arc::new(Notify::new()),
            paused: Arc::new(AtomicBool::new(false)),
        }
    }

    #[test]
    fn proc_hdr_line_keeps_byte_cnt() {
        let mut ctx = test_ctx();
        assert!(process_header_line(&mut ctx, b"HTTP/1.1 200 OK\r\n"));
        for i in 0..MAX_RESPONSE_HEADERS {
            let line = format!("X-Test-{i}: ok\r\n");
            assert!(process_header_line(&mut ctx, line.as_bytes()));
        }
        assert!(!process_header_line(&mut ctx, b"X-Overflow: 1\r\n"));

        let mut ctx_bytes = test_ctx();
        assert!(process_header_line(&mut ctx_bytes, b"HTTP/1.1 200 OK\r\n"));
        let huge = format!("X-Big: {}\r\n", "a".repeat(MAX_RESPONSE_HEADER_BYTES + 1));
        assert!(!process_header_line(&mut ctx_bytes, huge.as_bytes()));
    }
}
