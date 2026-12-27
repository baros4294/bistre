//! Streaming HTTP response with bounded RFC 1952 gzip decompression and capped body reader.

use std::fmt;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult};
use bytes::Bytes;
use http::StatusCode;
use http::header::{CONTENT_ENCODING, CONTENT_LENGTH, HeaderMap};
use tokio::sync::{mpsc, oneshot};

use crate::platform::http_gzip::GzipStreamDecoder;

use super::client::HttpError;

/// Hard global ceiling on bodies read through [`read_body_capped`].
pub(crate) const MAX_CAPPED_BODY_BYTES: usize = 256 * 1024 * 1024;

/// Optional backpressure wake hook notified after a body chunk is consumed.
pub(super) type UnpauseHook = Box<dyn Fn() + Send>;

/// Optional transport cancellation hook invoked if the response is dropped before EOF.
pub(super) type CancelHook = Box<dyn FnOnce() + Send>;

/// Streaming HTTP response with transparent bounded RFC 1952 gzip decompression.
pub struct HttpResponse {
    status: StatusCode,
    headers: HeaderMap,
    body: mpsc::Receiver<Result<Bytes, HttpError>>,
    terminal_err: Option<oneshot::Receiver<HttpError>>,
    unpause: Option<UnpauseHook>,
    cancel: Option<CancelHook>,
    read_timeout: Option<Duration>,
    gzip: Option<GzipStreamDecoder>,
    eof: bool,
}

impl Drop for HttpResponse {
    fn drop(&mut self) {
        if !self.eof
            && let Some(cancel) = self.cancel.take()
        {
            cancel();
        }
    }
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
    pub(super) fn new(
        status: StatusCode,
        headers: HeaderMap,
        body: mpsc::Receiver<Result<Bytes, HttpError>>,
        unpause: Option<UnpauseHook>,
        read_timeout: Option<Duration>,
        is_gzip: bool,
    ) -> Self {
        Self {
            status,
            headers,
            body,
            terminal_err: None,
            unpause,
            cancel: None,
            read_timeout,
            gzip: if is_gzip {
                Some(GzipStreamDecoder::new())
            } else {
                None
            },
            eof: false,
        }
    }

    pub(super) fn with_terminal_err(
        mut self,
        terminal_err: Option<oneshot::Receiver<HttpError>>,
    ) -> Self {
        self.terminal_err = terminal_err;
        self
    }

    pub(super) fn with_cancel(mut self, cancel: Option<CancelHook>) -> Self {
        self.cancel = cancel;
        self
    }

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

    async fn next_raw_chunk(&mut self) -> Result<Option<Bytes>, HttpError> {
        loop {
            let next_fut = self.body.recv();
            let item = match self.read_timeout {
                Some(limit) => tokio::time::timeout(limit, next_fut)
                    .await
                    .map_err(|_| HttpError::timeout("read_timeout"))?,
                None => next_fut.await,
            };
            if let Some(wake) = &self.unpause {
                wake();
            }
            let Some(chunk_res) = item else {
                self.eof = true;
                if let Some(mut err_rx) = self.terminal_err.take() {
                    match err_rx.try_recv() {
                        Ok(err) => return Err(err),
                        Err(
                            oneshot::error::TryRecvError::Empty
                            | oneshot::error::TryRecvError::Closed,
                        ) => {}
                    }
                }
                return Ok(None);
            };
            let data = chunk_res?;
            if !data.is_empty() {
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
                if self.eof {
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
