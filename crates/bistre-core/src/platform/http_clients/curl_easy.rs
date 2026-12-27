//! Per-request `libcurl` easy handle configuration, header/body callbacks, and `CURLOPT_RESOLVE`.

use std::ffi::{CString, c_char, c_long, c_void};
use std::net::SocketAddr;

use bytes::Bytes;
use http::StatusCode;
use http::header::{HeaderMap, HeaderName, HeaderValue};
use tokio::sync::{mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::curl_ffi::{
    CURL_HTTP_VERSION_1_1, CURL_WRITEFUNC_PAUSE, CURLOPT_CONNECTTIMEOUT_MS, CURLOPT_CUSTOMREQUEST,
    CURLOPT_FOLLOWLOCATION, CURLOPT_HEADERDATA, CURLOPT_HEADERFUNCTION, CURLOPT_HTTP_VERSION,
    CURLOPT_HTTPHEADER, CURLOPT_MAXAGE_CONN, CURLOPT_NOBODY, CURLOPT_NOSIGNAL, CURLOPT_POSTFIELDS,
    CURLOPT_POSTFIELDSIZE_LARGE, CURLOPT_PROXY, CURLOPT_PROXYUSERPWD, CURLOPT_RESOLVE,
    CURLOPT_SSL_VERIFYHOST, CURLOPT_SSL_VERIFYPEER, CURLOPT_TCP_KEEPALIVE, CURLOPT_TCP_KEEPIDLE,
    CURLOPT_TCP_KEEPINTVL, CURLOPT_TCP_NODELAY, CURLOPT_URL, CURLOPT_WRITEDATA,
    CURLOPT_WRITEFUNCTION, CurlEasy, CurlLib, OwnedSlist,
};
use super::transport_linux::DriverCmd;

const BODY_CHANNEL_CAP: usize = 32;

pub(super) struct SendEasy(pub(super) *mut CurlEasy);

#[expect(
    unsafe_code,
    reason = "CURL easy handle is owned exclusively by the single run_multi_driver task."
)]
// SAFETY: `SendEasy` owns the `CURL*` handle exclusively and transfers it only on the single multi driver task.
unsafe impl Send for SendEasy {}

pub(super) struct TransferCtx {
    pub(super) id: usize,
    pub(super) status: Option<StatusCode>,
    pub(super) headers: HeaderMap,
    pub(super) resp_tx: Option<oneshot::Sender<Result<TransportResponse, HttpError>>>,
    pub(super) body_tx: mpsc::Sender<Result<Bytes, HttpError>>,
    pub(super) body_rx: Option<mpsc::Receiver<Result<Bytes, HttpError>>>,
    pub(super) unpause_tx: mpsc::WeakSender<DriverCmd>,
    pub(super) paused: bool,
}

pub(super) struct ActiveTransfer {
    pub(super) easy: SendEasy,
    pub(super) ctx: Box<TransferCtx>,
    _headers_slist: Option<OwnedSlist>,
    _resolve_slist: Option<OwnedSlist>,
    _body: Bytes,
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes CURLOPT_HEADERFUNCTION with a valid byte slice of size * nmemb."
)]
unsafe extern "C" fn header_callback(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let total = size.saturating_mul(nmemb);
        // SAFETY: `ptr` points to `total` valid bytes from libcurl.
        let bytes = unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), total) };
        // SAFETY: `userp` points to the pinned `TransferCtx` registered via `CURLOPT_HEADERDATA`.
        let ctx = unsafe { &mut *userp.cast::<TransferCtx>() };
        process_header_line(ctx, bytes);
        total
    }))
    .unwrap_or(0)
}

fn process_header_line(ctx: &mut TransferCtx, raw: &[u8]) {
    let line = std::str::from_utf8(raw)
        .unwrap_or("")
        .trim_end_matches(['\r', '\n']);
    if line.is_empty() {
        if let Some(status) = ctx.status {
            if status.is_informational() {
                ctx.status = None;
                ctx.headers.clear();
                return;
            }
            if let (Some(tx), Some(body_rx)) = (ctx.resp_tx.take(), ctx.body_rx.take()) {
                let id = ctx.id;
                let unpause_tx = ctx.unpause_tx.clone();
                let unpause = Box::new(move || {
                    if let Some(tx) = unpause_tx.upgrade()
                        && tx.try_send(DriverCmd::Unpause(id)).is_err()
                    {
                        tracing::trace!(id, "curl unpause channel busy or closed");
                    }
                });
                let resp = TransportResponse {
                    status,
                    headers: std::mem::take(&mut ctx.headers),
                    body: body_rx,
                    unpause: Some(unpause),
                };
                if tx.send(Ok(resp)).is_err() {
                    tracing::trace!(id, "http response receiver dropped before headers");
                }
            }
        }
        return;
    }
    if line.starts_with("HTTP/") {
        if let Some(code_str) = line.split_ascii_whitespace().nth(1)
            && let Ok(code) = code_str.parse::<u16>()
            && let Ok(status) = StatusCode::from_u16(code)
        {
            ctx.status = Some(status);
            ctx.headers.clear();
        }
        return;
    }
    if let Some((k, v)) = line.split_once(':')
        && let Ok(name) = HeaderName::from_bytes(k.trim().as_bytes())
        && let Ok(val) = HeaderValue::from_str(v.trim())
    {
        ctx.headers.append(name, val);
    }
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes CURLOPT_WRITEFUNCTION with a valid byte slice of size * nmemb."
)]
unsafe extern "C" fn write_callback(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let total = size.saturating_mul(nmemb);
        if total == 0 {
            return 0;
        }
        // SAFETY: `ptr` points to `total` valid bytes from libcurl.
        let bytes = unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), total) };
        // SAFETY: `userp` points to the pinned `TransferCtx` registered via `CURLOPT_WRITEDATA`.
        let ctx = unsafe { &mut *userp.cast::<TransferCtx>() };
        match ctx.body_tx.try_send(Ok(Bytes::copy_from_slice(bytes))) {
            Ok(()) => total,
            Err(mpsc::error::TrySendError::Full(_)) => {
                ctx.paused = true;
                CURL_WRITEFUNC_PAUSE
            }
            Err(mpsc::error::TrySendError::Closed(_)) => 0,
        }
    }))
    .unwrap_or(0)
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

#[expect(
    unsafe_code,
    reason = "Configures an owned libcurl easy handle with validated C strings and callbacks."
)]
pub(super) fn build_easy_handle(
    lib: &'static CurlLib,
    cfg: &TransportConfig,
    id: usize,
    req: TransportRequest,
    resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
    unpause_tx: mpsc::WeakSender<DriverCmd>,
) -> Result<ActiveTransfer, HttpError> {
    // SAFETY: `curl_easy_init` allocates a fresh easy handle or returns null.
    let easy = unsafe { (lib.easy_init)() };
    if easy.is_null() {
        return Err(HttpError::msg("curl_easy_init_failed"));
    }
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    let mut ctx = Box::new(TransferCtx {
        id,
        status: None,
        headers: HeaderMap::new(),
        resp_tx: Some(resp_tx),
        body_tx,
        body_rx: Some(body_rx),
        unpause_tx,
        paused: false,
    });
    let ctx_ptr: *mut c_void = (&raw mut *ctx).cast();
    match configure_easy(lib, easy, cfg, &req, ctx_ptr) {
        Ok((headers_slist, resolve_slist)) => Ok(ActiveTransfer {
            easy: SendEasy(easy),
            ctx,
            _headers_slist: headers_slist,
            _resolve_slist: resolve_slist,
            _body: req.body,
        }),
        Err(err) => {
            // SAFETY: `easy` was allocated above and not added to any multi handle.
            unsafe {
                (lib.easy_cleanup)(easy);
            }
            Err(err)
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Applies libcurl easy handle options using valid C strings, slists, and callbacks."
)]
fn configure_easy(
    lib: &'static CurlLib,
    easy: *mut CurlEasy,
    cfg: &TransportConfig,
    req: &TransportRequest,
    ctx_ptr: *mut c_void,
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
        Some(p) => CString::new(format!("http://{}:{}", p.host, p.port))
            .map_err(|_| HttpError::msg("invalid_proxy_nul"))?,
        None => CString::new("").map_err(|_| HttpError::msg("invalid_proxy_nul"))?,
    };
    let proxy_auth_c = match req.proxy.as_ref().and_then(|p| p.userpwd.as_deref()) {
        Some(u) => Some(CString::new(u).map_err(|_| HttpError::msg("invalid_proxy_auth_nul"))?),
        None => None,
    };
    // SAFETY: All pointers and callbacks remain valid for the lifetime of the easy handle.
    unsafe {
        (lib.easy_setopt_ptr)(easy, CURLOPT_URL, url_c.as_ptr().cast());
        (lib.easy_setopt_ptr)(easy, CURLOPT_CUSTOMREQUEST, method_c.as_ptr().cast());
        if req.method == http::Method::HEAD {
            (lib.easy_setopt_long)(easy, CURLOPT_NOBODY, 1);
        }
        if !req.body.is_empty() {
            (lib.easy_setopt_ptr)(easy, CURLOPT_POSTFIELDS, req.body.as_ptr().cast());
            let len = i64::try_from(req.body.len()).unwrap_or(i64::MAX);
            (lib.easy_setopt_i64)(easy, CURLOPT_POSTFIELDSIZE_LARGE, len);
        }
        (lib.easy_setopt_ptr)(easy, CURLOPT_HTTPHEADER, headers_slist.as_ptr().cast());
        (lib.easy_setopt_ptr)(easy, CURLOPT_PROXY, proxy_c.as_ptr().cast());
        if let Some(auth) = &proxy_auth_c {
            (lib.easy_setopt_ptr)(easy, CURLOPT_PROXYUSERPWD, auth.as_ptr().cast());
        }
        if let Some(slist) = &resolve_slist {
            (lib.easy_setopt_ptr)(easy, CURLOPT_RESOLVE, slist.as_ptr().cast());
        }
        apply_easy_policy_opts(lib, easy, cfg, ctx_ptr);
    }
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

#[expect(
    unsafe_code,
    reason = "Applies scalar policy options and callbacks on an initialized libcurl easy handle."
)]
unsafe fn apply_easy_policy_opts(
    lib: &'static CurlLib,
    easy: *mut CurlEasy,
    cfg: &TransportConfig,
    ctx_ptr: *mut c_void,
) {
    // SAFETY: Caller passes a valid `easy` handle and pinned `ctx_ptr`.
    unsafe {
        (lib.easy_setopt_long)(easy, CURLOPT_FOLLOWLOCATION, 0);
        (lib.easy_setopt_long)(easy, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1);
        (lib.easy_setopt_long)(easy, CURLOPT_NOSIGNAL, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_TCP_NODELAY, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_SSL_VERIFYPEER, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_SSL_VERIFYHOST, 2);
        let connect_ms = c_long::try_from(cfg.connect_timeout.as_millis()).unwrap_or(15_000);
        (lib.easy_setopt_long)(easy, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
        if let Some(ka) = cfg.tcp_keepalive {
            let secs = c_long::try_from(ka.as_secs().max(1)).unwrap_or(15);
            (lib.easy_setopt_long)(easy, CURLOPT_TCP_KEEPALIVE, 1);
            (lib.easy_setopt_long)(easy, CURLOPT_TCP_KEEPIDLE, secs);
            (lib.easy_setopt_long)(easy, CURLOPT_TCP_KEEPINTVL, secs);
        }
        if let Some(idle) = cfg.pool_idle_timeout {
            let secs = c_long::try_from(idle.as_secs().max(1)).unwrap_or(60);
            (lib.easy_setopt_long)(easy, CURLOPT_MAXAGE_CONN, secs);
        }
        (lib.easy_setopt_write_cb)(easy, CURLOPT_HEADERFUNCTION, header_callback);
        (lib.easy_setopt_ptr)(easy, CURLOPT_HEADERDATA, ctx_ptr);
        (lib.easy_setopt_write_cb)(easy, CURLOPT_WRITEFUNCTION, write_callback);
        (lib.easy_setopt_ptr)(easy, CURLOPT_WRITEDATA, ctx_ptr);
    }
}
