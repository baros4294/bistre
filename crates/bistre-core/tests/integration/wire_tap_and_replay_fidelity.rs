//! End-to-end integration tests for redacted wire tap, fail-closed `private_requests`,
//! incremental SSE replay callbacks, `StreamIdleTracker`, `allowed_tool_names`, `tools_hash`,
//! and deterministic parallel `tool_prefetch` record/replay.

use std::io::Write;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_core::run_machine::{
    ManualClock, ProviderStreamRequest, ProviderStreamTransport, WireReplayDriver,
    fingerprint_history_request, hash_tools_wire,
};
use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::replay::{
    ExchangeTerminal, RecordedProviderExchange, RecordedWireFrame, ReplayBundle, ReplayCursor,
    ReplayLineage, ReplayRecorder,
};
use bistre_protocol::{
    EngineEvent, NodeRole, ProviderDialect, ReasoningEffort, ThreadMode, TrustPreset,
    lock_or_recover,
};
use serde_json::json;
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::broadcast;

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

const TEST_MODEL: &str = "test-chat-model";

fn write_file(root: &Path, rel: &str, content: &str) -> TestResult {
    let full = root.join(rel);
    if let Some(parent) = full.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut f = std::fs::File::create(&full)?;
    f.write_all(content.as_bytes())?;
    Ok(())
}

async fn wait_run_finished(
    rx: &mut bistre_core::EngineEventReceiver,
    thread_id: &str,
) -> TestResult<(bool, bool)> {
    let out = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            match rx.recv().await {
                Ok(EngineEvent::RunFinished {
                    thread_id: tid,
                    cancelled,
                    failed,
                    ..
                }) if tid == thread_id => {
                    return Ok::<_, Box<dyn std::error::Error>>((cancelled, failed));
                }
                Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {}
                Err(err) => return Err(Box::new(err)),
            }
        }
    })
    .await??;
    Ok(out)
}

async fn run_prompt(
    engine: &InProcessEngine,
    title: &str,
    prompt: &str,
) -> TestResult<(String, bool, bool)> {
    let thread = engine
        .create_thread(None, title.to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread.id.clone(), None, prompt.to_owned())
        .await?;
    let (cancelled, failed) = wait_run_finished(&mut rx, &thread.id).await?;
    Ok((thread.id, cancelled, failed))
}

async fn spawn_custom_http_server(
    responses: Vec<String>,
) -> TestResult<(String, tokio::task::JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = bistre_core::task_spawn::spawn_erased(async move {
        for raw in responses {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0_u8; 4096];
            if sock.read(&mut buf).await.is_err() {
                break;
            }
            if sock.write_all(raw.as_bytes()).await.is_err() {
                break;
            }
            drop(sock.shutdown().await);
        }
    });
    Ok((format!("http://{addr}/v1"), handle))
}

fn sse_http_response(extra_headers: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n{extra_headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

async fn setup_live_engine(
    data_dir: &Path,
    ws_dir: &Path,
    base_url: String,
    recorder: Arc<Mutex<ReplayRecorder>>,
    private_requests: bool,
) -> TestResult<Arc<InProcessEngine>> {
    let engine = InProcessEngine::replay_builder(data_dir)
        .with_workspace(ws_dir)
        .with_clock(Arc::new(ManualClock::new(1_700_000_000_000)))
        .with_recorder(recorder)
        .with_vault_key(VaultKey::generate()?)
        .build()?;
    let mut settings = engine.storage().load_settings()?;
    settings.trust_preset = TrustPreset::UnchainedSandbox;
    settings.provider_stateless_default = private_requests;
    engine.storage().save_settings(settings)?;
    let prov = engine
        .create_provider(
            "Local Mock".to_owned(),
            ProviderDialect::OpenAi,
            base_url,
            TEST_MODEL.to_owned(),
            "test".to_owned(),
            String::new(),
            Some("sk-live-mock".to_owned()),
        )
        .await?;
    let mut settings = engine.storage().load_settings()?;
    settings.active_provider_id = prov.id;
    TEST_MODEL.clone_into(&mut settings.active_model_id);
    engine.storage().save_settings(settings)?;
    Ok(engine)
}

async fn setup_replay_engine(
    data_dir: &Path,
    ws_dir: &Path,
    driver: Arc<WireReplayDriver>,
) -> TestResult<Arc<InProcessEngine>> {
    let engine = InProcessEngine::replay_builder(data_dir)
        .with_wire_replay(driver)
        .with_workspace(ws_dir)
        .with_clock(Arc::new(ManualClock::new(1_700_000_000_000)))
        .with_vault_key(VaultKey::generate()?)
        .build()?;
    let mut settings = engine.storage().load_settings()?;
    settings.trust_preset = TrustPreset::UnchainedSandbox;
    engine.storage().save_settings(settings)?;
    let prov = engine
        .create_provider(
            "Offline Replay".to_owned(),
            ProviderDialect::OpenAi,
            "http://127.0.0.1:1".to_owned(),
            TEST_MODEL.to_owned(),
            "test".to_owned(),
            String::new(),
            Some("sk-replay-offline".to_owned()),
        )
        .await?;
    let mut settings = engine.storage().load_settings()?;
    settings.active_provider_id = prov.id;
    TEST_MODEL.clone_into(&mut settings.active_model_id);
    engine.storage().save_settings(settings)?;
    Ok(engine)
}

#[tokio::test]
async fn recorded_bundle_redacts_secrets_in_frames_headers_and_tool_outputs() -> TestResult {
    let hdr_key = ["sk-", "proj-", "HeaderSecret1234567890"].concat();
    let frame_key = ["sk-", "proj-", "FrameSecret1234567890"].concat();
    let tool_key = ["sk-", "ant-", "ToolSecret1234567890"].concat();
    let turn1_headers =
        format!("Authorization: Bearer tok_hdr_secret_99999999\r\nX-Upstream-Key: {hdr_key}\r\n");
    let turn1 = sse_http_response(
        &turn1_headers,
        concat!(
            "event: response.output_item.added\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_sec1\",\"name\":\"read\",\"arguments\":\"\"}}\n\n",
            "event: response.function_call_arguments.delta\n",
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"path\\\":\\\"secrets.txt\\\"}\"}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        ),
    );
    let turn2_body = format!(
        "event: response.output_text.delta\n\
         data: {{\"type\":\"response.output_text.delta\",\"delta\":\"Leak {frame_key} and Bearer tok_frame_secret_77777777\"}}\n\n\
         event: response.completed\n\
         data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\"}}}}\n\n"
    );
    let turn2 = sse_http_response("", &turn2_body);
    let (base_url, handle) = spawn_custom_http_server(vec![turn1, turn2]).await?;

    let ws = TempDir::new()?;
    write_file(
        ws.path(),
        "secrets.txt",
        &format!("API_KEY={tool_key}\nAuthorization: Bearer tok_tool_secret_88888888\n"),
    )?;
    let data = TempDir::new()?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "redaction-test",
        ReplayLineage::default(),
    )));
    let engine = setup_live_engine(
        data.path(),
        ws.path(),
        base_url,
        Arc::clone(&recorder),
        false,
    )
    .await?;
    let (_, cancelled, failed) = run_prompt(&engine, "Redact", "read secrets.txt").await?;
    assert!(!cancelled && !failed);
    handle.await?;

    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    let json = bundle.to_verified_json()?;
    for secret in [
        "tok_hdr_secret_99999999",
        hdr_key.as_str(),
        tool_key.as_str(),
        "tok_tool_secret_88888888",
        frame_key.as_str(),
        "tok_frame_secret_77777777",
    ] {
        assert!(!json.contains(secret), "raw secret leaked: {secret}");
    }
    assert!(json.contains("[REDACTED]"));
    let first_ex = bundle.exchanges.first().ok_or("missing exchange")?;
    assert_ne!(first_ex.request_fingerprint.tools_hash, "");
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn private_requests_records_zero_exchanges_and_zero_tool_outcomes() -> TestResult {
    let turn1 = sse_http_response(
        "",
        concat!(
            "event: response.output_item.added\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_priv1\",\"name\":\"read\",\"arguments\":\"\"}}\n\n",
            "event: response.function_call_arguments.delta\n",
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        ),
    );
    let turn2 = sse_http_response(
        "",
        concat!(
            "event: response.output_text.delta\n",
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Private reply\"}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        ),
    );
    let (base_url, handle) = spawn_custom_http_server(vec![turn1, turn2]).await?;

    let ws = TempDir::new()?;
    write_file(ws.path(), "note.txt", "private content")?;
    let data = TempDir::new()?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "private-test",
        ReplayLineage::default(),
    )));
    let engine = setup_live_engine(
        data.path(),
        ws.path(),
        base_url,
        Arc::clone(&recorder),
        true,
    )
    .await?;
    let (_, cancelled, failed) = run_prompt(&engine, "Private", "read note.txt").await?;
    assert!(!cancelled && !failed);
    handle.await?;

    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    assert_eq!(bundle.exchanges.len(), 0);
    assert_eq!(bundle.tool_executions.len(), 0);
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn multi_frame_replay_delivers_incremental_callbacks_and_advances_idle_tracker() -> TestResult
{
    let frames = vec![
        RecordedWireFrame {
            index: 0,
            event: Some("message_start".to_owned()),
            id: None,
            data: r#"{"type":"message_start","message":{"id":"msg_inc","usage":{"input_tokens":10,"output_tokens":1}}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 1,
            event: Some("content_block_start".to_owned()),
            id: None,
            data: r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 2,
            event: Some("content_block_delta".to_owned()),
            id: None,
            data: r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"thought 1 "}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 3,
            event: Some("content_block_delta".to_owned()),
            id: None,
            data: r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"thought 2"}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 4,
            event: Some("content_block_stop".to_owned()),
            id: None,
            data: r#"{"type":"content_block_stop","index":0}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 5,
            event: Some("content_block_start".to_owned()),
            id: None,
            data: r#"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 6,
            event: Some("content_block_delta".to_owned()),
            id: None,
            data: r#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"chunk one "}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 7,
            event: Some("content_block_delta".to_owned()),
            id: None,
            data: r#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"chunk two"}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 8,
            event: Some("message_delta".to_owned()),
            id: None,
            data: r#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":8}}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 9,
            event: Some("message_stop".to_owned()),
            id: None,
            data: r#"{"type":"message_stop"}"#.to_owned(),
            is_plain_json: false,
        },
    ];
    let tools = vec![bistre_core::WireTool::anthropic(
        "read",
        "",
        bistre_core::WireSchema::from_value(&json!({"type": "object"})),
    )];
    let tools_hash = hash_tools_wire(Some(&tools));
    assert_eq!(tools_hash.len(), 64);
    let fp = fingerprint_history_request(
        ProviderDialect::Anthropic,
        TEST_MODEL,
        "",
        &[],
        &tools_hash,
        None,
    );
    let mut rec = ReplayRecorder::new("incremental-callbacks", ReplayLineage::default());
    rec.push_exchange(RecordedProviderExchange {
        exchange_index: 0,
        request_id: "replay:inc".to_owned(),
        dialect: ProviderDialect::Anthropic,
        model: TEST_MODEL.to_owned(),
        request_fingerprint: fp,
        http_status: 200,
        response_headers: Vec::new(),
        frames,
        terminal: ExchangeTerminal::Completed,
    });
    let driver = WireReplayDriver::new(rec.seal()?)?;

    let req = ProviderStreamRequest {
        is_subagent: false,
        run_id: "r1".to_owned(),
        thread_id: "t1".to_owned(),
        request_id: "replay:inc".to_owned(),
        provider_id: "p1".to_owned(),
        dialect: ProviderDialect::Anthropic,
        model: TEST_MODEL.to_owned(),
        system_prompt: String::new(),
        history: Vec::new(),
        tools_wire: bistre_core::WireTool::to_values(&tools),
        reasoning_effort: ReasoningEffort::Medium,
        continuation_tier: None,
        continuation_token: None,
        previous_server_id: None,
    };
    let mut delta_chunks = Vec::new();
    let mut thinking_chunks = Vec::new();
    let out = driver
        .stream_turn_with_callbacks(&req, &mut |d| delta_chunks.push(d.to_owned()), &mut |t| {
            thinking_chunks.push(t.to_owned());
        })
        .await?;
    assert!(delta_chunks.len() > 1);
    assert!(thinking_chunks.len() > 1);
    assert_eq!(out.full_text, "chunk one chunk two");
    assert_eq!(out.thinking_text, "thought 1 thought 2");
    assert_eq!(
        driver.observed_idle_phases(),
        vec!["awaiting_first_delta", "in_thinking", "in_visible_text"]
    );
    driver.assert_exhausted()?;
    Ok(())
}

#[tokio::test]
async fn replay_enforces_allowed_tool_names_on_xml_tool_calls() -> TestResult {
    let frames = vec![
        RecordedWireFrame {
            index: 0,
            event: None,
            id: None,
            data: r#"{"choices":[{"delta":{"content":"<tool_call>{\"name\":\"disallowed_shell\",\"arguments\":{\"cmd\":\"id\"}}</tool_call>"}}]}"#.to_owned(),
            is_plain_json: false,
        },
        RecordedWireFrame {
            index: 1,
            event: None,
            id: None,
            data: r#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#.to_owned(),
            is_plain_json: false,
        },
    ];
    let allowed_tools = vec![bistre_core::WireTool::custom_openai(
        "read",
        "",
        bistre_core::WireSchema::default_object(),
    )];
    let tools_hash = hash_tools_wire(Some(&allowed_tools));
    let fp = fingerprint_history_request(
        ProviderDialect::CustomOpenAi,
        TEST_MODEL,
        "",
        &[],
        &tools_hash,
        None,
    );
    let mut rec = ReplayRecorder::new("allowlist-test", ReplayLineage::default());
    rec.push_exchange(RecordedProviderExchange {
        exchange_index: 0,
        request_id: "replay:allow".to_owned(),
        dialect: ProviderDialect::CustomOpenAi,
        model: TEST_MODEL.to_owned(),
        request_fingerprint: fp,
        http_status: 200,
        response_headers: Vec::new(),
        frames,
        terminal: ExchangeTerminal::Completed,
    });
    let cursor = ReplayCursor::new(rec.seal()?)?;
    let driver = WireReplayDriver::from_cursor(cursor);

    let req = ProviderStreamRequest {
        is_subagent: false,
        run_id: "r1".to_owned(),
        thread_id: "t1".to_owned(),
        request_id: "replay:allow".to_owned(),
        provider_id: "p1".to_owned(),
        dialect: ProviderDialect::CustomOpenAi,
        model: TEST_MODEL.to_owned(),
        system_prompt: String::new(),
        history: Vec::new(),
        tools_wire: bistre_core::WireTool::to_values(&allowed_tools),
        reasoning_effort: ReasoningEffort::default(),
        continuation_tier: None,
        continuation_token: None,
        previous_server_id: None,
    };
    let out = driver.stream_turn(&req).await?;
    assert_eq!(out.tool_calls.len(), 0);
    driver.assert_exhausted()?;
    Ok(())
}

#[tokio::test]
async fn parallel_tool_prefetch_records_canonically_and_replays_deterministically() -> TestResult {
    let turn1 = sse_http_response(
        "",
        concat!(
            "event: response.output_item.added\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_p1\",\"name\":\"read\",\"arguments\":\"\"}}\n\n",
            "event: response.function_call_arguments.delta\n",
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"path\\\":\\\"alpha.txt\\\"}\"}\n\n",
            "event: response.output_item.added\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_p2\",\"name\":\"read\",\"arguments\":\"\"}}\n\n",
            "event: response.function_call_arguments.delta\n",
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":1,\"delta\":\"{\\\"path\\\":\\\"beta.txt\\\"}\"}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        ),
    );
    let turn2 = sse_http_response(
        "",
        concat!(
            "event: response.output_text.delta\n",
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Both files read.\"}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        ),
    );
    let (base_url, handle) = spawn_custom_http_server(vec![turn1, turn2]).await?;

    let ws = TempDir::new()?;
    write_file(ws.path(), "alpha.txt", "ALPHA CONTENT")?;
    write_file(ws.path(), "beta.txt", "BETA CONTENT")?;
    let data_live = TempDir::new()?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "parallel-prefetch",
        ReplayLineage::default(),
    )));
    let live_engine = setup_live_engine(
        data_live.path(),
        ws.path(),
        base_url,
        Arc::clone(&recorder),
        false,
    )
    .await?;
    let (_, cancelled, failed) = run_prompt(&live_engine, "Prefetch Live", "read both").await?;
    assert!(!cancelled && !failed);
    handle.await?;

    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    assert_eq!(bundle.exchanges.len(), 2);
    assert_eq!(bundle.tool_executions.len(), 2);
    let exec_ids: Vec<&str> = bundle
        .tool_executions
        .iter()
        .map(|e| e.call_id.as_str())
        .collect();
    assert_eq!(exec_ids, vec!["call_p1", "call_p2"]);

    std::fs::remove_file(ws.path().join("alpha.txt"))?;
    std::fs::remove_file(ws.path().join("beta.txt"))?;
    let data_replay = TempDir::new()?;
    let driver = Arc::new(WireReplayDriver::new(ReplayBundle::from_verified_json(
        &bundle.to_verified_json()?,
    )?)?);
    let replay_engine =
        setup_replay_engine(data_replay.path(), ws.path(), Arc::clone(&driver)).await?;
    let (replay_tid, r_cancelled, r_failed) =
        run_prompt(&replay_engine, "Prefetch Replay", "read both").await?;
    assert!(!r_cancelled && !r_failed);
    driver.assert_exhausted()?;

    let nodes = replay_engine.storage().list_nodes(&replay_tid)?;
    let reply = nodes
        .iter()
        .rfind(|n| n.role == NodeRole::Assistant)
        .ok_or("missing replayed assistant reply")?;
    assert_eq!(reply.content, "Both files read.");
    live_engine.shutdown().await?;
    replay_engine.shutdown().await?;
    Ok(())
}
