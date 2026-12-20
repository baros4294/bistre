//! Deterministic release benchmark suite printing p50/p95 timings across IPC mux RPC,
//! SQLite fork/delete/FTS5, SSE framing, offline BPE tokenization, markdown grounding,
//! context compaction scaling, and `boot_snapshot(300)`.
//!
//! Run in release mode for empirical baselines:
//! `cargo test --release -p bistre-core --test perf_benchmarks -- --nocapture`

use std::io::Write as _;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::daemon_serve::{AttachedApps, serve_ipc_connection_with_shutdown};
use bistre_core::ipc_client::daemon_ipc_endpoint;
use bistre_core::{
    InProcessEngine, SseFramer, StreamState, VaultKey, bench_count_tokens,
    compact_tool_outputs_with_policy, extract_markdown_link_sources, project_effective_history,
};
use bistre_ipc_client::pool::IpcMuxPool;
use bistre_ipc_client::relaunch::RelaunchCoordinator;
use bistre_protocol::{
    DaemonRpcRequest, IPC_PROTOCOL_VERSION, NodeRecord, NodeRole, ProviderDialect, ThreadMode,
};
use bistre_storage::{ImportedNodeInput, ImportedThreadInput, StorageHandle};
use tokio::sync::watch;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn emit_line(msg: &str) {
    let mut out = std::io::stdout().lock();
    if writeln!(out, "{msg}").is_err() {
        tracing::debug!("perf_benchmarks stdout closed");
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

fn report_ms(name: &str, samples_us: &[u128]) {
    let p50 = percentile_us(samples_us, 50);
    let p95 = percentile_us(samples_us, 95);
    emit_line(&format!(
        "[PERF_BENCH] {name}: p50={p50:.3}ms p95={p95:.3}ms (n={})",
        samples_us.len()
    ));
}

fn iters(release_n: usize, debug_n: usize) -> usize {
    if cfg!(debug_assertions) {
        debug_n
    } else {
        release_n
    }
}

fn build_imported_thread(title: &str, count: usize, prefix: &str) -> ImportedThreadInput {
    let mut nodes = Vec::with_capacity(count);
    let mut prev: Option<String> = None;
    for i in 0..count {
        let oid = format!("{prefix}-n-{i:04}");
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        nodes.push(ImportedNodeInput {
            old_id: oid.clone(),
            parent_old_id: prev,
            role,
            content: format!(
                "Turn {i} in {title}: rust sqlite wal_checkpoint sepia folio 日本語インデックス needle_token_{i}."
            ),
            provider_meta_json: None,
        });
        prev = Some(oid);
    }
    ImportedThreadInput {
        title: title.to_owned(),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: prev,
        nodes,
    }
}

#[test]
fn bench_sqlite_fork_delete_and_fts5() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bench.sqlite"))?;
    let mut batch = Vec::with_capacity(12);
    for t in 0..12_usize {
        batch.push(build_imported_thread(
            &format!("Bench {t}"),
            40,
            &format!("b{t}"),
        ));
    }
    storage.import_threads_atomic(batch)?;
    let threads = storage.list_threads(None)?;
    let src_tid = threads.first().ok_or("missing seeded thread")?.id.clone();
    let src_leaf = storage
        .list_nodes(&src_tid)?
        .last()
        .ok_or("missing seeded leaf")?
        .id
        .clone();

    let n_mut = iters(15, 3);
    let mut fork_us = Vec::with_capacity(n_mut);
    let mut del_us = Vec::with_capacity(n_mut);
    for _ in 0..n_mut {
        let t0 = Instant::now();
        let forked = storage.fork_thread(&src_tid, &src_leaf, &[])?;
        fork_us.push(t0.elapsed().as_micros());
        let t1 = Instant::now();
        storage.delete_thread(forked.id)?;
        del_us.push(t1.elapsed().as_micros());
    }
    report_ms("fork_thread_40", &fork_us);
    report_ms("delete_thread_40", &del_us);

    let n_fts = iters(40, 5);
    let mut word_us = Vec::with_capacity(n_fts);
    let mut tri_us = Vec::with_capacity(n_fts);
    for _ in 0..n_fts {
        let t0 = Instant::now();
        let hits = storage.search_nodes("wal_checkpoint sepia", None, 20)?;
        word_us.push(t0.elapsed().as_micros());
        assert_ne!(hits.len(), 0);

        let t1 = Instant::now();
        let tri = storage.search_nodes("日本語インデックス", None, 20)?;
        tri_us.push(t1.elapsed().as_micros());
        assert_ne!(tri.len(), 0);
    }
    report_ms("fts5_word", &word_us);
    report_ms("fts5_trigram", &tri_us);
    assert_eq!(fork_us.len(), n_mut);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bench_ipc_mux_rpc_and_boot_snapshot_300() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    engine
        .storage()
        .import_threads_atomic(vec![build_imported_thread("Active 300", 300, "bs")])?;

    let n_boot = iters(25, 4);
    let mut boot_us = Vec::with_capacity(n_boot);
    for _ in 0..n_boot {
        let t0 = Instant::now();
        let snap = engine.boot_snapshot(300).await?;
        boot_us.push(t0.elapsed().as_micros());
        assert_eq!(snap.active_nodes.len(), 300);
    }
    report_ms("boot_snapshot_300", &boot_us);

    let endpoint = daemon_ipc_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let (stop_tx, stop_rx) = watch::channel(false);
    let srv_eng = Arc::clone(&engine);
    let srv_ep = endpoint.clone();
    let srv_apps = Arc::clone(&apps);
    let server_task = spawn_local_ipc_once(srv_eng, srv_ep, srv_apps, stop_rx);
    tokio::time::sleep(Duration::from_millis(25)).await;

    let pool = IpcMuxPool::new(endpoint);
    let coord = RelaunchCoordinator::default();
    let n_rpc = iters(50, 8);
    let mut rpc_us = Vec::with_capacity(n_rpc);
    for idx in 1..=n_rpc {
        let req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: u64::try_from(idx).unwrap_or(1),
            method: "health".to_owned(),
            params: serde_json::Value::Null,
        };
        let t0 = Instant::now();
        let resp = pool
            .call(req, Duration::from_secs(5), &coord, None, None)
            .await
            .map_err(|_| "ipc mux call failed")?;
        rpc_us.push(t0.elapsed().as_micros());
        assert!(resp.error.is_none());
    }
    report_ms("ipc_mux_rpc_health", &rpc_us);
    stop_tx.send_replace(true);
    drop(pool);
    if tokio::time::timeout(Duration::from_secs(2), server_task)
        .await
        .is_err()
    {
        tracing::debug!("bench IPC server task timed out on stop");
    }
    Ok(())
}

fn spawn_local_ipc_once(
    engine: Arc<InProcessEngine>,
    endpoint: String,
    apps: Arc<AttachedApps>,
    stop_rx: watch::Receiver<bool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        #[cfg(windows)]
        {
            use tokio::net::windows::named_pipe::ServerOptions;
            let mut opts = ServerOptions::new();
            opts.first_pipe_instance(true);
            if let Ok(server) = opts.create(&endpoint)
                && server.connect().await.is_ok()
            {
                serve_ipc_connection_with_shutdown(
                    engine.as_ref(),
                    server,
                    &apps,
                    None,
                    Some(stop_rx),
                )
                .await;
            }
        }
        #[cfg(unix)]
        {
            if bistre_core::ipc_client::prepare_unix_socket_dir(&endpoint).is_ok()
                && let Ok(listener) = tokio::net::UnixListener::bind(&endpoint)
                && let Ok((stream, _)) = listener.accept().await
            {
                serve_ipc_connection_with_shutdown(
                    engine.as_ref(),
                    stream,
                    &apps,
                    None,
                    Some(stop_rx),
                )
                .await;
            }
        }
    })
}

fn run_sse_dialect_bench(
    name: &str,
    dialect: ProviderDialect,
    slices: &[&[u8]],
    n_sse: usize,
) -> TestResult {
    let mut samples_us = Vec::with_capacity(n_sse);
    for _ in 0..n_sse {
        let mut framer = SseFramer::new();
        let mut state = StreamState::default();
        let mut frame_count = 0_usize;
        let mut delta_bytes = 0_usize;
        let mut on_delta = |s: &str| delta_bytes = delta_bytes.saturating_add(s.len());
        let mut on_thinking = |_: &str| {};
        let t0 = Instant::now();
        for chunk in slices {
            for payload in framer.push_bytes(chunk)? {
                frame_count = frame_count.saturating_add(1);
                state.handle_payload(dialect, &payload, &mut on_delta, &mut on_thinking);
            }
        }
        for payload in framer.finish() {
            frame_count = frame_count.saturating_add(1);
            state.handle_payload(dialect, &payload, &mut on_delta, &mut on_thinking);
        }
        state.finalize(dialect);
        samples_us.push(t0.elapsed().as_micros());
        assert_eq!(frame_count, 1_000);
        assert_eq!(delta_bytes, 1_000 * "sepia ink token ".len());
    }
    report_ms(name, &samples_us);
    Ok(())
}

#[test]
fn bench_sse_and_tokenizer() -> TestResult {
    let n_sse = iters(30, 4);
    let sse_chunk = b"data: {\"choices\":[{\"delta\":{\"content\":\"sepia ink token \"}}]}\n\n";
    let mut sse_us = Vec::with_capacity(n_sse);
    for _ in 0..n_sse {
        let mut framer = SseFramer::new();
        let t0 = Instant::now();
        let mut frame_count = 0_usize;
        for _ in 0..1_000 {
            frame_count = frame_count.saturating_add(framer.push_bytes(sse_chunk)?.len());
        }
        frame_count = frame_count.saturating_add(framer.finish().len());
        sse_us.push(t0.elapsed().as_micros());
        assert_eq!(frame_count, 1_000);
    }
    report_ms("sse_1000_deltas", &sse_us);

    let openai_chunks: Vec<String> = (1..=1_000_u64)
        .map(|seq| {
            format!(
                "data: {{\"type\":\"response.output_text.delta\",\"sequence_number\":{seq},\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"sepia ink token \"}}\n\n"
            )
        })
        .collect();
    let openai_slices: Vec<&[u8]> = openai_chunks.iter().map(String::as_bytes).collect();
    let anthropic_chunk =
        b"data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"sepia ink token \"}}\n\n";
    let anthropic_slices: Vec<&[u8]> = vec![anthropic_chunk.as_slice(); 1_000];
    let gemini_chunks: Vec<String> = (1..=1_000_u64)
        .map(|seq| {
            format!(
                "data: {{\"event_type\":\"step.delta\",\"event_id\":\"ev_{seq}\",\"index\":0,\"delta\":{{\"type\":\"text\",\"text\":\"sepia ink token \"}}}}\n\n"
            )
        })
        .collect();
    let gemini_slices: Vec<&[u8]> = gemini_chunks.iter().map(String::as_bytes).collect();
    let custom_slices: Vec<&[u8]> = vec![sse_chunk.as_slice(); 1_000];

    for (name, dialect, slices) in [
        (
            "sse_stream_openai_1000",
            ProviderDialect::OpenAi,
            openai_slices.as_slice(),
        ),
        (
            "sse_stream_anthropic_1000",
            ProviderDialect::Anthropic,
            anthropic_slices.as_slice(),
        ),
        (
            "sse_stream_gemini_1000",
            ProviderDialect::GoogleGemini,
            gemini_slices.as_slice(),
        ),
        (
            "sse_stream_custom_openai_1000",
            ProviderDialect::CustomOpenAi,
            custom_slices.as_slice(),
        ),
    ] {
        run_sse_dialect_bench(name, dialect, slices, n_sse)?;
    }

    let tok_text = "fn tokenize_sample(x: usize) -> usize { x.saturating_add(1) }\n".repeat(40);
    let t_cold = Instant::now();
    let cold_toks = bench_count_tokens(&tok_text);
    let cold_us = t_cold.elapsed().as_micros();
    emit_line(&format!(
        "[PERF_BENCH] tiktoken_cold_init: {:.3}ms (tokens={cold_toks})",
        f64::from(u32::try_from(cold_us).unwrap_or(u32::MAX)) / 1000.0
    ));
    let mut warm_us = Vec::with_capacity(iters(40, 6));
    for _ in 0..iters(40, 6) {
        let t0 = Instant::now();
        assert_eq!(bench_count_tokens(&tok_text), cold_toks);
        warm_us.push(t0.elapsed().as_micros());
    }
    report_ms("tiktoken_warm_cached", &warm_us);
    Ok(())
}

#[test]
fn bench_grounding_and_compaction_scaling() {
    let three_links =
        "See [A](https://example.org/a), [B](https://example.org/b), [C](https://example.org/c).";
    let t_3 = Instant::now();
    let sources = extract_markdown_link_sources(three_links);
    let three_us = t_3.elapsed().as_micros();
    assert_eq!(sources.len(), 3);
    let benign_64k = "Plain folio prose without markdown link punctuation. ".repeat(1_250);
    let t_base = Instant::now();
    let _base_s = extract_markdown_link_sources(&benign_64k);
    let base_us = t_base.elapsed().as_micros().max(1);
    let families: [String; 8] = [
        "[".repeat(65_536),
        "](".repeat(32_768),
        "[a](".repeat(16_384),
        "https://example.org/".repeat(3_276),
        "\\[[(".repeat(16_384),
        format!("[{}]({})", "x".repeat(32_000), "(".repeat(32_000)),
        "((([[[]]]))".repeat(5_950),
        "日本語[link](not-a-url) ".repeat(2_200),
    ];
    let mut max_adv_us = 0_u128;
    for fam in &families {
        let t0 = Instant::now();
        let found = extract_markdown_link_sources(fam);
        let elapsed = t0.elapsed().as_micros();
        max_adv_us = max_adv_us.max(elapsed);
        assert!(found.len() <= 64);
    }
    let ratio = f64::from(u32::try_from(max_adv_us).unwrap_or(u32::MAX))
        / f64::from(u32::try_from(base_us.max(200)).unwrap_or(u32::MAX));
    emit_line(&format!(
        "[PERF_BENCH] grounding: 3_link={three_us}us base64k={base_us}us max_adv64k={max_adv_us}us ratio={ratio:.2}x"
    ));
    assert!(
        ratio <= 5.0 || max_adv_us < 10_000,
        "adversarial ratio={ratio:.2}x max={max_adv_us}us"
    );

    let build_turns = |n: usize| -> Vec<NodeRecord> {
        (0..n)
            .map(|i| NodeRecord {
                id: format!("c-{i:04}"),
                thread_id: "t-comp".to_owned(),
                parent_id: i.checked_sub(1).map(|p| format!("c-{p:04}")),
                role: match i % 3 {
                    0 => NodeRole::User,
                    1 => NodeRole::Assistant,
                    _ => NodeRole::Tool,
                },
                content: format!("Payload line #{i} {}", "data ".repeat(24)),
                provider_meta_json: None,
                created_at_ms: i64::try_from(i).unwrap_or(0),
            })
            .collect()
    };
    let h200 = build_turns(200);
    let h1600 = build_turns(1_600);
    let t200 = Instant::now();
    let out200 = compact_tool_outputs_with_policy(
        &project_effective_history(&h200, None),
        256,
        100,
        true,
        false,
    );
    let us200 = t200.elapsed().as_micros().max(1);
    let t1600 = Instant::now();
    let out1600 = compact_tool_outputs_with_policy(
        &project_effective_history(&h1600, None),
        256,
        100,
        true,
        false,
    );
    let us1600 = t1600.elapsed().as_micros().max(1);
    let comp_ratio = f64::from(u32::try_from(us1600).unwrap_or(u32::MAX))
        / f64::from(u32::try_from(us200).unwrap_or(u32::MAX));
    emit_line(&format!(
        "[PERF_BENCH] compaction_scaling: 200={us200}us 1600={us1600}us ratio={comp_ratio:.2}x"
    ));
    assert_eq!(out200.len(), 200);
    assert_eq!(out1600.len(), 1_600);
    assert!(
        comp_ratio <= 20.0 || us1600 < 25_000,
        "comp_ratio={comp_ratio:.2}x"
    );
}
