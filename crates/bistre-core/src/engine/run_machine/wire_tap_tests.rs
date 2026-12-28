//! Unit regression tests for `WireExchangeTap` error capture (HTTP 429/500,
//! `idle_timeout`, `stream_io`, SSE parse error) and `Content-Type`-based `is_plain_json`.

use std::sync::{Arc, Mutex};

use bistre_protocol::replay::{ExchangeTerminal, ReplayLineage, ReplayRecorder};
use bistre_protocol::{
    DiagnosticKey, GenerationParams, ProviderDialect, ProviderProfile, ReasoningEffort,
    lock_or_recover,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use crate::credentials::KeyRing;
use crate::engine::run_machine::{
    ProviderStreamRequest, ProviderStreamTransport, WireReplayDriver,
};
use crate::providers::{
    StreamCompletionRequest, StreamRequestOptions, build_http_client, stream_completion,
};

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

const TEST_MODEL: &str = "test-chat-model";

fn test_provider(dialect: ProviderDialect, base_url: String) -> ProviderProfile {
    ProviderProfile {
        id: "prov-tap".to_owned(),
        name: "Tap Mock".to_owned(),
        dialect,
        base_url,
        default_model: TEST_MODEL.to_owned(),
        key_hint: String::new(),
        has_api_key: true,
        is_enabled: true,
        is_builtin: false,
        use_server_state_cache: false,
        icon_slug: String::new(),
        custom_icon_path: String::new(),
        created_at_ms: 0,
        updated_at_ms: 0,
    }
}

fn replay_request(dialect: ProviderDialect) -> ProviderStreamRequest {
    ProviderStreamRequest {
        is_subagent: false,
        run_id: "r1".to_owned(),
        thread_id: "t1".to_owned(),
        request_id: "live:llm".to_owned(),
        provider_id: "prov-tap".to_owned(),
        dialect,
        model: TEST_MODEL.to_owned(),
        system_prompt: String::new(),
        history: Vec::new(),
        tools_wire: Vec::new(),
        reasoning_effort: ReasoningEffort::default(),
        continuation_tier: None,
        continuation_token: None,
        previous_server_id: None,
    }
}

async fn drain_http_request(sock: &mut tokio::net::TcpStream) -> bool {
    let mut raw = Vec::with_capacity(4096);
    let mut buf = [0_u8; 4096];
    let header_end = loop {
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        let Ok(n) = sock.read(&mut buf).await else {
            return false;
        };
        if n == 0 {
            return !raw.is_empty();
        }
        raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
    };
    let head = String::from_utf8_lossy(raw.get(..header_end).unwrap_or(&[]));
    let content_len = head
        .lines()
        .find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.trim()
                .eq_ignore_ascii_case("content-length")
                .then(|| match v.trim().parse::<usize>() {
                    Ok(n) => Some(n),
                    Err(_) => None,
                })
                .flatten()
        })
        .unwrap_or(0);
    while raw.len().saturating_sub(header_end) < content_len {
        let Ok(n) = sock.read(&mut buf).await else {
            return false;
        };
        if n == 0 {
            break;
        }
        raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
    }
    true
}

async fn spawn_raw_http_server(
    raw_response: Vec<u8>,
) -> TestResult<(String, tokio::task::JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = crate::task_spawn::spawn_erased(async move {
        let Ok((mut sock, _)) = listener.accept().await else {
            return;
        };
        if !drain_http_request(&mut sock).await {
            return;
        }
        if sock.write_all(&raw_response).await.is_err() {
            return;
        }
        drop(sock.shutdown().await);
    });
    Ok((format!("http://{addr}/v1"), handle))
}

#[tokio::test]
async fn http_429_and_500_record_real_status_redacted_headers_and_replay_identically() -> TestResult
{
    for (status, reason, expected_key) in [
        (
            429_u16,
            "Too Many Requests",
            DiagnosticKey::ProviderRateLimited,
        ),
        (
            500_u16,
            "Internal Server Error",
            DiagnosticKey::ProviderRequestFailed,
        ),
    ] {
        let body = r#"{"error":{"message":"upstream failure sk-proj-ErrSecret1234567890"}}"#;
        let raw = format!(
            "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nAuthorization: Bearer tok_err_secret_987654321\r\nX-Debug-Hint: sk-ant-HeaderSecret123456\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let (base_url, handle) = spawn_raw_http_server(raw.into_bytes()).await?;
        let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
            format!("http-{status}"),
            ReplayLineage::default(),
        )));
        let opts = StreamRequestOptions {
            private_requests: false,
            replay_recorder: Some(Arc::clone(&recorder)),
            ..StreamRequestOptions::default()
        };
        let cancel = crate::providers::AtomicStopSignal::new();
        let live_err = stream_completion(
            StreamCompletionRequest {
                client: &build_http_client()?,
                provider: &test_provider(ProviderDialect::OpenAi, base_url),
                keys: &KeyRing::from_vault_text("sk-test-key"),
                model: TEST_MODEL,
                system_prompt: "",
                history: &[],
                gen_params: GenerationParams::default(),
                data_dir: None,
                options: &opts,
                cancel_flag: &cancel,
            },
            |_| {},
            |_| {},
        )
        .await
        .err()
        .ok_or("expected HTTP error")?;
        handle.await?;

        assert_eq!(live_err.key, expected_key);
        let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
        let json = bundle.to_verified_json()?;
        assert!(!json.contains("sk-proj-ErrSecret1234567890"));
        assert!(!json.contains("tok_err_secret_987654321"));
        assert!(!json.contains("sk-ant-HeaderSecret123456"));
        let ex = bundle.exchanges.first().ok_or("missing exchange")?;
        assert_eq!(ex.http_status, status);
        assert!(
            matches!(ex.terminal, ExchangeTerminal::HttpError { status: s, .. } if s == status)
        );

        let driver = WireReplayDriver::new(bundle)?;
        let replay_err = driver
            .stream_turn(&replay_request(ProviderDialect::OpenAi))
            .await
            .err()
            .ok_or("replayed HTTP error must fail")?;
        assert_eq!(replay_err.key, live_err.key);
        assert_eq!(replay_err.detail_code, live_err.detail_code);
        driver.assert_exhausted()?;
    }
    Ok(())
}

#[tokio::test]
async fn pre_output_stream_io_records_and_replays_identically() -> TestResult {
    // Declare a non-empty Content-Length and close immediately after the 200 OK headers so
    // every OS-native HTTP stack (libcurl CURLE_PARTIAL_FILE on Linux, WinHTTP truncated-body
    // detection on Windows) delivers the 200 status + headers before failing body reads with
    // `stream_io` (WinHTTP eagerly rejects malformed chunk headers inside WinHttpReceiveResponse
    // before exposing headers via WinHttpQueryHeaders).
    let raw = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 64\r\nConnection: close\r\n\r\n".to_vec();
    let (base_url, handle) = spawn_raw_http_server(raw).await?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "stream-io",
        ReplayLineage::default(),
    )));
    let opts = StreamRequestOptions {
        private_requests: false,
        replay_recorder: Some(Arc::clone(&recorder)),
        ..StreamRequestOptions::default()
    };
    let cancel = crate::providers::AtomicStopSignal::new();
    let live_err = stream_completion(
        StreamCompletionRequest {
            client: &build_http_client()?,
            provider: &test_provider(ProviderDialect::OpenAi, base_url),
            keys: &KeyRing::from_vault_text("sk-test-key"),
            model: TEST_MODEL,
            system_prompt: "",
            history: &[],
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await
    .err()
    .ok_or("expected stream_io error")?;
    handle.await?;

    assert_eq!(live_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(live_err.detail_code.as_deref(), Some("stream_io"));
    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    let ex = bundle.exchanges.first().ok_or("missing exchange")?;
    assert_eq!(ex.http_status, 200);
    assert!(matches!(
        ex.terminal,
        ExchangeTerminal::StreamError {
            retryable: true,
            ..
        }
    ));

    let driver = WireReplayDriver::new(bundle)?;
    let replay_err = driver
        .stream_turn(&replay_request(ProviderDialect::OpenAi))
        .await
        .err()
        .ok_or("replayed stream_io must fail")?;
    assert_eq!(replay_err.key, live_err.key);
    assert_eq!(replay_err.detail_code, live_err.detail_code);
    driver.assert_exhausted()?;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn pre_output_idle_timeout_records_and_replays_identically() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (done_tx, done_rx) = tokio::sync::oneshot::channel::<()>();
    let handle = crate::task_spawn::spawn_erased(async move {
        let Ok((mut sock, _)) = listener.accept().await else {
            return;
        };
        if !drain_http_request(&mut sock).await {
            return;
        }
        let header = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n";
        if sock.write_all(header).await.is_err() {
            return;
        }
        drop(done_rx.await);
    });

    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "idle-timeout",
        ReplayLineage::default(),
    )));
    let opts = StreamRequestOptions {
        private_requests: false,
        replay_recorder: Some(Arc::clone(&recorder)),
        ..StreamRequestOptions::default()
    };
    let cancel = crate::providers::AtomicStopSignal::new();
    let live_err = stream_completion(
        StreamCompletionRequest {
            client: &build_http_client()?,
            provider: &test_provider(ProviderDialect::OpenAi, format!("http://{addr}/v1")),
            keys: &KeyRing::from_vault_text("sk-test-key"),
            model: TEST_MODEL,
            system_prompt: "",
            history: &[],
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await
    .err()
    .ok_or("expected idle_timeout error")?;
    if done_tx.send(()).is_err() {
        return Err("mock server exited before idle timeout completed".into());
    }
    handle.await?;

    assert_eq!(live_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(live_err.detail_code.as_deref(), Some("idle_timeout"));
    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    let driver = WireReplayDriver::new(bundle)?;
    let replay_err = driver
        .stream_turn(&replay_request(ProviderDialect::OpenAi))
        .await
        .err()
        .ok_or("replayed idle_timeout must fail")?;
    assert_eq!(replay_err.key, live_err.key);
    assert_eq!(replay_err.detail_code, live_err.detail_code);
    driver.assert_exhausted()?;
    Ok(())
}

#[tokio::test]
async fn pre_output_sse_parse_error_records_and_replays_identically() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = crate::task_spawn::spawn_erased(async move {
        let Ok((mut sock, _)) = listener.accept().await else {
            return;
        };
        if !drain_http_request(&mut sock).await {
            return;
        }
        let header =
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
        if sock.write_all(header).await.is_err() {
            return;
        }
        let chunk = vec![b'a'; 1024 * 1024];
        for _ in 0..66 {
            if sock.write_all(&chunk).await.is_err() {
                break;
            }
        }
        drop(sock.shutdown().await);
    });

    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "sse-parse-error",
        ReplayLineage::default(),
    )));
    let opts = StreamRequestOptions {
        private_requests: false,
        replay_recorder: Some(Arc::clone(&recorder)),
        ..StreamRequestOptions::default()
    };
    let cancel = crate::providers::AtomicStopSignal::new();
    let live_err = stream_completion(
        StreamCompletionRequest {
            client: &build_http_client()?,
            provider: &test_provider(ProviderDialect::OpenAi, format!("http://{addr}/v1")),
            keys: &KeyRing::from_vault_text("sk-test-key"),
            model: TEST_MODEL,
            system_prompt: "",
            history: &[],
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await
    .err()
    .ok_or("expected sse_buffer_cap error")?;
    handle.await?;

    assert_eq!(live_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(live_err.detail_code.as_deref(), Some("sse_buffer_cap"));
    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    let driver = WireReplayDriver::new(bundle)?;
    let replay_err = driver
        .stream_turn(&replay_request(ProviderDialect::OpenAi))
        .await
        .err()
        .ok_or("replayed sse_buffer_cap must fail")?;
    assert_eq!(replay_err.key, live_err.key);
    assert_eq!(replay_err.detail_code, live_err.detail_code);
    driver.assert_exhausted()?;
    Ok(())
}

#[tokio::test]
async fn single_frame_sse_without_trailing_blank_line_records_is_plain_json_false() -> TestResult {
    let body = r#"data: {"candidates":[{"content":{"parts":[{"text":"Single frame SSE"}]},"finishReason":"STOP"}]}"#;
    let raw = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let (base_url, handle) = spawn_raw_http_server(raw.into_bytes()).await?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "single-frame-sse",
        ReplayLineage::default(),
    )));
    let opts = StreamRequestOptions {
        private_requests: false,
        replay_recorder: Some(Arc::clone(&recorder)),
        ..StreamRequestOptions::default()
    };
    let cancel = crate::providers::AtomicStopSignal::new();
    let live_out = stream_completion(
        StreamCompletionRequest {
            client: &build_http_client()?,
            provider: &test_provider(ProviderDialect::GoogleGemini, base_url),
            keys: &KeyRing::from_vault_text("sk-test-key"),
            model: TEST_MODEL,
            system_prompt: "",
            history: &[],
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    handle.await?;

    assert_eq!(live_out.full_text, "Single frame SSE");
    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    let ex = bundle.exchanges.first().ok_or("missing exchange")?;
    assert_eq!(ex.frames.len(), 1);
    let frame = ex.frames.first().ok_or("missing frame")?;
    assert!(!frame.is_plain_json);

    let driver = WireReplayDriver::new(bundle)?;
    let replay_out = driver
        .stream_turn(&replay_request(ProviderDialect::GoogleGemini))
        .await?;
    assert_eq!(replay_out.full_text, "Single frame SSE");
    assert!(!replay_out.plain_json_response);
    driver.assert_exhausted()?;
    Ok(())
}

#[test]
fn hash_tools_wire_matches_value_array_canonical_digest() {
    use bistre_protocol::replay::digest_canonical_json;
    use serde_json::{Value, json};

    use crate::agent_tools::{WireSchema, WireTool};

    assert_eq!(
        super::hash_tools_wire(None),
        digest_canonical_json(&Value::Array(Vec::new()))
    );
    assert_eq!(
        super::hash_tools_wire(Some(&[])),
        digest_canonical_json(&Value::Array(Vec::new()))
    );

    let tools = vec![
        WireTool::openai(
            "read",
            "Read file",
            WireSchema::from_value(&json!({"z": 1, "a": true})),
        ),
        WireTool::openai(
            "write",
            "Write file",
            WireSchema::from_value(&json!({"b": [2, 1], "a": "ok"})),
        ),
    ];
    let expected_values = vec![
        json!({"type": "function", "name": "read", "description": "Read file", "parameters": {"z": 1, "a": true}}),
        json!({"type": "function", "name": "write", "description": "Write file", "parameters": {"b": [2, 1], "a": "ok"}}),
    ];
    assert_eq!(
        super::hash_tools_wire(Some(&tools)),
        digest_canonical_json(&Value::Array(expected_values))
    );
    assert_eq!(super::hash_tools_wire(Some(&tools)).len(), 64);
}
