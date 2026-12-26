//! Cancel-safe length-prefixed binary frame reader for persistent local IPC streams.

use bistre_protocol::{
    BinaryIpcFrame, BistreError, BistreResult, DiagnosticKey, IDLE_SCRATCH_SHRINK_BYTES,
};
use tokio::io::{AsyncRead, AsyncReadExt};

use crate::client::MAX_IPC_FRAME_BYTES;
use crate::framing::{
    IPC_EVENT_IDLE_TIMEOUT, IPC_FRAME_TIMEOUT, MAX_IPC_CHUNKS, MAX_RETAINED_FRAME_BUF_BYTES,
    decode_frame_header,
};

/// Cancel-safe length-prefixed binary frame reader safe for direct use inside `tokio::select!`.
/// Supports inline frames (`<= 4 MiB`) and bounded chunked payloads (`<= 64 MiB`), releasing
/// oversized buffers back to the allocator after each frame and shrinking when idle.
#[derive(Debug, Default)]
pub struct PersistentFrameReader {
    len_buf: [u8; 4],
    len_read: usize,
    chunk_target: usize,
    chunk_is_final: bool,
    chunks_seen: usize,
    body: Vec<u8>,
}

const MAX_READ_AHEAD_RESERVE: usize = 64 * 1024;

impl PersistentFrameReader {
    fn reset_after_frame(&mut self) {
        self.len_read = 0;
        self.chunk_target = 0;
        self.chunk_is_final = false;
        self.chunks_seen = 0;
        if self.body.capacity() > MAX_RETAINED_FRAME_BUF_BYTES {
            self.body = Vec::new();
        } else {
            self.body.clear();
        }
    }

    /// Shrinks the retained read buffer when no frame is in progress and the stream is idle.
    pub fn shrink_idle(&mut self) {
        if self.len_read == 0
            && self.chunk_target == 0
            && self.body.is_empty()
            && self.body.capacity() > IDLE_SCRATCH_SHRINK_BYTES
        {
            self.body.shrink_to(IDLE_SCRATCH_SHRINK_BYTES);
        }
    }

    /// Exposes retained body capacity for buffer-shrinking tests.
    #[cfg(test)]
    pub(crate) fn retained_capacity(&self) -> usize {
        self.body.capacity()
    }

    async fn read_next_header<R: AsyncRead + Unpin>(
        &mut self,
        reader: &mut R,
    ) -> BistreResult<bool> {
        let unavail = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        while self.len_read < 4 {
            let n = reader
                .read(self.len_buf.get_mut(self.len_read..4).unwrap_or(&mut []))
                .await
                .map_err(|_| unavail())?;
            if n == 0 {
                return if self.len_read == 0 && self.body.is_empty() {
                    Ok(false)
                } else {
                    Err(unavail())
                };
            }
            self.len_read += n;
        }
        let header = decode_frame_header(u32::from_be_bytes(self.len_buf))?;
        self.chunks_seen = self.chunks_seen.saturating_add(1);
        let next_target = self.body.len().saturating_add(header.len);
        if self.chunks_seen > MAX_IPC_CHUNKS || next_target > MAX_IPC_FRAME_BYTES {
            self.reset_after_frame();
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_frame_too_large",
            ));
        }
        self.chunk_target = next_target;
        self.chunk_is_final = header.is_final;
        self.len_read = 0;
        Ok(true)
    }

    async fn read_remaining_chunks<R: AsyncRead + Unpin>(
        &mut self,
        reader: &mut R,
    ) -> BistreResult<bool> {
        let unavail = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        loop {
            if self.chunk_target == 0 && !self.read_next_header(reader).await? {
                return Ok(false);
            }
            while self.body.len() < self.chunk_target {
                let left = self.chunk_target - self.body.len();
                if self.body.capacity() == self.body.len() {
                    self.body.reserve(left.min(MAX_READ_AHEAD_RESERVE));
                }
                let remaining = u64::try_from(left).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_len_cast")
                })?;
                let n = (&mut *reader)
                    .take(remaining)
                    .read_buf(&mut self.body)
                    .await
                    .map_err(|_| unavail())?;
                if n == 0 {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::DaemonUnavailable,
                        "ipc_short_frame",
                    ));
                }
            }
            self.chunk_target = 0;
            if self.chunk_is_final {
                return Ok(true);
            }
        }
    }

    /// Reads the next complete binary frame (inline or chunked) without losing buffered bytes if
    /// cancelled mid-poll. Returns `Ok(None)` on clean EOF between frames.
    pub async fn read_next<R, T>(&mut self, reader: &mut R) -> BistreResult<Option<T>>
    where
        R: AsyncRead + Unpin,
        T: BinaryIpcFrame,
    {
        if !self.read_remaining_chunks(reader).await? {
            return Ok(None);
        }
        let decoded = T::decode_binary(&self.body);
        self.reset_after_frame();
        decoded.map(Some)
    }

    /// Reads one event-stream binary frame reusing the persistent buffer, enforcing
    /// [`IPC_EVENT_IDLE_TIMEOUT`] while waiting for the next header and [`IPC_FRAME_TIMEOUT`]
    /// for the body.
    pub async fn read_next_when_ready<R, T>(&mut self, reader: &mut R) -> BistreResult<T>
    where
        R: AsyncRead + Unpin,
        T: BinaryIpcFrame,
    {
        if self.chunk_target == 0 {
            let got_header =
                tokio::time::timeout(IPC_EVENT_IDLE_TIMEOUT, self.read_next_header(reader))
                    .await
                    .map_err(|_| {
                        BistreError::with_detail(
                            DiagnosticKey::DaemonUnavailable,
                            "ipc_heartbeat_timeout",
                        )
                    })??;
            if !got_header {
                return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
            }
        }
        let ok = tokio::time::timeout(IPC_FRAME_TIMEOUT, self.read_remaining_chunks(reader))
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout")
            })??;
        if !ok {
            return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
        }
        let decoded = T::decode_binary(&self.body);
        self.reset_after_frame();
        decoded
    }
}
