//! Bounded local IPC framing: 4 MiB inline frame ceiling with transparent bounded
//! multi-chunk handoff up to 64 MiB total so oversized single allocations and retained multi-MiB
//! buffers are impossible on both client and daemon streams.

use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Hard upper bound for one inline wire frame or single chunk (`4 MiB`).
pub const MAX_INLINE_IPC_FRAME_BYTES: usize = 4 * 1024 * 1024;
/// Hard upper bound for one assembled logical IPC message (`64 MiB`, same as one provider stream).
pub const MAX_IPC_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// Persistent reader buffer capacity threshold above which buffers are released after a frame.
pub const MAX_RETAINED_FRAME_BUF_BYTES: usize = 256 * 1024;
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

/// Writes one JSON message as a single inline frame (`<= 4 MiB`) or bounded `<= 4 MiB` chunks
/// (up to `64 MiB` total).
pub async fn write_ipc_frame<W, T>(writer: &mut W, value: &T) -> BistreResult<()>
where
    W: AsyncWrite + Unpin,
    T: Serialize,
{
    let payload = serde_json::to_vec(value)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
    write_raw_ipc_frame(writer, &payload).await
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

/// Reads a single JSON message (inline or bounded multi-chunk) within [`IPC_FRAME_TIMEOUT`].
pub async fn read_ipc_frame<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    read_ipc_frame_within(reader, IPC_FRAME_TIMEOUT).await
}

/// [`read_ipc_frame`] with an explicit time limit for the whole message.
pub async fn read_ipc_frame_within<R, T>(reader: &mut R, limit: Duration) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    tokio::time::timeout(limit, read_ipc_frame_untimed(reader))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

/// Reads one frame of the daemon event stream with a bounded liveness timeout.
pub async fn read_ipc_frame_when_ready<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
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
    T: DeserializeOwned,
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
    T: DeserializeOwned,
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
    let text = std::str::from_utf8(&buf)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode"))?;
    serde_json::from_str::<T>(text)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn stalled_frame_timeout_oversized_inline_rejected()
    -> Result<(), Box<dyn std::error::Error>> {
        let (mut client, mut server) = tokio::io::duplex(1024);
        let declared = u32::try_from(MAX_INLINE_IPC_FRAME_BYTES)?;
        client.write_all(&declared.to_be_bytes()).await?;
        client.write_all(b"{\"partial").await?;
        let started = std::time::Instant::now();
        let res =
            read_ipc_frame_within::<_, serde_json::Value>(&mut server, Duration::from_millis(200))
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
    async fn chunked_payload_4mib_roundtrips_bounded() -> Result<(), Box<dyn std::error::Error>> {
        let payload = "x".repeat(MAX_INLINE_IPC_FRAME_BYTES + 128 * 1024);
        let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
        let expected = payload.clone();
        let writer = tokio::spawn(async move { write_ipc_frame(&mut tx, &payload).await });
        let received: String = read_ipc_frame_within(&mut rx, Duration::from_secs(5)).await?;
        writer.await??;
        assert_eq!(received.len(), expected.len());
        assert_eq!(received, expected);
        Ok(())
    }

    #[tokio::test]
    async fn persistent_reader_chunked_shrinks_buffer() -> Result<(), Box<dyn std::error::Error>> {
        let payload = "y".repeat(MAX_INLINE_IPC_FRAME_BYTES + 64 * 1024);
        let medium = "m".repeat(16 * 1024);
        let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
        let expected_len = payload.len();
        let medium_len = medium.len();
        let writer = tokio::spawn(async move {
            write_ipc_frame(&mut tx, &payload).await?;
            write_ipc_frame(&mut tx, &medium).await?;
            write_ipc_frame(&mut tx, &"small".to_owned()).await
        });
        let mut reader = crate::pool::PersistentFrameReader::default();
        let first: Option<String> = reader.read_next(&mut rx).await?;
        assert_eq!(first.as_deref().map(str::len), Some(expected_len));
        assert_eq!(
            reader.retained_capacity(),
            0,
            "retained capacity must release after oversized frame"
        );
        let second: Option<String> = reader.read_next(&mut rx).await?;
        assert_eq!(second.as_deref().map(str::len), Some(medium_len));
        assert!(
            reader.retained_capacity() >= medium_len
                && reader.retained_capacity() <= MAX_RETAINED_FRAME_BUF_BYTES,
            "buffer within MAX_RETAINED_FRAME_BUF_BYTES must be retained across frames"
        );
        let third: Option<String> = reader.read_next(&mut rx).await?;
        assert_eq!(third.as_deref(), Some("small"));
        writer.await??;
        Ok(())
    }

    #[tokio::test]
    async fn write_raw_frame_matches_inline_chunked() -> Result<(), Box<dyn std::error::Error>> {
        let inline_val = serde_json::json!({ "method": "health", "request_id": 7 });
        let inline_bytes = serde_json::to_vec(&inline_val)?;
        let mut expected_inline = Vec::new();
        let mut actual_inline = Vec::new();
        write_ipc_frame(&mut expected_inline, &inline_val).await?;
        write_raw_ipc_frame(&mut actual_inline, &inline_bytes).await?;
        assert_eq!(actual_inline, expected_inline);

        let chunked_val = "z".repeat(MAX_INLINE_IPC_FRAME_BYTES + 64 * 1024);
        let chunked_bytes = serde_json::to_vec(&chunked_val)?;
        let mut expected_chunked = Vec::new();
        let mut actual_chunked = Vec::new();
        write_ipc_frame(&mut expected_chunked, &chunked_val).await?;
        write_raw_ipc_frame(&mut actual_chunked, &chunked_bytes).await?;
        assert_eq!(actual_chunked, expected_chunked);
        Ok(())
    }

    #[tokio::test]
    async fn write_raw_frame_rejects_empty_oversized() -> Result<(), Box<dyn std::error::Error>> {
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
}

#[cfg(test)]
#[path = "framing_proptest.rs"]
mod framing_proptest;
