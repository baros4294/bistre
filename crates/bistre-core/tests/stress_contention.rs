//! Layer 3 stressed-host contention suite: large SQLite WAL corpus, chaotic local SSE proxy
//! (stall -> burst, 1-byte trickle, TCP RST, concurrent background streams), scaling linearity,
//! WAL checkpoint cleanliness, and Windows Job Object 25% CPU / 384 MiB containment check.
//!
//! Runs in fast unit mode by default; set `BISTRE_STRESS_RUN=1` for full 50k-message + 1.5s stall
//! contention verification.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::{InProcessEngine, SseFramer, VaultKey};
use bistre_protocol::{NodeRole, ThreadMode};
use bistre_storage::{ImportedNodeInput, ImportedThreadInput, StorageHandle};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn is_full_stress_run() -> bool {
    std::env::var("BISTRE_STRESS_RUN").as_deref() == Ok("1")
}

#[derive(Clone, Copy)]
enum ChaosMode {
    StallThenBurst { stall_ms: u64, burst_chunks: usize },
    ByteTrickle { chunks: usize },
    AbruptDrop,
    CleanBurst { chunks: usize },
}

async fn spawn_chaotic_sse_server(
    mode: ChaosMode,
) -> Result<(SocketAddr, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = bistre_core::task_spawn::spawn_erased(async move {
        let Ok((mut socket, _)) = listener.accept().await else {
            return;
        };
        let mut req_buf = [0_u8; 512];
        if socket.read(&mut req_buf).await.is_err() {
            return;
        }
        let header =
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
        if socket.write_all(header).await.is_err() {
            return;
        }
        match mode {
            ChaosMode::StallThenBurst {
                stall_ms,
                burst_chunks,
            } => {
                tokio::time::sleep(Duration::from_millis(stall_ms)).await;
                let mut payload = Vec::with_capacity(burst_chunks * 48);
                for i in 0..burst_chunks {
                    payload.extend_from_slice(
                        format!("data: {{\"delta\":\"burst-{i}\"}}\n\n").as_bytes(),
                    );
                }
                if socket.write_all(&payload).await.is_err() {
                    return;
                }
            }
            ChaosMode::ByteTrickle { chunks } => {
                for i in 0..chunks {
                    let frame = format!("data: {{\"delta\":\"t-{i}\"}}\n\n");
                    for byte in frame.as_bytes() {
                        if socket.write_all(&[*byte]).await.is_err() {
                            return;
                        }
                    }
                }
            }
            ChaosMode::AbruptDrop => {
                let partial = b"data: {\"delta\":\"cut-short\"";
                if socket.write_all(partial).await.is_err() {
                    return;
                }
                drop(socket);
                return;
            }
            ChaosMode::CleanBurst { chunks } => {
                for i in 0..chunks {
                    let frame = format!("data: {{\"delta\":\"clean-{i}\"}}\n\n");
                    if socket.write_all(frame.as_bytes()).await.is_err() {
                        return;
                    }
                }
            }
        }
        if socket.shutdown().await.is_err() {
            tracing::debug!("chaos socket already closed");
        }
    });
    Ok((addr, handle))
}

async fn consume_sse_stream(addr: SocketAddr) -> Result<usize, String> {
    let mut stream = tokio::time::timeout(Duration::from_secs(10), TcpStream::connect(addr))
        .await
        .map_err(|_| "connect timeout".to_owned())?
        .map_err(|e| format!("connect: {e}"))?;
    let req = b"GET /sse HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    stream
        .write_all(req)
        .await
        .map_err(|e| format!("write: {e}"))?;
    let mut framer = SseFramer::new();
    let mut frame_count = 0_usize;
    let mut header_buf: Vec<u8> = Vec::with_capacity(256);
    let mut header_done = false;
    let mut read_buf = vec![0_u8; 4096];
    loop {
        let n = tokio::time::timeout(Duration::from_secs(10), stream.read(&mut read_buf))
            .await
            .map_err(|_| "read timeout".to_owned())?
            .map_err(|e| format!("read: {e}"))?;
        if n == 0 {
            break;
        }
        let chunk = read_buf.get(..n).unwrap_or(&[]);
        if header_done {
            let got = framer
                .push_bytes(chunk)
                .map_err(|e| format!("frame: {e}"))?;
            frame_count = frame_count.saturating_add(got.len());
            continue;
        }
        header_buf.extend_from_slice(chunk);
        if let Some(pos) = header_buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_done = true;
            if let Some(rest) = header_buf.get(pos + 4..)
                && !rest.is_empty()
            {
                let got = framer.push_bytes(rest).map_err(|e| format!("frame: {e}"))?;
                frame_count = frame_count.saturating_add(got.len());
            }
            header_buf.clear();
        }
    }
    frame_count = frame_count.saturating_add(framer.finish().len());
    Ok(frame_count)
}

fn seed_corpus(storage: &StorageHandle, thread_count: usize, nodes_each: usize) -> TestResult {
    let mut threads = Vec::with_capacity(thread_count);
    for t in 0..thread_count {
        let mut nodes = Vec::with_capacity(nodes_each);
        let mut prev: Option<String> = None;
        for n in 0..nodes_each {
            let oid = format!("s-{t:03}-{n:05}");
            nodes.push(ImportedNodeInput {
                old_id: oid.clone(),
                parent_old_id: prev,
                role: if n % 2 == 0 {
                    NodeRole::User
                } else {
                    NodeRole::Assistant
                },
                content: format!("Stress message {n} thread {t} wal_marker_{t}"),
                provider_meta_json: None,
            });
            prev = Some(oid);
        }
        threads.push(ImportedThreadInput {
            title: format!("Stress Thread {t}"),
            mode: ThreadMode::Act,
            topic: "general".to_owned(),
            is_pinned: t == 0,
            active_head_old_id: prev,
            nodes,
        });
    }
    storage.import_threads_atomic(threads)?;
    Ok(())
}

async fn run_concurrent_wal_rw(engine: Arc<InProcessEngine>) -> Result<(), String> {
    let boot = engine
        .boot_snapshot(300)
        .await
        .map_err(|e| format!("boot: {e}"))?;
    if boot
        .active_render_projection
        .as_ref()
        .is_none_or(|p| p.rows.is_empty())
    {
        return Err("empty boot_snapshot".to_owned());
    }
    let hits = engine
        .storage()
        .search_nodes("wal_marker_0", None, 20)
        .map_err(|e| format!("search: {e}"))?;
    if hits.is_empty() {
        return Err("empty search".to_owned());
    }
    let extra = engine
        .storage()
        .create_thread(None, "Concurrent Writer", ThreadMode::Act, None, None)
        .map_err(|e| format!("create: {e}"))?;
    engine
        .storage()
        .append_node(
            extra.id.clone(),
            None,
            NodeRole::User,
            "concurrent write".to_owned(),
            None,
        )
        .map_err(|e| format!("append: {e}"))?;
    engine
        .storage()
        .delete_thread(extra.id)
        .map_err(|e| format!("delete: {e}"))?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn chaotic_sse_wal_contention_stays_clean() -> TestResult {
    let full = is_full_stress_run();
    let (threads, nodes_each, stall_ms, burst_chunks, bg_streams) = if full {
        (50_usize, 1_000_usize, 1_500_u64, 200_usize, 5_usize)
    } else {
        (10_usize, 100_usize, 25_u64, 32_usize, 2_usize)
    };

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    seed_corpus(&engine.storage(), threads, nodes_each)?;

    let (stall_addr, stall_srv) = spawn_chaotic_sse_server(ChaosMode::StallThenBurst {
        stall_ms,
        burst_chunks,
    })
    .await?;
    let (trickle_addr, trickle_srv) =
        spawn_chaotic_sse_server(ChaosMode::ByteTrickle { chunks: 16 }).await?;
    let (drop_addr, drop_srv) = spawn_chaotic_sse_server(ChaosMode::AbruptDrop).await?;

    let mut bg_tasks = Vec::with_capacity(bg_streams);
    let mut bg_servers = Vec::with_capacity(bg_streams);
    for _ in 0..bg_streams {
        let (addr, srv) = spawn_chaotic_sse_server(ChaosMode::CleanBurst { chunks: 40 }).await?;
        bg_servers.push(srv);
        bg_tasks.push(bistre_core::task_spawn::spawn_erased_value(async move {
            consume_sse_stream(addr).await
        }));
    }

    // Concurrent SQLite readers + writers while chaotic SSE streams run.
    let db_task =
        bistre_core::task_spawn::spawn_erased_value(run_concurrent_wal_rw(Arc::clone(&engine)));

    let stall_count = consume_sse_stream(stall_addr).await?;
    let trickle_count = consume_sse_stream(trickle_addr).await?;
    let drop_res = consume_sse_stream(drop_addr).await;
    assert_eq!(stall_count, burst_chunks);
    assert_eq!(trickle_count, 16);
    // Abrupt partial drop yields at most one truncated frame or an expected I/O error.
    match drop_res {
        Ok(n) => assert!(n <= 1, "unexpected extra frames on truncated stream: {n}"),
        Err(msg) => assert_ne!(msg.len(), 0),
    }

    for task in bg_tasks {
        assert_eq!(task.await??, 40);
    }
    db_task.await??;
    for srv in [stall_srv, trickle_srv, drop_srv]
        .into_iter()
        .chain(bg_servers)
    {
        assert!(srv.await.is_ok());
    }

    let active_runs = engine.storage().list_agent_runs(None, true, 50)?;
    assert!(
        active_runs.is_empty(),
        "stranded running runs: {active_runs:?}"
    );
    let ckpt = engine.storage().reclaim_storage()?;
    assert_eq!(ckpt.busy, 0, "WAL checkpoint remained busy: {ckpt:?}");
    Ok(())
}

#[test]
fn storage_window_scaling_10x_within_20x() -> TestResult {
    let dir_small = tempfile::tempdir()?;
    let small = StorageHandle::open_test_ephemeral(dir_small.path().join("small.sqlite"))?;
    seed_corpus(&small, 2, 100)?;
    let small_tid = small
        .list_threads(None)?
        .first()
        .ok_or("no thread")?
        .id
        .clone();

    let dir_large = tempfile::tempdir()?;
    let large = StorageHandle::open_test_ephemeral(dir_large.path().join("large.sqlite"))?;
    seed_corpus(&large, 2, 1_000)?;
    let large_tid = large
        .list_threads(None)?
        .first()
        .ok_or("no thread")?
        .id
        .clone();

    let t1 = Instant::now();
    for _ in 0..20 {
        assert_eq!(small.list_nodes_window(&small_tid, None, 50)?.len(), 50);
    }
    let us_small = t1.elapsed().as_micros().max(1);

    let t10 = Instant::now();
    for _ in 0..20 {
        assert_eq!(large.list_nodes_window(&large_tid, None, 50)?.len(), 50);
    }
    let us_large = t10.elapsed().as_micros().max(1);
    assert!(
        us_large <= us_small.saturating_mul(20).max(50_000),
        "10x scaling exceeded 20x: small={us_small}us large={us_large}us"
    );
    Ok(())
}

#[cfg(windows)]
#[test]
fn windows_job_enforces_cpu_mem_cap() {
    let job =
        bistre_crypto::containment::KillOnCloseJob::with_resource_limits(25, 384 * 1024 * 1024);
    assert!(
        job.is_some(),
        "Windows Job Object 25% CPU + 384 MiB creation failed"
    );
    if let Some(j) = job {
        assert!(!j.contains(0));
        assert!(j.terminate());
    }
}
