//! Linux TLS byte stream backed by dynamic `libcurl.so.4` `CURLOPT_CONNECT_ONLY`.

use std::ffi::{CString, c_long};
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::BistreResult;
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use super::curl_ffi::{
    CURL_HTTP_VERSION_1_1, CURLE_AGAIN, CURLE_OK, CURLINFO_ACTIVESOCKET, CURLOPT_CONNECT_ONLY,
    CURLOPT_CONNECTTIMEOUT_MS, CURLOPT_HTTP_VERSION, CURLOPT_NOSIGNAL, CURLOPT_SSL_VERIFYHOST,
    CURLOPT_SSL_VERIFYPEER, CURLOPT_TCP_NODELAY, CURLOPT_URL, CurlEasy, CurlLib, CurlSocket,
    curl_error_string, curl_lib,
};

struct BorrowedSocket(RawFd);

impl AsRawFd for BorrowedSocket {
    fn as_raw_fd(&self) -> RawFd {
        self.0
    }
}

/// TLS byte stream backed by `libcurl` `CURLOPT_CONNECT_ONLY` for `live_voice.rs`.
pub(crate) struct PlatformTlsStream {
    lib: &'static CurlLib,
    easy: *mut CurlEasy,
    async_fd: Option<AsyncFd<BorrowedSocket>>,
}

#[expect(
    unsafe_code,
    reason = "PlatformTlsStream has exclusive ownership of its libcurl easy handle."
)]
// SAFETY: `PlatformTlsStream` owns the `CURL*` handle exclusively and is never shared concurrently across threads.
unsafe impl Send for PlatformTlsStream {}

impl Drop for PlatformTlsStream {
    fn drop(&mut self) {
        self.async_fd = None;
        #[expect(
            unsafe_code,
            reason = "Cleans up the owned CONNECT_ONLY libcurl easy handle after dropping AsyncFd."
        )]
        // SAFETY: `async_fd` has been dropped first so the fd is unregistered from epoll.
        unsafe {
            (self.lib.easy_cleanup)(self.easy);
        }
    }
}

/// Establishes a TLS-verified connection to `host:port` via `libcurl` `CURLOPT_CONNECT_ONLY`.
pub(crate) async fn connect_tls_stream(
    host: &str,
    port: u16,
    timeout: Duration,
) -> BistreResult<PlatformTlsStream> {
    let lib = curl_lib().map_err(|_| crate::tool_spill::err_internal("live_tls_libcurl"))?;
    let url = format!("https://{host}:{port}");
    let connect_ms = c_long::try_from(timeout.as_millis()).unwrap_or(15_000);
    let easy_addr = tokio::time::timeout(
        timeout,
        tokio::task::spawn_blocking(move || connect_only_blocking(lib, &url, connect_ms)),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("live_tls_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))??;
    let easy = easy_addr as *mut CurlEasy;
    let mut sock: CurlSocket = -1;
    #[expect(
        unsafe_code,
        reason = "Reads the active socket fd from the connected libcurl easy handle."
    )]
    // SAFETY: `easy` succeeded `curl_easy_perform` with `CURLOPT_CONNECT_ONLY`.
    let rc = unsafe { (lib.easy_getinfo_socket)(easy, CURLINFO_ACTIVESOCKET, &raw mut sock) };
    if rc != CURLE_OK || sock < 0 {
        #[expect(
            unsafe_code,
            reason = "Cleans up the easy handle when CURLINFO_ACTIVESOCKET fails."
        )]
        // SAFETY: `easy` is valid and owned exclusively here.
        unsafe {
            (lib.easy_cleanup)(easy);
        }
        return Err(crate::tool_spill::err_provider("live_tls_socket"));
    }
    #[expect(
        unsafe_code,
        reason = "AsyncFd::register borrows the active libcurl socket fd which outlives AsyncFd."
    )]
    // SAFETY: `async_fd` is dropped before `curl_easy_cleanup` in `PlatformTlsStream::drop`.
    let async_fd = unsafe { AsyncFd::register(BorrowedSocket(sock)) }.map_err(|_| {
        #[expect(
            unsafe_code,
            reason = "Cleans up the easy handle if epoll registration fails."
        )]
        // SAFETY: `easy` is valid and owned exclusively here.
        unsafe {
            (lib.easy_cleanup)(easy);
        }
        crate::tool_spill::err_provider("live_tls_async_fd")
    })?;
    Ok(PlatformTlsStream {
        lib,
        easy,
        async_fd: Some(async_fd),
    })
}

#[expect(
    unsafe_code,
    reason = "Runs blocking TLS handshake via libcurl CURLOPT_CONNECT_ONLY on a blocking thread."
)]
fn connect_only_blocking(
    lib: &'static CurlLib,
    url: &str,
    connect_ms: c_long,
) -> BistreResult<usize> {
    let url_c = CString::new(url).map_err(|_| crate::tool_spill::err_invalid("live_url_nul"))?;
    // SAFETY: All option values are valid for the duration of `curl_easy_perform`.
    unsafe {
        let easy = (lib.easy_init)();
        if easy.is_null() {
            return Err(crate::tool_spill::err_internal("live_tls_easy_init"));
        }
        (lib.easy_setopt_ptr)(easy, CURLOPT_URL, url_c.as_ptr().cast());
        (lib.easy_setopt_long)(easy, CURLOPT_CONNECT_ONLY, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1);
        (lib.easy_setopt_long)(easy, CURLOPT_NOSIGNAL, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_TCP_NODELAY, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_SSL_VERIFYPEER, 1);
        (lib.easy_setopt_long)(easy, CURLOPT_SSL_VERIFYHOST, 2);
        (lib.easy_setopt_long)(easy, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
        let rc = (lib.easy_perform)(easy);
        if rc != CURLE_OK {
            (lib.easy_cleanup)(easy);
            return Err(crate::tool_spill::err_provider("live_tls"));
        }
        Ok(easy as usize)
    }
}

impl AsyncRead for PlatformTlsStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        let Some(afd) = this.async_fd.as_ref() else {
            return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, "tls_closed")));
        };
        let dst = buf.initialize_unfilled();
        loop {
            let mut n = 0_usize;
            #[expect(
                unsafe_code,
                reason = "Non-blocking TLS read via libcurl curl_easy_recv into initialized slice."
            )]
            // SAFETY: `this.easy` is valid and `dst` is writable for `dst.len()` bytes.
            let rc = unsafe {
                (this.lib.easy_recv)(this.easy, dst.as_mut_ptr().cast(), dst.len(), &raw mut n)
            };
            if rc == CURLE_OK {
                buf.advance(n);
                return Poll::Ready(Ok(()));
            }
            if rc == CURLE_AGAIN {
                match afd.poll_read_ready(cx) {
                    Poll::Ready(Ok(mut guard)) => {
                        guard.clear_ready();
                    }
                    Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                    Poll::Pending => return Poll::Pending,
                }
            } else {
                return Poll::Ready(Err(io::Error::other(curl_error_string(this.lib, rc))));
            }
        }
    }
}

impl AsyncWrite for PlatformTlsStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        let Some(afd) = this.async_fd.as_ref() else {
            return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, "tls_closed")));
        };
        loop {
            let mut n = 0_usize;
            #[expect(
                unsafe_code,
                reason = "Non-blocking TLS write via libcurl curl_easy_send from caller slice."
            )]
            // SAFETY: `this.easy` is valid and `buf` is readable for `buf.len()` bytes.
            let rc = unsafe {
                (this.lib.easy_send)(this.easy, buf.as_ptr().cast(), buf.len(), &raw mut n)
            };
            if rc == CURLE_OK {
                return Poll::Ready(Ok(n));
            }
            if rc == CURLE_AGAIN {
                match afd.poll_write_ready(cx) {
                    Poll::Ready(Ok(mut guard)) => {
                        guard.clear_ready();
                    }
                    Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                    Poll::Pending => return Poll::Pending,
                }
            } else {
                return Poll::Ready(Err(io::Error::other(curl_error_string(this.lib, rc))));
            }
        }
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}
