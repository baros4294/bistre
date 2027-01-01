//! Linux TLS byte stream backed by dynamic `libcurl.so.4` `CURLOPT_CONNECT_ONLY`.

use std::ffi::{CString, c_long};
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::BistreResult;
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use super::curl_ffi::{
    BorrowedSocket, CURL_HTTP_VERSION_1_1, CURLE_AGAIN, CURLE_OK, CURLOPT_CONNECT_ONLY,
    CURLOPT_CONNECTTIMEOUT_MS, CURLOPT_HTTP_VERSION, CURLOPT_NOSIGNAL, CURLOPT_SSL_VERIFYHOST,
    CURLOPT_SSL_VERIFYPEER, CURLOPT_TCP_NODELAY, CURLOPT_URL, CurlLib, SafeEasy, curl_error_string,
    curl_lib, register_borrowed_fd_rw,
};

/// TLS byte stream backed by `libcurl` `CURLOPT_CONNECT_ONLY` for `live_voice.rs`.
pub struct PlatformTlsStream {
    // `async_fd` is declared before `easy` so it unregisters from epoll before `curl_easy_cleanup`.
    async_fd: Option<AsyncFd<BorrowedSocket>>,
    easy: SafeEasy,
    lib: &'static CurlLib,
}

impl std::fmt::Debug for PlatformTlsStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PlatformTlsStream").finish_non_exhaustive()
    }
}

/// Establishes a TLS-verified connection to `host:port` via `libcurl` `CURLOPT_CONNECT_ONLY`.
pub async fn connect_tls_stream(
    host: &str,
    port: u16,
    timeout: Duration,
) -> BistreResult<PlatformTlsStream> {
    let lib = curl_lib().map_err(|_| bistre_runtime::errors::err_internal("live_tls_libcurl"))?;
    let url = format!("https://{host}:{port}");
    let connect_ms = c_long::try_from(timeout.as_millis()).unwrap_or(15_000);
    let easy = tokio::time::timeout(
        timeout,
        bistre_runtime::task_spawn::spawn_blocking_erased(move || {
            connect_only_blocking(lib, &url, connect_ms)
        }),
    )
    .await
    .map_err(|_| bistre_runtime::errors::err_provider("live_tls_timeout"))?
    .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))??;
    let sock = easy
        .active_socket()
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls_socket"))?;
    let async_fd = register_borrowed_fd_rw(sock)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls_async_fd"))?;
    Ok(PlatformTlsStream {
        async_fd: Some(async_fd),
        easy,
        lib,
    })
}

fn connect_only_blocking(
    lib: &'static CurlLib,
    url: &str,
    connect_ms: c_long,
) -> BistreResult<SafeEasy> {
    let url_c =
        CString::new(url).map_err(|_| bistre_runtime::errors::err_invalid("live_url_nul"))?;
    let easy = SafeEasy::new(lib)
        .ok_or_else(|| bistre_runtime::errors::err_internal("live_tls_easy_init"))?;
    let map_opt = |_| bistre_runtime::errors::err_provider("live_tls_setopt");
    easy.setopt_cstr(CURLOPT_URL, &url_c).map_err(map_opt)?;
    easy.setopt_long(CURLOPT_CONNECT_ONLY, 1).map_err(map_opt)?;
    easy.setopt_long(CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1)
        .map_err(map_opt)?;
    easy.setopt_long(CURLOPT_NOSIGNAL, 1).map_err(map_opt)?;
    easy.setopt_long(CURLOPT_TCP_NODELAY, 1).map_err(map_opt)?;
    easy.setopt_long(CURLOPT_SSL_VERIFYPEER, 1)
        .map_err(map_opt)?;
    easy.setopt_long(CURLOPT_SSL_VERIFYHOST, 2)
        .map_err(map_opt)?;
    easy.setopt_long(CURLOPT_CONNECTTIMEOUT_MS, connect_ms)
        .map_err(map_opt)?;
    if easy.perform() != CURLE_OK {
        return Err(bistre_runtime::errors::err_provider("live_tls"));
    }
    Ok(easy)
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
            match this.easy.recv(dst) {
                Ok(n) => {
                    buf.advance(n);
                    return Poll::Ready(Ok(()));
                }
                Err(CURLE_AGAIN) => match afd.poll_read_ready(cx) {
                    Poll::Ready(Ok(mut guard)) => guard.clear_ready(),
                    Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                    Poll::Pending => return Poll::Pending,
                },
                Err(rc) => {
                    return Poll::Ready(Err(io::Error::other(curl_error_string(this.lib, rc))));
                }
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
            match this.easy.send(buf) {
                Ok(n) => return Poll::Ready(Ok(n)),
                Err(CURLE_AGAIN) => match afd.poll_write_ready(cx) {
                    Poll::Ready(Ok(mut guard)) => guard.clear_ready(),
                    Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                    Poll::Pending => return Poll::Pending,
                },
                Err(rc) => {
                    return Poll::Ready(Err(io::Error::other(curl_error_string(this.lib, rc))));
                }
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
