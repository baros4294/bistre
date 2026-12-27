//! Integration tests for `bistre-ipc-client` framing, persistent reader, and cross-process locks.

use std::time::Duration;

use bistre_ipc_client::framing::{
    MAX_INLINE_IPC_FRAME_BYTES, read_ipc_frame_within, write_ipc_frame,
};
use bistre_ipc_client::locks::{StartupLock, WriterLock};
use bistre_ipc_client::pool::PersistentFrameReader;
use bistre_protocol::{DaemonEventFrame, DaemonRpcRequest, EngineEvent, IPC_PROTOCOL_VERSION};
use tempfile::tempdir;
use tokio::io::AsyncWriteExt as _;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test]
async fn inline_chunked_frames_roundtrip_persistent() -> TestResult {
    let small = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "ping".to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    let large = DaemonEventFrame {
        protocol_version: IPC_PROTOCOL_VERSION,
        daemon_epoch: 1,
        cursor: 2,
        event: Some(EngineEvent::ThinkingDelta {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
            delta: "a".repeat(MAX_INLINE_IPC_FRAME_BYTES + 32 * 1024),
        }),
    };

    let (mut tx, mut rx) = tokio::io::duplex(256 * 1024);
    let large_clone = large.clone();
    let small_clone = small.clone();
    let writer = bistre_ipc_client::task_spawn::spawn_erased_value(async move {
        write_ipc_frame(&mut tx, &small_clone).await?;
        write_ipc_frame(&mut tx, &large_clone).await?;
        write_ipc_frame(&mut tx, &small_clone).await
    });

    let mut reader = PersistentFrameReader::default();
    let first: Option<DaemonRpcRequest> = reader.read_next(&mut rx).await?;
    assert_eq!(first, Some(small.clone()));

    let second: Option<DaemonEventFrame> = reader.read_next(&mut rx).await?;
    assert_eq!(second, Some(large));

    let third: Option<DaemonRpcRequest> = reader.read_next(&mut rx).await?;
    assert_eq!(third, Some(small));
    writer.await??;
    Ok(())
}

#[tokio::test]
async fn truncated_frame_timeout_fail_closed() -> TestResult {
    let mut short_wire = Vec::new();
    short_wire.extend_from_slice(&16_u32.to_be_bytes());
    short_wire.extend_from_slice(&[0x01, 0x00, 0x00, 0x00, 0x03]);
    let mut cursor = std::io::Cursor::new(short_wire);
    let short_err =
        read_ipc_frame_within::<_, DaemonRpcRequest>(&mut cursor, Duration::from_secs(1))
            .await
            .err()
            .ok_or("truncated frame must fail")?;
    assert_eq!(short_err.detail_code.as_deref(), Some("ipc_short_frame"));

    let (mut tx, mut rx) = tokio::io::duplex(64);
    tx.write_all(&32_u32.to_be_bytes()).await?;
    let timeout_err =
        read_ipc_frame_within::<_, DaemonRpcRequest>(&mut rx, Duration::from_millis(80))
            .await
            .err()
            .ok_or("stalled frame must time out")?;
    assert_eq!(timeout_err.detail_code.as_deref(), Some("ipc_timeout"));
    drop(tx);
    Ok(())
}

#[tokio::test]
async fn startup_writer_locks_exclusive_release_drop() -> TestResult {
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
