//! Integration tests for `bistre-ipc-client` framing, persistent reader, and cross-process locks.

use std::time::Duration;

use bistre_ipc_client::framing::{
    MAX_INLINE_IPC_FRAME_BYTES, read_ipc_frame_within, write_ipc_frame,
};
use bistre_ipc_client::locks::{StartupLock, WriterLock};
use bistre_ipc_client::pool::PersistentFrameReader;
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::io::AsyncWriteExt as _;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test]
async fn inline_and_chunked_ipc_frames_roundtrip_across_persistent_reader() -> TestResult {
    let small = json!({"method": "ping", "seq": 1});
    let large = "a".repeat(MAX_INLINE_IPC_FRAME_BYTES + 32 * 1024);

    let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
    let large_clone = large.clone();
    let small_clone = small.clone();
    let writer = tokio::spawn(async move {
        write_ipc_frame(&mut tx, &small_clone).await?;
        write_ipc_frame(&mut tx, &large_clone).await?;
        write_ipc_frame(&mut tx, &small_clone).await
    });

    let mut reader = PersistentFrameReader::default();
    let first: Option<Value> = reader.read_next(&mut rx).await?;
    assert_eq!(first, Some(small.clone()));

    let second: Option<String> = reader.read_next(&mut rx).await?;
    assert_eq!(second.as_deref().map(str::len), Some(large.len()));

    let third: Option<Value> = reader.read_next(&mut rx).await?;
    assert_eq!(third, Some(small));
    writer.await??;
    Ok(())
}

#[tokio::test]
async fn truncated_frame_and_timeout_fail_closed() -> TestResult {
    let mut short_wire = Vec::new();
    short_wire.extend_from_slice(&16_u32.to_be_bytes());
    short_wire.extend_from_slice(b"{\"a\":1}");
    let mut cursor = std::io::Cursor::new(short_wire);
    let short_err = read_ipc_frame_within::<_, Value>(&mut cursor, Duration::from_secs(1))
        .await
        .err()
        .ok_or("truncated frame must fail")?;
    assert_eq!(short_err.detail_code.as_deref(), Some("ipc_short_frame"));

    let (mut tx, mut rx) = tokio::io::duplex(64);
    tx.write_all(&32_u32.to_be_bytes()).await?;
    let timeout_err = read_ipc_frame_within::<_, Value>(&mut rx, Duration::from_millis(80))
        .await
        .err()
        .ok_or("stalled frame must time out")?;
    assert_eq!(timeout_err.detail_code.as_deref(), Some("ipc_timeout"));
    drop(tx);
    Ok(())
}

#[tokio::test]
async fn startup_and_writer_locks_enforce_exclusivity_and_release_on_drop() -> TestResult {
    let dir = tempdir()?;
    let writer_a = WriterLock::try_acquire(dir.path())?
        .ok_or("initial WriterLock acquisition must succeed")?;
    assert!(WriterLock::try_acquire(dir.path())?.is_none());
    drop(writer_a);

    let writer_b = WriterLock::try_acquire(dir.path())?
        .ok_or("WriterLock must be re-acquirable after drop")?;
    drop(writer_b);

    let startup_a = StartupLock::acquire(dir.path())?;
    drop(startup_a);

    let startup_b = StartupLock::acquire_async(dir.path().to_path_buf()).await?;
    drop(startup_b);
    Ok(())
}
