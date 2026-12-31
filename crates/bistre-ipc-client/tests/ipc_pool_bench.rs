//! Deterministic benchmark for `IpcMuxPool::call` on inline (1 KiB) and chunked (8 MiB) payloads.
//!
//! Run in release mode for empirical measurements:
//! `cargo test --release -p bistre-ipc-client --test ipc_pool_bench -- --nocapture --test-threads=1`

#[cfg(unix)]
mod unix_bench {
    use std::io::Write as _;
    use std::time::{Duration, Instant};

    use bistre_ipc_client::client::{
        IPC_MUX_OPEN, prepare_unix_socket_dir, read_ipc_frame, write_ipc_frame,
    };
    use bistre_ipc_client::pool::IpcMuxPool;
    use bistre_ipc_client::relaunch::RelaunchCoordinator;
    use bistre_protocol::{DaemonRpcRequest, DaemonRpcResponse, IPC_PROTOCOL_VERSION};
    use tokio::io::AsyncReadExt as _;
    use tokio::net::UnixListener;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn emit_line(msg: &str) {
        let mut out = std::io::stdout().lock();
        if writeln!(out, "{msg}").is_err() {
            tracing::debug!("ipc_pool_bench stdout closed");
        }
    }

    fn iters(release_n: usize, debug_n: usize) -> usize {
        if cfg!(debug_assertions) {
            debug_n
        } else {
            release_n
        }
    }

    fn percentile_us(samples: &[u128], pct: usize) -> f64 {
        if samples.is_empty() {
            return 0.0;
        }
        let mut sorted = samples.to_vec();
        sorted.sort_unstable();
        let idx = sorted.len().saturating_sub(1).saturating_mul(pct) / 100;
        let val = sorted.get(idx).copied().unwrap_or(0);
        f64::from(u32::try_from(val).unwrap_or(u32::MAX)) / 1000.0
    }

    fn read_vm_hwm_kib() -> Option<u64> {
        let Ok(status) = bistre_protocol::read_bounded_to_string(
            std::path::Path::new("/proc/self/status"),
            16 * 1024 * 1024,
        ) else {
            return None;
        };
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("VmHWM:")
                && let Some(token) = rest.split_whitespace().next()
                && let Ok(val) = token.parse::<u64>()
            {
                return Some(val);
            }
        }
        None
    }

    async fn drain_one_raw_frame(stream: &mut tokio::net::UnixStream) -> Result<usize, ()> {
        const CHUNKED_FLAG: u32 = 0x8000_0000;
        const FINAL_FLAG: u32 = 0x4000_0000;
        const LEN_MASK: u32 = 0x3FFF_FFFF;

        let mut total = 0_usize;
        let mut scratch = vec![0_u8; 64 * 1024];
        loop {
            let mut hdr = [0_u8; 4];
            if stream.read_exact(&mut hdr).await.is_err() {
                return Err(());
            }
            let raw = u32::from_be_bytes(hdr);
            let chunked = (raw & CHUNKED_FLAG) != 0;
            let is_final = !chunked || (raw & FINAL_FLAG) != 0;
            let mut remaining = usize::try_from(raw & LEN_MASK).map_err(|_| ())?;
            total = total.saturating_add(remaining);
            while remaining > 0 {
                let to_read = remaining.min(scratch.len());
                let slice = scratch.get_mut(..to_read).ok_or(())?;
                if stream.read_exact(slice).await.is_err() {
                    return Err(());
                }
                remaining = remaining.saturating_sub(to_read);
            }
            if is_final {
                return Ok(total);
            }
        }
    }

    fn spawn_fast_mux_server(
        endpoint: &str,
    ) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
        prepare_unix_socket_dir(endpoint)?;
        let listener = UnixListener::bind(endpoint)?;
        Ok(bistre_ipc_client::task_spawn::spawn_erased(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            if open_req.method != IPC_MUX_OPEN {
                return;
            }
            let ack = DaemonRpcResponse::ok_json(open_req.request_id, Box::default());
            if write_ipc_frame(&mut stream, &ack).await.is_err() {
                return;
            }
            let mut next_id = 1_u64;
            let mut scratch = Vec::new();
            while drain_one_raw_frame(&mut stream).await.is_ok() {
                let resp = DaemonRpcResponse::ok_json(next_id, Box::default());
                if bistre_ipc_client::client::write_ipc_frame_with_buf(
                    &mut stream,
                    &resp,
                    &mut scratch,
                )
                .await
                .is_err()
                {
                    break;
                }
                next_id = next_id.saturating_add(1);
            }
        }))
    }

    async fn run_pool_bench(name: &str, payload_bytes: usize, count: usize) -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/bench.sock", dir.path().display());
        let server = spawn_fast_mux_server(&endpoint)?;

        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let data = "a".repeat(payload_bytes);

        // Warm up the persistent mux connection before timing.
        let warmup = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 1,
            method: "bench_warmup".to_owned(),
            params: serde_json::value::RawValue::from_string(r#"{"data":"ok"}"#.to_owned())?,
            binary_body: None,
        };
        let warmup_resp = pool
            .call(warmup, Duration::from_secs(10), &coordinator, None, None)
            .await
            .map_err(|e| format!("warmup call failed: {e:?}"))?;
        assert!(warmup_resp.error.is_none());

        let mut call_us = Vec::with_capacity(count);
        for i in 0..count {
            let req = DaemonRpcRequest {
                protocol_version: IPC_PROTOCOL_VERSION,
                request_id: u64::try_from(i + 2)?,
                method: "bench_payload".to_owned(),
                params: serde_json::value::to_raw_value(&serde_json::json!({ "blob": data }))?,
                binary_body: None,
            };
            let t0 = Instant::now();
            let resp = pool
                .call(req, Duration::from_secs(30), &coordinator, None, None)
                .await
                .map_err(|e| format!("bench call failed: {e:?}"))?;
            call_us.push(t0.elapsed().as_micros());
            assert!(resp.error.is_none());
        }

        let p50 = percentile_us(&call_us, 50);
        let p95 = percentile_us(&call_us, 95);
        let total_ms =
            f64::from(u32::try_from(call_us.iter().copied().sum::<u128>()).unwrap_or(u32::MAX))
                / 1000.0;
        let hwm = read_vm_hwm_kib().unwrap_or(0);
        emit_line(&format!(
            "[IPC_BENCH] {name}: p50={p50:.3}ms p95={p95:.3}ms total={total_ms:.3}ms vm_hwm_kib={hwm} (n={count})"
        ));

        pool.close_now();
        drop(pool);
        server.abort();
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "benchmark; run explicitly with --ignored"]
    async fn bench_ipc_mux_1kib_startup_rpc() -> TestResult {
        run_pool_bench("ipc_mux_1kib", 1024, iters(500, 10)).await
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "benchmark; run explicitly with --ignored"]
    async fn bench_ipc_mux_8mib_chunked_rpc() -> TestResult {
        run_pool_bench("ipc_mux_8mib", 8 * 1024 * 1024, iters(20, 2)).await
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "benchmark; run explicitly with --ignored"]
    async fn bench_ipc_mux_raw_json_vs_value_300_threads() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/raw_vs_val.sock", dir.path().display());
        prepare_unix_socket_dir(&endpoint)?;
        let listener = UnixListener::bind(&endpoint)?;

        let threads: Vec<serde_json::Value> = (0..300_u32)
            .map(|i| {
                serde_json::json!({
                    "id": format!("thread-{i:04}"),
                    "title": format!("Synthetic conversation title {i:03}"),
                    "mode": "act",
                    "updated_at_ms": 1_700_000_000_000_i64 + i64::from(i),
                    "pinned": i % 10 == 0,
                })
            })
            .collect();
        let resp_payload = serde_json::value::to_raw_value(&serde_json::Value::Array(threads))?;
        let server_payload = resp_payload.clone();
        let server = bistre_ipc_client::task_spawn::spawn_erased(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let ack = DaemonRpcResponse::ok_json(open_req.request_id, Box::default());
            if write_ipc_frame(&mut stream, &ack).await.is_err() {
                return;
            }
            let mut next_id = 1_u64;
            let mut scratch = Vec::new();
            while drain_one_raw_frame(&mut stream).await.is_ok() {
                let resp = DaemonRpcResponse::ok_json(next_id, server_payload.clone());
                if bistre_ipc_client::client::write_ipc_frame_with_buf(
                    &mut stream,
                    &resp,
                    &mut scratch,
                )
                .await
                .is_err()
                {
                    break;
                }
                next_id = next_id.saturating_add(1);
            }
        });

        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let count = iters(200, 10);
        let mut next_id = 1_u64;

        let mut value_us = Vec::with_capacity(count);
        for _ in 0..count {
            let id = next_id;
            next_id += 1;
            let t0 = Instant::now();
            let params = serde_json::value::RawValue::from_string("[]".to_owned())?;
            let req = DaemonRpcRequest {
                protocol_version: IPC_PROTOCOL_VERSION,
                request_id: id,
                method: "list_threads".to_owned(),
                params,
                binary_body: None,
            };
            let resp = pool
                .call(req, Duration::from_secs(10), &coordinator, None, None)
                .await
                .map_err(|e| format!("value call failed: {e:?}"))?;
            let encoded = serde_json::to_string(&resp.payload)?;
            value_us.push(t0.elapsed().as_micros());
            assert!(encoded.len() > 10_000);
        }

        let mut raw_us = Vec::with_capacity(count);
        for _ in 0..count {
            let id = next_id;
            next_id += 1;
            let t0 = Instant::now();
            let resp = pool
                .call_raw_json(
                    id,
                    "list_threads",
                    "[]",
                    Duration::from_secs(10),
                    &coordinator,
                    None,
                    None,
                )
                .await
                .map_err(|e| format!("raw_json call failed: {e:?}"))?;
            let encoded = resp.binary_payload.map_or_else(
                || resp.payload.get().as_bytes().to_vec(),
                |b| b.into_bytes(),
            );
            raw_us.push(t0.elapsed().as_micros());
            assert!(encoded.len() > 10_000);
        }

        emit_line(&format!(
            "[IPC_BENCH] 300_threads value_dom: p50={:.3}ms p95={:.3}ms | raw_json: p50={:.3}ms p95={:.3}ms (n={count})",
            percentile_us(&value_us, 50),
            percentile_us(&value_us, 95),
            percentile_us(&raw_us, 50),
            percentile_us(&raw_us, 95),
        ));

        pool.close_now();
        server.abort();
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "benchmark; run explicitly with --ignored"]
    async fn bench_binary_streaming_history_wire() -> TestResult {
        use bistre_ipc_client::client::write_ipc_frame_with_buf;
        use bistre_ipc_client::pool::PersistentFrameReader;
        use bistre_protocol::{
            BinaryIpcFrame, BinaryRpcPayload, DaemonEventFrame, EngineEvent, StreamChunk,
            StreamingEventRing, ThreadMode, ThreadSummary,
        };

        let frame_count = iters(1_000, 50);
        let mut json_wire_bytes = 0_usize;
        let mut bin_wire_bytes = 0_usize;
        let mut scratch = Vec::new();
        for i in 0..frame_count {
            let ev = if i % 2 == 0 {
                EngineEvent::DeltaBatch {
                    thread_id: "0194b3e0-1111-7000-8000-000000000001".to_owned(),
                    chunks: vec![StreamChunk {
                        node_id: "0194b3e0-2222-7000-8000-000000000002".to_owned(),
                        text_delta: "token ".to_owned(),
                    }],
                }
            } else {
                EngineEvent::ThinkingDelta {
                    thread_id: "0194b3e0-1111-7000-8000-000000000001".to_owned(),
                    node_id: "0194b3e0-2222-7000-8000-000000000002".to_owned(),
                    delta: "step ".to_owned(),
                }
            };
            let frame = DaemonEventFrame {
                protocol_version: IPC_PROTOCOL_VERSION,
                daemon_epoch: 1,
                cursor: u64::try_from(i + 1)?,
                event: Some(ev),
            };
            json_wire_bytes += serde_json::to_vec(&frame)?.len();
            scratch.clear();
            frame.encode_binary(&mut scratch)?;
            bin_wire_bytes += scratch.len();
        }

        // Measure end-to-end streaming over Unix socket with reusable writer + persistent reader.
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/stream_bench.sock", dir.path().display());
        prepare_unix_socket_dir(&endpoint)?;
        let listener = UnixListener::bind(&endpoint)?;
        let tx_count = frame_count;
        let server = bistre_ipc_client::task_spawn::spawn_erased(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let mut ring = StreamingEventRing::new(256, 512 * 1024);
            let mut write_buf = Vec::new();
            for i in 0..tx_count {
                let _outcome = ring.push(EngineEvent::DeltaBatch {
                    thread_id: "0194b3e0-1111-7000-8000-000000000001".to_owned(),
                    chunks: vec![StreamChunk {
                        node_id: "0194b3e0-2222-7000-8000-000000000002".to_owned(),
                        text_delta: "token ".to_owned(),
                    }],
                });
                if (i + 1) % 8 == 0 || i + 1 == tx_count {
                    while let Some(event) = ring.pop_front() {
                        let frame = DaemonEventFrame {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            daemon_epoch: 1,
                            cursor: u64::try_from(i + 1).unwrap_or(1),
                            event: Some(event),
                        };
                        if write_ipc_frame_with_buf(&mut stream, &frame, &mut write_buf)
                            .await
                            .is_err()
                        {
                            return;
                        }
                    }
                }
            }
        });
        let mut client = tokio::net::UnixStream::connect(&endpoint).await?;
        let mut reader = PersistentFrameReader::default();
        let t0 = Instant::now();
        let mut recv_frames = 0_usize;
        let mut recv_bytes = 0_usize;
        while let Some(frame) = reader.read_next::<_, DaemonEventFrame>(&mut client).await? {
            recv_frames += 1;
            if let Some(EngineEvent::DeltaBatch { chunks, .. }) = frame.event {
                for chunk in chunks {
                    recv_bytes += chunk.text_delta.len();
                }
            }
        }
        let stream_ms = t0.elapsed().as_secs_f64() * 1000.0;
        server.await?;
        assert_eq!(recv_bytes, frame_count * "token ".len());

        // Compare binary vs JSON wire bytes for 300 ThreadSummary records.
        let threads: Vec<ThreadSummary> = (0..300_u32)
            .map(|i| ThreadSummary {
                id: format!("thread-{i:04}"),
                workspace_id: "ws-default".to_owned(),
                title: format!("Synthetic conversation title {i:03}"),
                mode: ThreadMode::Act,
                topic: String::new(),
                assistant_id: "assistant-default".to_owned(),
                is_pinned: i % 10 == 0,
                active_head_node_id: None,
                provider_id_override: None,
                model_id_override: None,
                system_prompt_override: None,
                temperature_milli: None,
                max_output_tokens: None,
                top_p_milli: None,
                created_at_ms: 1_700_000_000_000_i64,
                updated_at_ms: 1_700_000_000_000_i64 + i64::from(i),
            })
            .collect();
        let json_threads_bytes = serde_json::to_vec(&threads)?.len();
        let mut threads_bytes = Vec::new();
        bistre_protocol::encode_thread_summaries(&threads, &mut threads_bytes)?;
        let bin_resp =
            DaemonRpcResponse::ok_binary(1, BinaryRpcPayload::ThreadsBytes(threads_bytes));
        scratch.clear();
        bin_resp.encode_binary(&mut scratch)?;
        let bin_threads_bytes = scratch.len();

        emit_line(&format!(
            "[IPC_BENCH] binary_streaming: json_bytes={json_wire_bytes} bin_bytes={bin_wire_bytes} coalesced_frames={recv_frames}/{frame_count} stream_ms={stream_ms:.3}ms | threads_300: json_bytes={json_threads_bytes} bin_bytes={bin_threads_bytes}"
        ));
        Ok(())
    }
}
