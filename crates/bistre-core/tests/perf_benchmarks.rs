//! Deterministic release benchmark suite printing p50/p95 timings across IPC mux RPC,
//! SQLite fork/delete/FTS5, SSE framing, offline BPE tokenization, markdown grounding,
//! DAG branch-fold projection scaling, and `boot_snapshot(300)`.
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
    extract_markdown_link_sources,
};
use bistre_ipc_client::pool::IpcMuxPool;
use bistre_ipc_client::relaunch::RelaunchCoordinator;
use bistre_protocol::dag::{
    default_dag_node_tokens, deterministic_fold_summary, fold_and_project_branch_in_dag,
};
use bistre_protocol::{
    DaemonRpcRequest, DagNode, FoldBranchRequest, FoldBudget, FoldOutcome, FoldProjection,
    IPC_PROTOCOL_VERSION, InMemoryDag, MemoryScopeKind, NodeId, NodeKind, NodePayload, NodeRecord,
    NodeRole, ProviderDialect, ThreadMode,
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
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_sqlite_fork_delete_fts5() -> TestResult {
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
#[ignore = "benchmark; run explicitly with --ignored"]
async fn bench_ipc_mux_boot_snapshot_300() -> TestResult {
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
        assert_eq!(snap.active_nodes.len(), 0);
        assert_eq!(
            snap.active_render_projection
                .as_ref()
                .map(|p| p.visible_node_count),
            Some(300)
        );
    }
    report_ms("boot_snapshot_300", &boot_us);

    let endpoint = daemon_ipc_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let (stop_tx, stop_rx) = watch::channel(false);
    let srv_eng = Arc::clone(&engine);
    let srv_ep = endpoint.clone();
    let srv_apps = Arc::clone(&apps);
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let server_task = spawn_local_ipc_once(srv_eng, srv_ep, srv_apps, stop_rx, ready_tx);
    tokio::time::timeout(Duration::from_secs(5), ready_rx).await??;

    let pool = IpcMuxPool::new(endpoint);
    let coord = RelaunchCoordinator::default();
    let n_rpc = iters(50, 8);
    let mut rpc_us = Vec::with_capacity(n_rpc);
    for idx in 1..=n_rpc {
        let req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: u64::try_from(idx).unwrap_or(1),
            method: "health".to_owned(),
            params: serde_json::value::RawValue::from_string("null".to_owned())?,
            binary_body: None,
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
    ready_tx: tokio::sync::oneshot::Sender<()>,
) -> tokio::task::JoinHandle<()> {
    bistre_core::task_spawn::spawn_erased(async move {
        #[cfg(windows)]
        {
            use tokio::net::windows::named_pipe::ServerOptions;
            let mut opts = ServerOptions::new();
            opts.first_pipe_instance(true);
            if let Ok(server) = opts.create(&endpoint) {
                if ready_tx.send(()).is_err() {
                    return;
                }
                if server.connect().await.is_ok() {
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
        }
        #[cfg(unix)]
        {
            if bistre_core::ipc_client::prepare_unix_socket_dir(&endpoint).is_ok()
                && let Ok(listener) = tokio::net::UnixListener::bind(&endpoint)
            {
                if ready_tx.send(()).is_err() {
                    return;
                }
                if let Ok((stream, _)) = listener.accept().await {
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

fn run_all_sse_dialect_benches(n_sse: usize) -> TestResult {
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
    let gemini_gen_chunk = b"data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"sepia ink token \"}],\"role\":\"model\"},\"index\":0}],\"modelVersion\":\"test-chat-model\"}\n\n";
    let gemini_gen_slices: Vec<&[u8]> = vec![gemini_gen_chunk.as_slice(); 1_000];
    let custom_chunk = b"data: {\"id\":\"chatcmpl-bench\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"sepia ink token \"},\"finish_reason\":null}],\"usage\":null}\n\n";
    let custom_slices: Vec<&[u8]> = vec![custom_chunk.as_slice(); 1_000];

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
            "sse_stream_gemini_generate_content_1000",
            ProviderDialect::GoogleGemini,
            gemini_gen_slices.as_slice(),
        ),
        (
            "sse_stream_custom_openai_1000",
            ProviderDialect::CustomOpenAi,
            custom_slices.as_slice(),
        ),
    ] {
        run_sse_dialect_bench(name, dialect, slices, n_sse)?;
    }
    Ok(())
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_sse_tokenizer() -> TestResult {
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

    run_all_sse_dialect_benches(n_sse)?;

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

fn realistic_openai_tool_stream() -> Vec<String> {
    let mut frames = Vec::with_capacity(420);
    frames.push(r#"{"type":"response.output_item.added","sequence_number":1,"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"edit_file","arguments":""}}"#.to_owned());
    for i in 0..200_u64 {
        let seq = i + 2;
        frames.push(format!(
            r#"{{"type":"response.function_call_arguments.delta","sequence_number":{seq},"item_id":"fc_1","output_index":0,"delta":"\"k{i}\":\"val{i}\","}}"#
        ));
    }
    frames.push(r#"{"type":"response.function_call_arguments.done","sequence_number":202,"item_id":"fc_1","output_index":0,"arguments":"{\"path\":\"src/lib.rs\",\"line\":42}"}"#.to_owned());
    frames.push(r#"{"type":"response.output_item.done","sequence_number":203,"output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"checked"}],"encrypted_content":"enc_blob_123"}}"#.to_owned());
    frames.push(r#"{"type":"response.output_item.done","sequence_number":204,"output_index":1,"item":{"type":"message","content":[{"type":"output_text","text":"Done","annotations":[{"type":"url_citation","url":"https://docs.example.org/ref","title":"Ref"}]}]}}"#.to_owned());
    frames.push(r#"{"type":"response.completed","sequence_number":205,"response":{"id":"resp_bench","service_tier":"priority","usage":{"input_tokens":1200,"output_tokens":340,"input_tokens_details":{"cached_tokens":800},"output_tokens_details":{"reasoning_tokens":120}},"output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"edit_file","status":"completed","arguments":"{\"path\":\"src/lib.rs\",\"line\":42}"}]}}"#.to_owned());
    frames
}

fn realistic_anthropic_tool_stream() -> Vec<String> {
    let mut frames = Vec::with_capacity(260);
    frames.push(r#"{"type":"message_start","message":{"id":"msg_bench","speed":"fast","usage":{"input_tokens":1500,"cache_read_input_tokens":900,"cache_creation_input_tokens":100,"output_tokens":1}}}"#.to_owned());
    frames.push(r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#.to_owned());
    for _ in 0..40 {
        frames.push(r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_chunk_abcd1234"}}"#.to_owned());
    }
    frames.push(r#"{"type":"content_block_stop","index":0}"#.to_owned());
    frames.push(r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"edit_file","input":{}}}"#.to_owned());
    for i in 0..160_u64 {
        frames.push(format!(
            r#"{{"type":"content_block_delta","index":1,"delta":{{"type":"input_json_delta","partial_json":"\"f{i}\":\"v{i}\","}}}}"#
        ));
    }
    frames.push(r#"{"type":"content_block_stop","index":1}"#.to_owned());
    frames.push(r#"{"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://docs.example.org/anth","title":"Anth","cited_text":"excerpt"}}}"#.to_owned());
    frames.push(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":280,"server_tool_use":{"web_search_requests":1}}}"#.to_owned());
    frames.push(r#"{"type":"message_stop"}"#.to_owned());
    frames
}

fn realistic_gemini_tool_stream() -> Vec<String> {
    let mut frames = Vec::with_capacity(260);
    frames.push(r#"{"event_type":"step.start","event_id":"ev_0","index":0,"step":{"type":"function_call","id":"call_g1","name":"edit_file","arguments":{},"thought_signature":"gsig_1"}}"#.to_owned());
    for i in 0..160_u64 {
        let eid = i + 1;
        frames.push(format!(
            r#"{{"event_type":"step.delta","event_id":"ev_{eid}","index":0,"delta":{{"type":"arguments_delta","arguments":"\"g{i}\":\"v{i}\","}}}}"#
        ));
    }
    frames.push(r#"{"event_type":"step.stop","event_id":"ev_200","index":0}"#.to_owned());
    frames.push(r#"{"candidates":[{"content":{"parts":[{"text":"final","thoughtSignature":"gsig_t"}]},"groundingMetadata":{"webSearchQueries":["bistre"],"groundingChunks":[{"web":{"uri":"https://docs.example.org/gem","title":"Gem"}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":900,"candidatesTokenCount":180,"thoughtsTokenCount":60,"cachedContentTokenCount":400}}"#.to_owned());
    frames
}

fn realistic_custom_tool_stream() -> Vec<String> {
    let mut frames = Vec::with_capacity(220);
    frames.push(r#"{"id":"chatcmpl-1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_c1","type":"function","function":{"name":"edit_file","arguments":"{"}}]},"finish_reason":null}]}"#.to_owned());
    for i in 0..180_u64 {
        frames.push(format!(
            r#"{{"id":"chatcmpl-1","choices":[{{"index":0,"delta":{{"tool_calls":[{{"index":0,"function":{{"arguments":"\"c{i}\":\"v{i}\","}}}}]}},"finish_reason":null}}]}}"#
        ));
    }
    frames.push(r#"{"id":"chatcmpl-1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"done\":true}"}}],"annotations":[{"type":"url_citation","url_citation":{"url":"https://docs.example.org/chat","title":"Chat"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":700,"completion_tokens":210,"prompt_tokens_details":{"cached_tokens":300},"completion_tokens_details":{"reasoning_tokens":50}}}"#.to_owned());
    frames.push("[DONE]".to_owned());
    frames
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_sse_wire_decode_realistic() {
    let streams = [
        (
            "wire_realistic_openai",
            ProviderDialect::OpenAi,
            realistic_openai_tool_stream(),
        ),
        (
            "wire_realistic_anthropic",
            ProviderDialect::Anthropic,
            realistic_anthropic_tool_stream(),
        ),
        (
            "wire_realistic_gemini",
            ProviderDialect::GoogleGemini,
            realistic_gemini_tool_stream(),
        ),
        (
            "wire_realistic_custom_openai",
            ProviderDialect::CustomOpenAi,
            realistic_custom_tool_stream(),
        ),
    ];
    let n = iters(80, 12);
    for (name, dialect, frames) in &streams {
        let mut samples_us = Vec::with_capacity(n);
        for _ in 0..n {
            let mut state = StreamState::default();
            let mut on_delta = |_: &str| {};
            let mut on_thinking = |_: &str| {};
            let t0 = Instant::now();
            for frame in frames {
                state.handle_payload(*dialect, frame, &mut on_delta, &mut on_thinking);
            }
            state.finalize(*dialect);
            samples_us.push(t0.elapsed().as_micros());
            assert!(
                !state.outcome().grounding.is_empty(),
                "{name} missing grounding"
            );
            assert!(
                state.outcome().usage.input_tokens > 0,
                "{name} missing usage"
            );
        }
        report_ms(name, &samples_us);
    }
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_grounding_scaling() {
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
}

fn append_dag_turns(
    dag: &mut InMemoryDag,
    thread_id: &str,
    tag: &str,
    mut parent: Option<NodeId>,
    range: std::ops::Range<usize>,
) -> Result<NodeId, Box<dyn std::error::Error>> {
    for i in range {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let payload = NodePayload::Message {
            role,
            content: format!("Payload {tag} line #{i:04} {}", "data ".repeat(24)),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        };
        let parents = parent.into_iter().collect();
        let node = DagNode::new(
            thread_id.to_owned(),
            parents,
            payload,
            i64::try_from(i).unwrap_or(0),
        )?;
        let id = node.id;
        dag.insert(node)?;
        parent = Some(id);
    }
    parent.ok_or_else(|| "append_dag_turns requires non-empty range".into())
}

fn run_dag_fold_step(
    dag: &mut InMemoryDag,
    thread_id: &str,
    head_id: &NodeId,
    budget: FoldBudget,
    created_at_ms: i64,
) -> Result<(NodeId, u32, usize, u128), Box<dyn std::error::Error>> {
    let req = FoldBranchRequest {
        thread_id,
        head_id,
        budget,
        pinned_start: None,
        ref_name: Some("main"),
        created_at_ms,
    };
    let mut projected = Vec::with_capacity(16);
    let t0 = Instant::now();
    let FoldProjection {
        outcome,
        projected_slots,
    } = fold_and_project_branch_in_dag(
        dag,
        &req,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id,
        new_head_id,
        reanchored_tail_ids,
        projected_tokens,
    } = outcome
    else {
        return Err("expected folded outcome during scaling step".into());
    };
    projected_slots.project_into(dag, &mut projected);
    let elapsed_ns = t0.elapsed().as_nanos().max(1);
    assert!(projected_tokens <= budget.max_context_tokens);
    assert_eq!(
        projected.first().map(|n| n.kind),
        Some(NodeKind::BranchFold)
    );
    if let Some((old_id, new_id)) = reanchored_tail_ids.first() {
        let old_node = dag.get(old_id).ok_or("missing old tail node")?;
        let new_node = dag.get(new_id).ok_or("missing new tail node")?;
        assert!(
            Arc::ptr_eq(&old_node.payload, &new_node.payload),
            "tail re-anchoring cloned NodePayload instead of sharing Arc"
        );
    }
    let fold_node = dag.get(&fold_node_id).ok_or("missing fold node")?;
    let NodePayload::BranchFold { folded_count, .. } = *fold_node.payload else {
        return Err("expected BranchFold payload".into());
    };
    Ok((new_head_id, folded_count, projected.len(), elapsed_ns))
}

fn measure_dag_fold_branch(
    initial_nodes: usize,
    tag: &str,
    budget: FoldBudget,
) -> Result<(usize, u128), Box<dyn std::error::Error>> {
    let thread_id = format!("t-fold-{initial_nodes}");
    let mut dag = InMemoryDag::new();
    let mut head = append_dag_turns(&mut dag, &thread_id, tag, None, 0..initial_nodes)?;
    (head, _, _, _) = run_dag_fold_step(
        &mut dag,
        &thread_id,
        &head,
        budget,
        i64::try_from(initial_nodes).unwrap_or(0),
    )?;
    let mut samples_ns = Vec::with_capacity(5);
    let mut total_covered = 0_usize;
    for step in 0..5_usize {
        let start = initial_nodes + step * 64;
        let next = append_dag_turns(&mut dag, &thread_id, tag, Some(head), start..(start + 64))?;
        let (new_head, folded, proj_len, ns) = run_dag_fold_step(
            &mut dag,
            &thread_id,
            &next,
            budget,
            i64::try_from(start + 64).unwrap_or(0),
        )?;
        head = new_head;
        total_covered = usize::try_from(folded)
            .unwrap_or(0)
            .saturating_add(proj_len.saturating_sub(1));
        samples_ns.push(ns);
    }
    samples_ns.sort_unstable();
    let median_ns = samples_ns.get(2).copied().unwrap_or(1);
    Ok((total_covered, median_ns))
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_dag_fold_projection_scaling() -> TestResult {
    let budget = FoldBudget::with_recent(512, 160, 2);
    let (total200, ns200) = measure_dag_fold_branch(200, "a0200", budget)?;
    let (total400, ns400) = measure_dag_fold_branch(400, "b0400", budget)?;
    let (total800, ns800) = measure_dag_fold_branch(800, "c0800", budget)?;
    let (total1600, ns1600) = measure_dag_fold_branch(1_600, "d1600", budget)?;

    let to_us = |ns: u128| (ns / 1_000).max(1);
    let (us200, us400, us800, us1600) = (to_us(ns200), to_us(ns400), to_us(ns800), to_us(ns1600));
    let ratio_1600_400 = f64::from(u32::try_from(ns1600).unwrap_or(u32::MAX))
        / f64::from(u32::try_from(ns400).unwrap_or(u32::MAX));
    let ratio_1600_200 = f64::from(u32::try_from(ns1600).unwrap_or(u32::MAX))
        / f64::from(u32::try_from(ns200).unwrap_or(u32::MAX));
    emit_line(&format!(
        "[PERF_BENCH] dag_fold_projection_scaling: 200={us200}us ({ns200}ns) 400={us400}us ({ns400}ns) 800={us800}us ({ns800}ns) 1600={us1600}us ({ns1600}ns) ratio_1600_400={ratio_1600_400:.2}x ratio_1600_200={ratio_1600_200:.2}x"
    ));
    assert_eq!(total200, 200 + 5 * 64);
    assert_eq!(total400, 400 + 5 * 64);
    assert_eq!(total800, 800 + 5 * 64);
    assert_eq!(total1600, 1_600 + 5 * 64);
    assert!(
        ratio_1600_400 <= 1.25 || us1600 <= us400.saturating_add(150),
        "N/2N/4N ratio_1600_400={ratio_1600_400:.2}x (400={us400}us, 800={us800}us, 1600={us1600}us)"
    );
    if !cfg!(debug_assertions) {
        assert!(
            ratio_1600_400 <= 1.25,
            "release N/2N/4N scaling exceeded 1.25x: ratio={ratio_1600_400:.2}x (400={ns400}ns, 800={ns800}ns, 1600={ns1600}ns)"
        );
        assert!(
            us1600 <= 6,
            "release dag fold+projection median exceeded 6us budget: 1600={us1600}us (200={us200}us, 400={us400}us, 800={us800}us)"
        );
    }
    Ok(())
}

fn seed_2000_node_attachment_thread(
    storage: &StorageHandle,
) -> Result<(String, Vec<NodeRecord>), Box<dyn std::error::Error>> {
    let mut nodes = Vec::with_capacity(2_000);
    let mut prev: Option<String> = None;
    let body_pad = "x".repeat(2_048);
    for i in 0..2_000_usize {
        let oid = format!("t2k-n-{i:04}");
        let role = match i % 3 {
            0 => NodeRole::User,
            1 => NodeRole::Assistant,
            _ => NodeRole::Tool,
        };
        let meta = if i % 700 == 0 {
            Some(format!(
                r#"{{"attachments":[{{"id":"a-{i}","name":"doc-{i}.pdf","mime_type":"application/pdf","size_bytes":262144,"blake3_hex":"{:016x}","blob_rel_path":"attachments/{:016x}.pdf","extracted_text":null,"inline_text":false}}]}}"#,
                i + 1,
                i + 1
            ))
        } else {
            Some(r#"{"usage":{"input_tokens":120,"output_tokens":64}}"#.to_owned())
        };
        nodes.push(ImportedNodeInput {
            old_id: oid.clone(),
            parent_old_id: prev,
            role,
            content: format!("Turn {i}: {body_pad}"),
            provider_meta_json: meta,
        });
        prev = Some(oid);
    }
    storage.import_threads_atomic(vec![ImportedThreadInput {
        title: "Long 2000".to_owned(),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: prev,
        nodes,
    }])?;
    let tid = storage
        .list_threads(None)?
        .first()
        .ok_or("missing seeded thread")?
        .id
        .clone();
    let all_nodes = storage.list_nodes(&tid)?;
    Ok((tid, all_nodes))
}

fn measure_projection_bytes(
    storage: &StorageHandle,
    tid: &str,
    target_id: &str,
    all_nodes: &[NodeRecord],
) -> Result<[usize; 3], Box<dyn std::error::Error>> {
    let base_node_bytes: usize = all_nodes
        .iter()
        .map(|r| r.content.len() + r.provider_meta_json.as_deref().map_or(0, str::len))
        .sum();
    let single = storage
        .get_node(tid, target_id)?
        .ok_or("missing get_node")?;
    let opt_node_bytes =
        single.content.len() + single.provider_meta_json.as_deref().map_or(0, str::len);
    let opt_meta_bytes: usize = storage
        .list_thread_attachment_meta_jsons(tid)?
        .iter()
        .map(String::len)
        .sum();
    Ok([base_node_bytes, opt_node_bytes, opt_meta_bytes])
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_targeted_node_lookup_projections() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("targeted_2000.sqlite"))?;
    let (tid, all_nodes) = seed_2000_node_attachment_thread(&storage)?;
    let target_id = all_nodes
        .get(1_500)
        .ok_or("missing target node")?
        .id
        .clone();
    let mask_ids: Vec<String> = all_nodes
        .iter()
        .step_by(125)
        .take(16)
        .map(|n| n.id.clone())
        .collect();
    let mask_refs: Vec<&str> = mask_ids.iter().map(String::as_str).collect();
    let [base_node_b, opt_node_b, opt_meta_b] =
        measure_projection_bytes(&storage, &tid, &target_id, &all_nodes)?;

    let n = iters(30, 5);
    let (mut base_node_us, mut opt_node_us) = (Vec::with_capacity(n), Vec::with_capacity(n));
    let mut opt_roles_us = Vec::with_capacity(n);
    let (mut opt_meta_us, mut opt_live_us) = (Vec::with_capacity(n), Vec::with_capacity(n));

    for _ in 0..n {
        let t0 = Instant::now();
        assert!(storage.list_nodes(&tid)?.iter().any(|r| r.id == target_id));
        base_node_us.push(t0.elapsed().as_micros());
        let t1 = Instant::now();
        assert!(storage.get_node(&tid, &target_id)?.is_some());
        opt_node_us.push(t1.elapsed().as_micros());
        let t2 = Instant::now();
        assert_eq!(
            storage.get_node_roles(&tid, &mask_refs)?.len(),
            mask_refs.len()
        );
        opt_roles_us.push(t2.elapsed().as_micros());
        let t5 = Instant::now();
        assert_eq!(storage.list_thread_attachment_meta_jsons(&tid)?.len(), 3);
        opt_meta_us.push(t5.elapsed().as_micros());
        let t6 = Instant::now();
        assert_eq!(
            storage
                .collect_live_attachment_refs()?
                .node_meta_jsons
                .len(),
            3
        );
        opt_live_us.push(t6.elapsed().as_micros());
    }

    report_ms("baseline_list_nodes_2000", &base_node_us);
    report_ms("targeted_get_node_2000", &opt_node_us);
    report_ms("targeted_get_node_roles_16_of_2000", &opt_roles_us);
    report_ms(
        "targeted_list_thread_attachment_meta_jsons_2000",
        &opt_meta_us,
    );
    report_ms("targeted_collect_live_attachment_refs_2000", &opt_live_us);
    emit_line(&format!(
        "[PERF_BENCH] bytes_read: list_nodes={base_node_b}B get_node={opt_node_b}B thread_att_meta={opt_meta_b}B"
    ));
    assert!(opt_node_b * 100 < base_node_b);
    assert!(opt_meta_b * 100 < base_node_b);
    Ok(())
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_cold_start_shutdown_10k_nodes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("cold_start_10k.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let mut batch = Vec::with_capacity(20);
        for t in 0..20_usize {
            batch.push(build_imported_thread(
                &format!("ColdStart {t}"),
                500,
                &format!("cs{t}"),
            ));
        }
        storage.import_threads_atomic(batch)?;
        let _stats = storage.shutdown()?;
    }

    let task_logs = dir.path().join("task_logs");
    let n_open = iters(15, 3);
    let mut open_us = Vec::with_capacity(n_open);
    for run in 0..n_open {
        std::fs::create_dir_all(&task_logs)?;
        for i in 0..1_000_usize {
            let log_path = task_logs.join(format!("orphan_{run}_{i:04}.log"));
            std::fs::File::create(&log_path)?.write_all(b"orphaned task output")?;
        }
        let t0 = Instant::now();
        let storage = StorageHandle::open(&db_path)?;
        open_us.push(t0.elapsed().as_micros());
        assert_eq!(storage.health()?.node_count, 10_000);
        let _stats = storage.shutdown()?;
    }
    report_ms("cold_start_clean_shutdown_10k_nodes_1k_logs", &open_us);
    assert_eq!(open_us.len(), n_open);
    if !cfg!(debug_assertions) {
        let p50_ms = percentile_us(&open_us, 50);
        let p95_ms = percentile_us(&open_us, 95);
        assert!(
            p50_ms <= 5.0 && p95_ms <= 8.0,
            "cold-start 10k-node release latency exceeded ratchet: p50={p50_ms:.3}ms p95={p95_ms:.3}ms"
        );
    }
    Ok(())
}

struct ScalingFixture {
    tid: String,
    head_id: String,
    dag_head: NodeId,
}

fn seed_scaling_thread(
    storage: &StorageHandle,
    size: usize,
    tag: &str,
) -> Result<ScalingFixture, Box<dyn std::error::Error>> {
    let pad = "p".repeat(1_024);
    let mut nodes = Vec::with_capacity(size);
    let mut prev: Option<String> = None;
    for i in 0..size {
        let oid = format!("{tag}-n-{i:04}");
        nodes.push(ImportedNodeInput {
            old_id: oid.clone(),
            parent_old_id: prev,
            role: if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            },
            content: format!("Scale {tag} turn {i}: {pad}"),
            provider_meta_json: None,
        });
        prev = Some(oid);
    }
    storage.import_threads_atomic(vec![ImportedThreadInput {
        title: format!("Scale {size}"),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: prev,
        nodes,
    }])?;
    let tid = storage
        .list_threads(None)?
        .into_iter()
        .find(|t| t.title == format!("Scale {size}"))
        .ok_or("missing scaling thread")?
        .id;
    let all = storage.list_nodes(&tid)?;
    let head_id = all.last().ok_or("missing head")?.id.clone();
    let pinned: Vec<String> = all
        .iter()
        .step_by((size / 64).max(1))
        .take(64)
        .map(|n| n.id.clone())
        .collect();
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{tid}"),
        serde_json::to_string(&pinned)?,
    )?;

    let root = DagNode::new(
        tid.clone(),
        Vec::new(),
        NodePayload::Message {
            role: NodeRole::User,
            content: format!("dag-root-{tag}"),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        1,
    )?;
    storage.put_dag_node(root.clone())?;
    let mut dag_head = root.id;
    for i in 1..16_i64 {
        let n = DagNode::new(
            tid.clone(),
            vec![dag_head],
            NodePayload::Message {
                role: NodeRole::Assistant,
                content: format!("target-{tag}-{i}"),
                provider_meta_json: None,
                sub_run_id: None,
                legacy_node_id: None,
            },
            10 + i,
        )?;
        dag_head = n.id;
        storage.put_dag_node(n)?;
    }
    let mut noise_head = root.id;
    for i in 0..size {
        let n = DagNode::new(
            tid.clone(),
            vec![noise_head],
            NodePayload::Message {
                role: NodeRole::Assistant,
                content: format!("noise-{tag}-{i}: {pad}"),
                provider_meta_json: None,
                sub_run_id: None,
                legacy_node_id: None,
            },
            1_000 + i64::try_from(i).unwrap_or(0),
        )?;
        noise_head = n.id;
        storage.put_dag_node(n)?;
    }
    Ok(ScalingFixture {
        tid,
        head_id,
        dag_head,
    })
}

async fn measure_scaling_tier(
    engine: &InProcessEngine,
    fix: &ScalingFixture,
    size: usize,
    n: usize,
) -> Result<[f64; 4], Box<dyn std::error::Error>> {
    let storage = engine.storage();
    let (mut proj_us, mut todo_us, mut pin_us, mut dag_us) = (
        Vec::with_capacity(n),
        Vec::with_capacity(n),
        Vec::with_capacity(n),
        Vec::with_capacity(n),
    );
    for _ in 0..n {
        let req = bistre_protocol::RenderProjectionRequest {
            thread_id: fix.tid.clone(),
            selected_children: std::collections::BTreeMap::new(),
            show_thinking_cards: true,
            show_tool_cards: true,
            is_streaming: false,
            streaming_text: None,
            streaming_thinking: None,
            before_node_id: None,
            from_node_id: None,
            limit: Some(60),
        };
        let t0 = Instant::now();
        let proj = engine.get_thread_render_projection(req).await?;
        proj_us.push(t0.elapsed().as_micros());
        assert!(proj.has_earlier && proj.rows.len() <= 60);

        let t1 = Instant::now();
        let todos = storage.list_todos_for_branch(&fix.tid, Some(&fix.head_id))?;
        todo_us.push(t1.elapsed().as_micros());
        assert_eq!(todos, Vec::new());

        let t2 = Instant::now();
        let pins = storage.list_pinned_nodes(&fix.tid)?;
        pin_us.push(t2.elapsed().as_micros());
        assert_eq!(pins.len(), 64);

        let t3 = Instant::now();
        let branch = storage.walk_dag_branch(&fix.tid, &fix.dag_head)?;
        dag_us.push(t3.elapsed().as_micros());
        assert_eq!(branch.len(), 16);
    }
    report_ms(&format!("render_projection_window_60_of_{size}"), &proj_us);
    report_ms(&format!("list_todos_for_branch_empty_{size}"), &todo_us);
    report_ms(&format!("list_pinned_nodes_64_of_{size}"), &pin_us);
    report_ms(&format!("walk_dag_branch_16_of_{size}"), &dag_us);
    Ok([
        percentile_us(&proj_us, 50),
        percentile_us(&todo_us, 50),
        percentile_us(&pin_us, 50),
        percentile_us(&dag_us, 50),
    ])
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "benchmark; run explicitly with --ignored"]
async fn bench_projection_todo_pin_dag_scaling() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let n = iters(25, 5);
    let mut tiers = Vec::with_capacity(3);
    for size in [250_usize, 500, 1_000] {
        let fix = seed_scaling_thread(&engine.storage(), size, &format!("s{size}"))?;
        tiers.push(measure_scaling_tier(&engine, &fix, size, n).await?);
    }
    let [
        [base_proj, base_todo, base_pin, base_dag],
        _,
        [quad_proj, quad_todo, quad_pin, quad_dag],
    ] = tiers.as_slice()
    else {
        return Err("expected 3 scaling tiers".into());
    };
    let proj_ratio = *quad_proj / base_proj.max(0.1);
    let todo_ratio = *quad_todo / base_todo.max(0.05);
    let pin_ratio = *quad_pin / base_pin.max(0.05);
    let dag_ratio = *quad_dag / base_dag.max(0.05);
    emit_line(&format!(
        "[PERF_BENCH] scaling_4n_vs_n: proj={proj_ratio:.2}x todo={todo_ratio:.2}x pin={pin_ratio:.2}x dag={dag_ratio:.2}x"
    ));
    assert!(
        proj_ratio <= 2.5 || *quad_proj <= *base_proj + 1.0,
        "proj_ratio={proj_ratio:.2}x"
    );
    assert!(
        todo_ratio <= 2.5 || *quad_todo <= *base_todo + 0.5,
        "todo_ratio={todo_ratio:.2}x"
    );
    assert!(
        pin_ratio <= 2.5 || *quad_pin <= *base_pin + 0.5,
        "pin_ratio={pin_ratio:.2}x"
    );
    assert!(
        dag_ratio <= 2.5 || *quad_dag <= *base_dag + 0.5,
        "dag_ratio={dag_ratio:.2}x"
    );
    Ok(())
}

fn measure_clean_cold_start_p50_us(
    node_count: usize,
    runs: usize,
) -> Result<u128, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join(format!("cold_start_{node_count}.sqlite"));
    let per_thread = 100_usize;
    let thread_count = node_count / per_thread;
    {
        let storage = StorageHandle::open(&db_path)?;
        let mut batch = Vec::with_capacity(thread_count);
        for t in 0..thread_count {
            batch.push(build_imported_thread(
                &format!("Scale {node_count}-{t}"),
                per_thread,
                &format!("s{node_count}_{t}"),
            ));
        }
        storage.import_threads_atomic(batch)?;
        let _stats = storage.shutdown()?;
    }
    let mut samples = Vec::with_capacity(runs);
    for _ in 0..runs {
        let t0 = Instant::now();
        let storage = StorageHandle::open(&db_path)?;
        samples.push(t0.elapsed().as_micros());
        assert!(storage.boot_integrity_skipped());
        assert_eq!(storage.health()?.node_count, u64::try_from(node_count)?);
        let _stats = storage.shutdown()?;
    }
    samples.sort_unstable();
    Ok(samples.get(samples.len() / 2).copied().unwrap_or(0))
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn cold_start_clean_shutdown_scaling_ratchet() -> TestResult {
    let base_nodes = if cfg!(debug_assertions) { 500 } else { 2_000 };
    let runs = iters(7, 5);
    let small_us = measure_clean_cold_start_p50_us(base_nodes, runs)?;
    let medium_us = measure_clean_cold_start_p50_us(base_nodes * 2, runs)?;
    let large_us = measure_clean_cold_start_p50_us(base_nodes * 4, runs)?;
    emit_line(&format!(
        "[PERF_BENCH] cold_start_clean_shutdown_scaling_ratchet: N({base_nodes})={small_us}us 2N={medium_us}us 4N={large_us}us"
    ));
    let headroom_us = if cfg!(debug_assertions) {
        15_000
    } else {
        5_000
    };
    let ceiling_us = small_us.saturating_mul(2).saturating_add(headroom_us);
    assert!(
        large_us <= ceiling_us,
        "4N clean cold-start exceeded sub-linear ceiling: N={small_us}us 2N={medium_us}us 4N={large_us}us ceiling={ceiling_us}us"
    );
    if !cfg!(debug_assertions) {
        assert!(
            large_us <= 6_000,
            "4N clean cold-start exceeded release absolute ceiling (6000us): 4N={large_us}us"
        );
    }
    Ok(())
}

#[test]
#[ignore = "benchmark; run explicitly with --ignored"]
fn bench_hybrid_search_dag_memory() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("hybrid_bench.sqlite"))?;
    let mut batch = Vec::with_capacity(12);
    for t in 0..12_usize {
        batch.push(build_imported_thread(
            &format!("HybridBench {t}"),
            40,
            &format!("hb{t}"),
        ));
    }
    storage.import_threads_atomic(batch)?;
    let threads = storage.list_threads(None)?;
    let active_tid = threads.first().ok_or("missing thread")?.id.clone();
    for i in 0..24_usize {
        storage.upsert_memory_entry(
            None,
            if i % 2 == 0 {
                MemoryScopeKind::Thread
            } else {
                MemoryScopeKind::Global
            },
            if i % 2 == 0 {
                active_tid.clone()
            } else {
                "default".to_owned()
            },
            format!("mem_key_{i}"),
            format!("Persistent note {i}: wal_checkpoint sepia folio 日本語インデックス"),
            Some(active_tid.clone()),
            i % 4 == 0,
        )?;
    }

    let n = iters(40, 5);
    let mut en_us = Vec::with_capacity(n);
    let mut cjk_us = Vec::with_capacity(n);
    let mut en_q = bistre_storage::HybridSearchQuery::new("wal_checkpoint sepia", &active_tid);
    en_q.allow_cross_thread = true;
    en_q.limit = 20;
    let mut cjk_q = bistre_storage::HybridSearchQuery::new("日本語インデックス", &active_tid);
    cjk_q.allow_cross_thread = true;
    cjk_q.limit = 20;
    for _ in 0..n {
        let t0 = Instant::now();
        let hits = storage.hybrid_search(&en_q)?;
        en_us.push(t0.elapsed().as_micros());
        assert_ne!(hits.len(), 0);

        let t1 = Instant::now();
        let cjk_hits = storage.hybrid_search(&cjk_q)?;
        cjk_us.push(t1.elapsed().as_micros());
        assert_ne!(cjk_hits.len(), 0);
    }
    report_ms("hybrid_search_en", &en_us);
    report_ms("hybrid_search_cjk", &cjk_us);
    Ok(())
}
