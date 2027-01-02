//! Bounded local IPC framing: 4 MiB inline frame ceiling with transparent bounded
//! multi-chunk handoff up to 64 MiB total so oversized single allocations and retained multi-MiB
//! buffers are impossible on both client and daemon streams.

use std::time::Duration;

use bistre_protocol::{
    BinaryIpcFrame, BistreError, BistreResult, DiagnosticKey, reset_scratch_after_frame,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Hard upper bound for one inline wire frame or single chunk (`4 MiB`).
pub const MAX_INLINE_IPC_FRAME_BYTES: usize = 4 * 1024 * 1024;
/// Hard upper bound for one assembled logical IPC message (`64 MiB`, same as one provider stream).
pub const MAX_IPC_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// Persistent reader buffer capacity threshold above which buffers are released after a frame.
pub const MAX_RETAINED_FRAME_BUF_BYTES: usize = 256 * 1024;
/// Maximum accumulated wire bytes buffered in one IPC batch before flushing to the transport.
pub const MAX_BATCH_FRAME_BYTES: usize = MAX_RETAINED_FRAME_BUF_BYTES;
/// Periodic heartbeat frame interval emitted by the daemon event stream.
pub const IPC_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);
/// Maximum silence tolerated on an open daemon event stream before detecting a half-open socket.
pub const IPC_EVENT_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
/// How long one frame may take to arrive.
pub const IPC_FRAME_TIMEOUT: Duration = Duration::from_secs(10);
/// How long the app waits for the daemon's reply on quick operations.
pub const IPC_REPLY_TIMEOUT: Duration = Duration::from_mins(2);
/// How long the app waits for long daemon work (a run, download, picker, or tool call).
pub const IPC_WORK_REPLY_TIMEOUT: Duration = Duration::from_hours(24);

pub(crate) const IPC_CHUNKED_FLAG: u32 = 0x8000_0000;
pub(crate) const IPC_CHUNK_FINAL_FLAG: u32 = 0x4000_0000;
pub(crate) const IPC_FRAME_LEN_MASK: u32 = 0x3FFF_FFFF;
pub(crate) const MAX_IPC_CHUNKS: usize = (MAX_IPC_FRAME_BYTES / MAX_INLINE_IPC_FRAME_BYTES) + 1;

/// Validated 4-byte wire frame header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FrameHeader {
    pub(crate) len: usize,
    pub(crate) is_final: bool,
}

/// Decodes and fail-closed validates a big-endian `u32` IPC frame header.
pub(crate) fn decode_frame_header(raw: u32) -> BistreResult<FrameHeader> {
    let chunked = (raw & IPC_CHUNKED_FLAG) != 0;
    if !chunked && (raw & IPC_CHUNK_FINAL_FLAG) != 0 {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_invalid_frame_len",
        ));
    }
    let is_final = !chunked || (raw & IPC_CHUNK_FINAL_FLAG) != 0;
    let len = usize::try_from(raw & IPC_FRAME_LEN_MASK)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_len_cast"))?;
    if len == 0 || len > MAX_INLINE_IPC_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_invalid_frame_len",
        ));
    }
    Ok(FrameHeader { len, is_final })
}

/// Writes one binary IPC message as a single inline frame (`<= 4 MiB`) or bounded `<= 4 MiB`
/// chunks (up to `64 MiB` total).
pub async fn write_ipc_frame<W, T>(writer: &mut W, value: &T) -> BistreResult<()>
where
    W: AsyncWrite + Unpin,
    T: BinaryIpcFrame,
{
    let mut payload = Vec::new();
    write_ipc_frame_with_buf(writer, value, &mut payload).await
}

/// Writes one binary IPC message reusing a caller-owned scratch buffer.
///
/// Reserves a 4-byte leading header slot so inline frames (`<= 4 MiB`) flush in ONE single
/// `write_all` + `flush` syscall (avoiding split header/body writes on Windows named pipes).
/// The scratch buffer is cleared and trimmed after oversized frames (`> 256 KiB`) so hot loops
/// avoid per-frame heap allocations without retaining multi-MiB spike capacity.
pub async fn write_ipc_frame_with_buf<W, T>(
    writer: &mut W,
    value: &T,
    scratch: &mut Vec<u8>,
) -> BistreResult<()>
where
    W: AsyncWrite + Unpin,
    T: BinaryIpcFrame,
{
    scratch.clear();
    scratch.extend_from_slice(&[0_u8; 4]);
    let res = match value.encode_binary(scratch) {
        Ok(()) => write_prefixed_ipc_frame(writer, scratch).await,
        Err(err) => Err(err),
    };
    reset_scratch_after_frame(scratch);
    res
}

async fn write_prefixed_ipc_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    buf: &mut [u8],
) -> BistreResult<()> {
    let payload_len = buf.len().saturating_sub(4);
    if payload_len == 0 {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_invalid_frame_len",
        ));
    }
    if payload_len > MAX_IPC_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_frame_too_large",
        ));
    }
    if payload_len <= MAX_INLINE_IPC_FRAME_BYTES {
        let len = u32::try_from(payload_len)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        if let Some(hdr) = buf.get_mut(..4) {
            hdr.copy_from_slice(&len.to_be_bytes());
        }
        writer
            .write_all(buf)
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        return writer
            .flush()
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable));
    }
    write_raw_ipc_frame(writer, buf.get(4..).unwrap_or(&[])).await
}

/// Accumulates consecutive binary IPC frames (`[u32 big-endian header][payload]`) into a
/// caller-owned `scratch` buffer and flushes them in one `write_all` + `flush` under one
/// [`IPC_FRAME_TIMEOUT`].
///
/// Batches are bounded by `max_batch_bytes` (default [`MAX_BATCH_FRAME_BYTES`], `256 KiB`). Any
/// frame whose encoded payload exceeds [`MAX_INLINE_IPC_FRAME_BYTES`] (`4 MiB`) flushes prior
/// buffered frames first, streams via bounded multi-chunk framing, and calls
/// [`reset_scratch_after_frame`] so idle memory never retains multi-MiB spikes.
#[derive(Debug)]
pub struct IpcFrameBatchWriter<'a> {
    scratch: &'a mut Vec<u8>,
    max_batch_bytes: usize,
}

impl<'a> IpcFrameBatchWriter<'a> {
    /// Creates a batch writer reusing `scratch` with the default `256 KiB` batch ceiling.
    #[must_use]
    pub fn new(scratch: &'a mut Vec<u8>) -> Self {
        Self::with_max_batch_bytes(scratch, MAX_BATCH_FRAME_BYTES)
    }

    /// Creates a batch writer reusing `scratch` with an explicit batch byte ceiling.
    #[must_use]
    pub fn with_max_batch_bytes(scratch: &'a mut Vec<u8>, max_batch_bytes: usize) -> Self {
        scratch.clear();
        Self {
            scratch,
            max_batch_bytes: max_batch_bytes.max(1),
        }
    }

    /// Encodes `value` directly into `scratch` with its 4-byte big-endian length header, flushing
    /// automatically when the batch ceiling is reached or before a chunked (`> 4 MiB`) frame.
    pub async fn push_frame<W, T>(&mut self, writer: &mut W, value: &T) -> BistreResult<()>
    where
        W: AsyncWrite + Unpin,
        T: BinaryIpcFrame,
    {
        let start = self.scratch.len();
        self.scratch.extend_from_slice(&[0_u8; 4]);
        if let Err(err) = value.encode_binary(self.scratch) {
            self.rollback_entry(start);
            return Err(err);
        }
        let header_end = start.saturating_add(4);
        let payload_len = self.scratch.len().saturating_sub(header_end);
        if payload_len == 0 {
            self.rollback_entry(start);
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_invalid_frame_len",
            ));
        }
        if payload_len > MAX_IPC_FRAME_BYTES {
            self.rollback_entry(start);
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_frame_too_large",
            ));
        }
        if payload_len > MAX_INLINE_IPC_FRAME_BYTES {
            return self.flush_before_chunked(writer, start, header_end).await;
        }
        let len = u32::try_from(payload_len)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        if let Some(hdr_slot) = self.scratch.get_mut(start..header_end) {
            hdr_slot.copy_from_slice(&len.to_be_bytes());
        }
        if self.scratch.len() >= self.max_batch_bytes {
            return self.flush(writer).await;
        }
        Ok(())
    }

    /// Writes any buffered wire frames in one `write_all` + `flush` under [`IPC_FRAME_TIMEOUT`]
    /// and resets `scratch` via [`reset_scratch_after_frame`].
    pub async fn flush<W: AsyncWrite + Unpin>(&mut self, writer: &mut W) -> BistreResult<()> {
        let res = write_batch_bytes(writer, self.scratch).await;
        reset_scratch_after_frame(self.scratch);
        res
    }

    fn rollback_entry(&mut self, start: usize) {
        self.scratch.truncate(start);
        if start == 0 {
            reset_scratch_after_frame(self.scratch);
        }
    }

    async fn flush_before_chunked<W: AsyncWrite + Unpin>(
        &mut self,
        writer: &mut W,
        prior_end: usize,
        payload_start: usize,
    ) -> BistreResult<()> {
        let prior = self.scratch.get(..prior_end).unwrap_or(&[]);
        let payload = self.scratch.get(payload_start..).unwrap_or(&[]);
        let res = match write_batch_bytes(writer, prior).await {
            Ok(()) => tokio::time::timeout(IPC_FRAME_TIMEOUT, write_raw_ipc_frame(writer, payload))
                .await
                .map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout")
                })?,
            Err(err) => Err(err),
        };
        reset_scratch_after_frame(self.scratch);
        res
    }
}

async fn write_batch_bytes<W: AsyncWrite + Unpin>(
    writer: &mut W,
    bytes: &[u8],
) -> BistreResult<()> {
    if bytes.is_empty() {
        return Ok(());
    }
    tokio::time::timeout(IPC_FRAME_TIMEOUT, async {
        writer
            .write_all(bytes)
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        writer
            .flush()
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))
    })
    .await
    .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

/// Writes pre-encoded IPC payload bytes as a single inline frame (`<= 4 MiB`) or bounded
/// `<= 4 MiB` chunks (up to `64 MiB` total).
pub async fn write_raw_ipc_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    payload: &[u8],
) -> BistreResult<()> {
    if payload.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_invalid_frame_len",
        ));
    }
    if payload.len() > MAX_IPC_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_frame_too_large",
        ));
    }
    if payload.len() <= MAX_INLINE_IPC_FRAME_BYTES {
        let len = u32::try_from(payload.len())
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        return write_raw_chunk(writer, len, payload).await;
    }
    let mut chunks = payload.chunks(MAX_INLINE_IPC_FRAME_BYTES).peekable();
    while let Some(chunk) = chunks.next() {
        let raw_len = u32::try_from(chunk.len())
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        let flags = if chunks.peek().is_none() {
            IPC_CHUNKED_FLAG | IPC_CHUNK_FINAL_FLAG
        } else {
            IPC_CHUNKED_FLAG
        };
        write_raw_chunk(writer, flags | raw_len, chunk).await?;
    }
    Ok(())
}

async fn write_raw_chunk<W: AsyncWrite + Unpin>(
    writer: &mut W,
    header: u32,
    bytes: &[u8],
) -> BistreResult<()> {
    let hdr = header.to_be_bytes();
    let mut hdr_off = 0_usize;
    let mut body_off = 0_usize;
    while hdr_off < hdr.len() {
        let bufs = [
            std::io::IoSlice::new(hdr.get(hdr_off..).unwrap_or(&[])),
            std::io::IoSlice::new(bytes.get(body_off..).unwrap_or(&[])),
        ];
        let written = writer
            .write_vectored(&bufs)
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        if written == 0 {
            return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
        }
        let hdr_rem = hdr.len() - hdr_off;
        if written >= hdr_rem {
            hdr_off = hdr.len();
            body_off = body_off.saturating_add(written - hdr_rem);
        } else {
            hdr_off = hdr_off.saturating_add(written);
        }
    }
    if body_off < bytes.len() {
        writer
            .write_all(bytes.get(body_off..).unwrap_or(&[]))
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    }
    writer
        .flush()
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))
}

/// Reads a single binary IPC message (inline or bounded multi-chunk) within [`IPC_FRAME_TIMEOUT`].
pub async fn read_ipc_frame<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: BinaryIpcFrame,
{
    read_ipc_frame_within(reader, IPC_FRAME_TIMEOUT).await
}

/// [`read_ipc_frame`] with an explicit time limit for the whole message.
pub async fn read_ipc_frame_within<R, T>(reader: &mut R, limit: Duration) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: BinaryIpcFrame,
{
    tokio::time::timeout(limit, read_ipc_frame_untimed(reader))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

/// Reads one frame of the daemon event stream with a bounded liveness timeout.
pub async fn read_ipc_frame_when_ready<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: BinaryIpcFrame,
{
    let first = tokio::time::timeout(IPC_EVENT_IDLE_TIMEOUT, read_frame_header(reader))
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_heartbeat_timeout")
        })??;
    tokio::time::timeout(IPC_FRAME_TIMEOUT, read_chunks_from_first(reader, first))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

async fn read_ipc_frame_untimed<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: BinaryIpcFrame,
{
    let first = read_frame_header(reader).await?;
    read_chunks_from_first(reader, first).await
}

async fn read_frame_header<R: AsyncRead + Unpin>(reader: &mut R) -> BistreResult<FrameHeader> {
    let mut len_buf = [0_u8; 4];
    reader
        .read_exact(&mut len_buf)
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    decode_frame_header(u32::from_be_bytes(len_buf))
}

async fn read_chunks_from_first<R, T>(reader: &mut R, first: FrameHeader) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: BinaryIpcFrame,
{
    let mut buf = Vec::with_capacity(first.len.min(64 * 1024));
    let mut header = first;
    let mut chunks = 0_usize;
    loop {
        chunks = chunks.saturating_add(1);
        if chunks > MAX_IPC_CHUNKS || buf.len().saturating_add(header.len) > MAX_IPC_FRAME_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_frame_too_large",
            ));
        }
        let chunk_limit = u64::try_from(header.len)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_len_cast"))?;
        let read = (&mut *reader)
            .take(chunk_limit)
            .read_to_end(&mut buf)
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        if read != header.len {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "ipc_short_frame",
            ));
        }
        if header.is_final {
            break;
        }
        header = read_frame_header(reader).await?;
    }
    T::decode_binary(&buf)
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{DaemonEventFrame, DaemonRpcRequest, EngineEvent, IPC_PROTOCOL_VERSION};

    use super::*;

    fn delta_frame(cursor: u64, delta: String) -> DaemonEventFrame {
        DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 1,
            cursor,
            event: Some(EngineEvent::ThinkingDelta {
                thread_id: "t1".to_owned(),
                node_id: "n1".to_owned(),
                delta,
            }),
        }
    }

    #[tokio::test]
    async fn stalled_frame_tmo_oversized_inl() -> Result<(), Box<dyn std::error::Error>> {
        let (mut client, mut server) = tokio::io::duplex(1024);
        let declared = u32::try_from(MAX_INLINE_IPC_FRAME_BYTES)?;
        client.write_all(&declared.to_be_bytes()).await?;
        client.write_all(&[0x01, 0x00, 0x00]).await?;
        let started = std::time::Instant::now();
        let res =
            read_ipc_frame_within::<_, DaemonRpcRequest>(&mut server, Duration::from_millis(200))
                .await;
        assert_eq!(
            res.err().and_then(|e| e.detail_code).as_deref(),
            Some("ipc_timeout")
        );
        assert!(started.elapsed() < Duration::from_secs(5));
        drop(client);

        let oversized = u32::try_from(MAX_INLINE_IPC_FRAME_BYTES + 1)?;
        assert_eq!(
            decode_frame_header(oversized)
                .err()
                .and_then(|e| e.detail_code)
                .as_deref(),
            Some("ipc_invalid_frame_len")
        );
        assert_eq!(
            decode_frame_header(IPC_CHUNK_FINAL_FLAG | 16)
                .err()
                .and_then(|e| e.detail_code)
                .as_deref(),
            Some("ipc_invalid_frame_len")
        );
        Ok(())
    }

    #[tokio::test]
    async fn chunked_pay_4mib_roundtrips_bnd() -> Result<(), Box<dyn std::error::Error>> {
        let frame = delta_frame(1, "x".repeat(MAX_INLINE_IPC_FRAME_BYTES + 128 * 1024));
        let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
        let expected = frame.clone();
        let writer =
            crate::task_spawn::spawn_erased_value(
                async move { write_ipc_frame(&mut tx, &frame).await },
            );
        let received: DaemonEventFrame =
            read_ipc_frame_within(&mut rx, Duration::from_secs(5)).await?;
        writer.await??;
        assert_eq!(received, expected);
        Ok(())
    }

    #[tokio::test]
    async fn persistent_reader_chunked() -> Result<(), Box<dyn std::error::Error>> {
        let payload = delta_frame(1, "y".repeat(MAX_INLINE_IPC_FRAME_BYTES + 64 * 1024));
        let medium = delta_frame(2, "m".repeat(64 * 1024));
        let small = delta_frame(3, "small".to_owned());
        let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
        let expected_payload = payload.clone();
        let expected_medium = medium.clone();
        let expected_small = small.clone();
        let writer = crate::task_spawn::spawn_erased_value(async move {
            let mut scratch = Vec::new();
            write_ipc_frame_with_buf(&mut tx, &payload, &mut scratch).await?;
            assert_eq!(scratch.capacity(), 0);
            write_ipc_frame_with_buf(&mut tx, &medium, &mut scratch).await?;
            assert!(scratch.capacity() >= 64 * 1024);
            write_ipc_frame_with_buf(&mut tx, &small, &mut scratch).await
        });
        let mut reader = crate::pool::PersistentFrameReader::default();
        let first: Option<DaemonEventFrame> = reader.read_next(&mut rx).await?;
        assert_eq!(first, Some(expected_payload));
        assert_eq!(
            reader.retained_capacity(),
            0,
            "retained capacity must release after oversized frame"
        );
        let second: Option<DaemonEventFrame> = reader.read_next(&mut rx).await?;
        assert_eq!(second, Some(expected_medium));
        assert!(
            reader.retained_capacity() >= 64 * 1024
                && reader.retained_capacity() <= MAX_RETAINED_FRAME_BUF_BYTES,
            "buffer within MAX_RETAINED_FRAME_BUF_BYTES must be retained across frames"
        );
        let third: Option<DaemonEventFrame> = reader.read_next(&mut rx).await?;
        assert_eq!(third, Some(expected_small));
        reader.shrink_idle();
        assert!(reader.retained_capacity() <= bistre_protocol::IDLE_SCRATCH_SHRINK_BYTES);
        writer.await??;
        Ok(())
    }

    #[tokio::test]
    async fn write_raw_frame_mch_inl_chunked() -> Result<(), Box<dyn std::error::Error>> {
        let inline_val = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 7,
            method: "health".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let mut inline_bytes = Vec::new();
        inline_val.encode_binary(&mut inline_bytes)?;
        let mut expected_inline = Vec::new();
        let mut actual_inline = Vec::new();
        write_ipc_frame(&mut expected_inline, &inline_val).await?;
        write_raw_ipc_frame(&mut actual_inline, &inline_bytes).await?;
        assert_eq!(actual_inline, expected_inline);

        let chunked_val = delta_frame(2, "z".repeat(MAX_INLINE_IPC_FRAME_BYTES + 64 * 1024));
        let mut chunked_bytes = Vec::new();
        chunked_val.encode_binary(&mut chunked_bytes)?;
        let mut expected_chunked = Vec::new();
        let mut actual_chunked = Vec::new();
        write_ipc_frame(&mut expected_chunked, &chunked_val).await?;
        write_raw_ipc_frame(&mut actual_chunked, &chunked_bytes).await?;
        assert_eq!(actual_chunked, expected_chunked);
        Ok(())
    }

    #[tokio::test]
    async fn write_raw_frame_rej_nil() -> Result<(), Box<dyn std::error::Error>> {
        let mut wire = Vec::new();
        let empty_err = write_raw_ipc_frame(&mut wire, &[])
            .await
            .err()
            .ok_or("empty payload must fail")?;
        assert_eq!(empty_err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            empty_err.detail_code.as_deref(),
            Some("ipc_invalid_frame_len")
        );
        assert_eq!(wire.len(), 0);

        let oversized = vec![b'a'; MAX_IPC_FRAME_BYTES + 1];
        let oversized_err = write_raw_ipc_frame(&mut wire, &oversized)
            .await
            .err()
            .ok_or("oversized payload must fail")?;
        assert_eq!(oversized_err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            oversized_err.detail_code.as_deref(),
            Some("ipc_frame_too_large")
        );
        assert_eq!(wire.len(), 0);
        Ok(())
    }

    struct CountingWriter {
        bytes: Vec<u8>,
        write_calls: usize,
        flush_calls: usize,
    }

    impl CountingWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                write_calls: 0,
                flush_calls: 0,
            }
        }
    }

    impl AsyncWrite for CountingWriter {
        fn poll_write(
            mut self: std::pin::Pin<&mut Self>,
            _cx: &mut std::task::Context<'_>,
            buf: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            self.write_calls = self.write_calls.saturating_add(1);
            self.bytes.extend_from_slice(buf);
            std::task::Poll::Ready(Ok(buf.len()))
        }

        fn poll_flush(
            mut self: std::pin::Pin<&mut Self>,
            _cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            self.flush_calls = self.flush_calls.saturating_add(1);
            std::task::Poll::Ready(Ok(()))
        }

        fn poll_shutdown(
            self: std::pin::Pin<&mut Self>,
            _cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn batch_writer_flush_64_frames_one() -> Result<(), Box<dyn std::error::Error>> {
        let mut expected = Vec::new();
        let mut writer = CountingWriter::new();
        let mut scratch = Vec::new();
        let mut batch = IpcFrameBatchWriter::new(&mut scratch);
        for i in 1..=64_u64 {
            let frame = delta_frame(i, format!("tok-{i}"));
            write_ipc_frame(&mut expected, &frame).await?;
            batch.push_frame(&mut writer, &frame).await?;
        }
        batch.flush(&mut writer).await?;
        assert_eq!(writer.write_calls, 1);
        assert_eq!(writer.flush_calls, 1);
        assert_eq!(writer.bytes, expected);
        assert!(scratch.capacity() <= MAX_RETAINED_FRAME_BUF_BYTES);
        Ok(())
    }

    #[tokio::test]
    async fn batch_writer_keeps_ceiling_flush() -> Result<(), Box<dyn std::error::Error>> {
        let mut writer = CountingWriter::new();
        let mut scratch = Vec::new();
        let small = delta_frame(1, "hello".to_owned());
        let chunked = delta_frame(2, "c".repeat(MAX_INLINE_IPC_FRAME_BYTES + 32 * 1024));
        {
            let mut batch = IpcFrameBatchWriter::new(&mut scratch);
            batch.push_frame(&mut writer, &small).await?;
            assert_eq!(writer.write_calls, 0);
            batch.push_frame(&mut writer, &chunked).await?;
            batch.flush(&mut writer).await?;
        }
        assert!(writer.write_calls >= 2);
        assert_eq!(
            scratch.capacity(),
            0,
            "oversized chunked frame must release scratch capacity"
        );
        let mut cursor = std::io::Cursor::new(writer.bytes);
        let first: DaemonEventFrame = read_ipc_frame_when_ready(&mut cursor).await?;
        let second: DaemonEventFrame = read_ipc_frame_when_ready(&mut cursor).await?;
        assert_eq!(first, small);
        assert_eq!(second, chunked);
        Ok(())
    }
}

#[cfg(test)]
#[path = "framing_proptest.rs"]
mod framing_proptest;
