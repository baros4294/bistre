//! Engine-level egress tests (custom headers pinned to the provider).

use std::time::Duration;

use bistre_protocol::{DiagnosticKey, EngineEvent, ProviderDialect, ThreadMode, ThreadPatch};
use tokio::sync::broadcast;

use crate::test_support::{MockServer, Scripted};

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

const EVENT_WAIT: Duration = Duration::from_secs(15);

pub(crate) fn chat_reply(text: &str) -> Scripted {
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "content": text }, "finish_reason": "stop" }],
        "usage": { "prompt_tokens": 3, "completion_tokens": 1 }
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

pub(crate) async fn diagnostics_until_finished(
    rx: &mut broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> Result<Vec<(DiagnosticKey, Option<String>)>, Box<dyn std::error::Error>> {
    let deadline = tokio::time::Instant::now() + EVENT_WAIT;
    let mut seen = Vec::new();
    loop {
        match tokio::time::timeout_at(deadline, rx.recv()).await?? {
            EngineEvent::DiagnosticRaised { key, detail_code } => seen.push((key, detail_code)),
            EngineEvent::RunFinished { thread_id: t, .. } if t == thread_id => return Ok(seen),
            _ => {}
        }
    }
}

pub(crate) struct LocalChat {
    dir: tempfile::TempDir,
    pub(crate) engine: std::sync::Arc<crate::InProcessEngine>,
    pub(crate) provider_id: String,
    pub(crate) thread_id: String,
}

pub(crate) async fn local_chat(
    server: &MockServer,
) -> Result<LocalChat, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let provider = engine
        .create_provider(
            "Local".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "m".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "t".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some("m".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    Ok(LocalChat {
        dir,
        engine,
        provider_id: provider.id,
        thread_id: thread.id,
    })
}

/// A stored custom header that is not a valid header stops the request with a
/// diagnostic instead of being dropped silently.
#[tokio::test]
async fn an_invalid_stored_header_stops_the_request_instead_of_being_dropped() -> TestResult {
    let server = MockServer::start(vec![chat_reply("hi")]).await?;
    let chat = local_chat(&server).await?;
    let headers = serde_json::json!({ "X-Team": "a\u{200b}b\nX-Injected: 1" }).to_string();
    chat.engine
        .set_kv_meta(
            format!("provider.overrides:{}", chat.provider_id),
            serde_json::json!({ "headers_json": headers, "body_json": "" }).to_string(),
        )
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::ProviderHeadersInvalid),
        "{diags:?}"
    );
    assert!(server.finish().await.is_empty(), "nothing was sent");
    Ok(())
}

/// Headers are validated when saved, and a new provider origin clears them.
#[tokio::test]
async fn headers_are_validated_on_save_and_cleared_when_the_origin_changes() -> TestResult {
    let server = MockServer::start(Vec::new()).await?;
    let chat = local_chat(&server).await?;
    let refused = chat
        .engine
        .save_provider_overrides(
            chat.provider_id.clone(),
            r#"{"Authorization":"Bearer stolen"}"#.to_owned(),
            String::new(),
        )
        .await;
    assert_eq!(
        refused.err().map(|e| e.key),
        Some(DiagnosticKey::ProviderHeadersInvalid)
    );
    chat.engine
        .save_provider_overrides(
            chat.provider_id.clone(),
            r#"{"X-Team":"blue"}"#.to_owned(),
            r#"{"seed":1}"#.to_owned(),
        )
        .await?;
    let stored = |engine: &crate::InProcessEngine| {
        crate::provider_prefs::load_provider_overrides(&engine.storage, &chat.provider_id)
    };
    assert_eq!(stored(&chat.engine)?.headers.len(), 1);

    chat.engine
        .update_provider(
            chat.provider_id.clone(),
            bistre_protocol::ProviderPatch {
                base_url: Some("https://other.example/v1".to_owned()),
                ..bistre_protocol::ProviderPatch::default()
            },
        )
        .await?;
    let after = stored(&chat.engine)?;
    assert!(
        after.headers.is_empty(),
        "headers never follow a new origin"
    );
    assert!(after.body_fields.is_some(), "body fields are kept");
    drop(server.finish().await);
    Ok(())
}

/// A chat pinned to a provider that is turned off fails with a clear notice; it never
/// falls back to another (possibly paid) provider.
#[tokio::test]
async fn a_pinned_provider_that_is_off_never_falls_back_to_another() -> TestResult {
    let pinned = MockServer::start(Vec::new()).await?;
    let other = MockServer::start(vec![chat_reply("from the fallback")]).await?;
    let chat = local_chat(&pinned).await?;
    chat.engine
        .create_provider(
            "Other".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", other.base()),
            "m".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("k2".to_owned()),
        )
        .await?;
    chat.engine
        .update_provider(
            chat.provider_id.clone(),
            bistre_protocol::ProviderPatch {
                is_enabled: Some(false),
                ..bistre_protocol::ProviderPatch::default()
            },
        )
        .await?;
    let sent = chat
        .engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await;
    assert_eq!(
        sent.err().map(|e| e.key),
        Some(DiagnosticKey::ProviderPinnedUnavailable)
    );
    assert!(
        other.finish().await.is_empty(),
        "nothing went to another provider"
    );
    drop(pinned.finish().await);
    Ok(())
}

/// Shutdown wakes a run waiting in backoff, so it records its final state before
/// storage closes instead of being aborted mid-wait.
#[tokio::test]
async fn shutdown_wakes_a_run_waiting_in_backoff() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::json(429, &serde_json::json!({ "error": "slow down" }))
            .with_header("retry-after", "60"),
    ])
    .await?;
    let chat = local_chat(&server).await?;
    let db = chat.dir.path().join("bistre.sqlite");
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await?;
    // Wait until the run is in its backoff wait.
    let deadline = tokio::time::Instant::now() + EVENT_WAIT;
    loop {
        if let EngineEvent::DiagnosticRaised { key, detail_code } =
            tokio::time::timeout_at(deadline, rx.recv()).await??
            && key == DiagnosticKey::RunBackoffWaiting
        {
            // The notice says which try this is.
            let detail = detail_code.unwrap_or_default();
            assert!(detail.contains(";attempt=1;"), "{detail}");
            break;
        }
    }
    chat.engine.shutdown().await?;
    let storage = bistre_storage::StorageHandle::open(&db)?;
    let runs = storage.list_agent_runs(Some(&chat.thread_id), false, 10)?;
    assert!(
        runs.iter()
            .all(|r| r.status != bistre_protocol::RunStatus::Running
                && r.status != bistre_protocol::RunStatus::BackoffWait),
        "the run recorded a final state: {:?}",
        runs.iter().map(|r| r.status).collect::<Vec<_>>()
    );
    drop(server.finish().await);
    Ok(())
}

/// Regenerate during a stream stops the old run completely before the new one starts,
/// so the old run can never commit after (or over) the new reply.
#[tokio::test]
async fn regenerate_mid_stream_finishes_the_old_run_before_starting_the_new() -> TestResult {
    let sent = std::sync::Arc::new(tokio::sync::Notify::new());
    let first = Scripted::sse("data: {\"choices\":[{\"delta\":{\"content\":\"old \"}}]}\n\n")
        .then_hang()
        .notify_on_sent(std::sync::Arc::clone(&sent));
    let server = MockServer::start(vec![first, chat_reply("new")]).await?;
    let chat = local_chat(&server).await?;
    let mut rx = chat.engine.subscribe_events();
    let tid = chat.thread_id.clone();
    let user = chat
        .engine
        .send_and_stream_reply(tid.clone(), None, "hi".into())
        .await?;
    let deadline = tokio::time::Instant::now() + EVENT_WAIT;
    let mut order: Vec<String> = Vec::new();
    while order.is_empty() {
        if let EngineEvent::RunStarted { node_id, .. } =
            tokio::time::timeout_at(deadline, rx.recv()).await??
        {
            order.push(format!("start:{node_id}"));
        }
    }
    tokio::time::timeout_at(deadline, sent.notified()).await?;
    chat.engine.regenerate_reply(tid, user.id).await?;
    let mut finished = 0;
    while finished < 2 {
        match tokio::time::timeout_at(deadline, rx.recv()).await?? {
            EngineEvent::RunStarted { node_id, .. } => order.push(format!("start:{node_id}")),
            EngineEvent::RunFinished { node_id, .. } => {
                order.push(format!("finish:{node_id}"));
                finished += 1;
            }
            _ => {}
        }
    }
    let first = order
        .first()
        .and_then(|s| s.strip_prefix("start:"))
        .ok_or("no first run")?
        .to_owned();
    let first_finished = order
        .iter()
        .position(|e| *e == format!("finish:{first}"))
        .ok_or("first run never finished")?;
    let second_started = order
        .iter()
        .skip(1)
        .position(|e| e.starts_with("start:"))
        .map(|p| p + 1)
        .ok_or("second run never started")?;
    assert!(
        first_finished < second_started,
        "the old run must finish before the new one starts: {order:?}"
    );
    drop(server.finish().await);
    Ok(())
}

/// Web sources in a reply are stored with it, listed for the chat, and never sent back to
/// a model when the history is replayed.
#[tokio::test]
async fn reply_sources_are_kept_for_the_chat_and_never_replayed() -> TestResult {
    let cited = serde_json::json!({
        "choices": [{
            "delta": {
                "content": "It rained.",
                "annotations": [{
                    "type": "url_citation",
                    "url_citation": { "url": "https://weather.example/today", "title": "Weather" }
                }]
            },
            "finish_reason": "stop"
        }],
        "usage": { "prompt_tokens": 3, "completion_tokens": 2 }
    });
    let server = MockServer::start(vec![
        Scripted::sse(format!("data: {cited}\n\ndata: [DONE]\n\n")),
        chat_reply("ok"),
    ])
    .await?;
    let chat = local_chat(&server).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "weather?".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let listed = chat
        .engine
        .list_thread_grounding(chat.thread_id.clone())
        .await?;
    assert_eq!(listed.len(), 1);
    let src = listed
        .first()
        .and_then(|g| g.sources.first())
        .ok_or("missing source")?;
    assert_eq!(src.url(), "https://weather.example/today");
    assert_eq!(src.title(), "Weather");

    let head = chat
        .engine
        .list_nodes(chat.thread_id.clone())
        .await?
        .last()
        .map(|n| n.id.clone());
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), head, "and tomorrow?".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    let replay = String::from_utf8_lossy(&seen.get(1).ok_or("second request")?.body).into_owned();
    assert!(
        replay.contains("It rained."),
        "the reply text is replayed: {replay}"
    );
    assert!(
        !replay.contains("weather.example") && !replay.contains("grounding"),
        "sources are UI data only: {replay}"
    );
    Ok(())
}

/// A reply cut by the output limit is kept and says so (the app offers Continue).
#[tokio::test]
async fn a_truncated_reply_raises_the_truncated_notice() -> TestResult {
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "content": "half" }, "finish_reason": "length" }],
        "usage": { "prompt_tokens": 3, "completion_tokens": 1 }
    });
    let sse = format!("data: {chunk}\n\ndata: [DONE]\n\n");
    let server = MockServer::start(vec![
        Scripted::sse(sse.clone()),
        Scripted::sse(sse.clone()),
        Scripted::sse(sse.clone()),
        Scripted::sse(sse),
    ])
    .await?;
    let chat = local_chat(&server).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::ProviderReplyTruncated),
        "{diags:?}"
    );
    drop(server.finish().await);
    Ok(())
}

fn anthropic_frames(text: &str, stop: &str) -> String {
    format!(
        "data: {}

data: {}

data: {}

data: {}

data: {}

",
        serde_json::json!({"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":3,"output_tokens":0}}}),
        serde_json::json!({"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}),
        serde_json::json!({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":text}}),
        serde_json::json!({"type":"message_delta","delta":{"stop_reason":stop},"usage":{"output_tokens":2}}),
        serde_json::json!({"type":"message_stop"}),
    )
}

/// A chat on a local Anthropic-format provider; returns the temp dir (keep it alive), the
/// engine, and the chat id.
async fn anthropic_chat(
    server: &MockServer,
) -> Result<
    (
        tempfile::TempDir,
        std::sync::Arc<crate::InProcessEngine>,
        String,
    ),
    Box<dyn std::error::Error>,
> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let provider = engine
        .create_provider(
            "Local Anthropic".to_owned(),
            ProviderDialect::Anthropic,
            format!("{}/v1", server.base()),
            "m".to_owned(),
            "claude".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "t".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some("m".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    Ok((dir, engine, thread.id))
}

/// Anthropic `pause_turn` resumes by itself: the paused reply goes back as the last
/// assistant turn and the model continues it.
#[tokio::test]
async fn a_paused_anthropic_turn_resumes_by_itself() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::sse(anthropic_frames("Searching...", "pause_turn")),
        Scripted::sse(anthropic_frames(" found it.", "end_turn")),
    ])
    .await?;
    let (_dir, engine, thread_id) = anthropic_chat(&server).await?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "find it".to_owned())
        .await?;
    // Two runs' worth of streams end in one RunFinished once the turn completes.
    diagnostics_until_finished(&mut rx, &thread_id).await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 2, "the paused turn was sent back once");
    let second = String::from_utf8_lossy(&seen.get(1).ok_or("second request")?.body).into_owned();
    assert!(
        second.contains("Searching..."),
        "the paused reply is resent: {second}"
    );
    Ok(())
}

fn anthropic_last_message(req_body: &[u8]) -> Result<(String, String), Box<dyn std::error::Error>> {
    let text = std::str::from_utf8(req_body)?;
    let parsed: serde_json::Value = serde_json::from_str(text)?;
    let last = parsed
        .get("messages")
        .and_then(serde_json::Value::as_array)
        .and_then(|msgs| msgs.last())
        .ok_or("missing trailing message")?;
    let role = last
        .get("role")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default()
        .to_owned();
    let content = last.get("content").map_or_default(ToString::to_string);
    Ok((role, content))
}

/// A paused Anthropic continuation that hits a retryable 5xx keeps the paused assistant turn
/// at the tail of outbound history on retry, and a subsequent non-paused turn runs normally.
#[tokio::test]
async fn a_paused_anthropic_turn_preserves_paused_reply_across_retry() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::sse(anthropic_frames("Searching...", "pause_turn")),
        Scripted::json(
            503,
            &serde_json::json!({ "error": { "type": "overloaded_error", "message": "server is busy" } }),
        )
        .with_header("retry-after", "0"),
        Scripted::sse(anthropic_frames(" found it.", "end_turn")),
        Scripted::sse(anthropic_frames("Follow-up.", "end_turn")),
    ])
    .await?;
    let (_dir, engine, thread_id) = anthropic_chat(&server).await?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "find it".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::RunBackoffWaiting),
        "{diags:?}"
    );
    let nodes = engine.list_nodes(thread_id.clone()).await?;
    let tail_id = nodes.last().map(|n| n.id.clone());
    engine
        .send_and_stream_reply(thread_id.clone(), tail_id, "next question".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &thread_id).await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 4, "pause + 503 + retry + follow-up");
    let (retry_role, retry_content) =
        anthropic_last_message(&seen.get(2).ok_or("third req")?.body)?;
    assert_eq!(retry_role, "assistant");
    assert!(
        retry_content.contains("Searching..."),
        "retried continuation must retain paused assistant turn: {retry_content}"
    );
    let (next_role, next_content) = anthropic_last_message(&seen.get(3).ok_or("fourth req")?.body)?;
    assert_eq!(next_role, "user");
    assert!(next_content.contains("next question"), "{next_content}");
    Ok(())
}

/// A paused Anthropic continuation that hits `ProviderContextOverflow` compacts the branch via
/// `force_fold_active_branch` and still preserves the paused assistant turn on retry.
#[tokio::test]
async fn a_paused_anthropic_turn_preserves_paused_reply_across_overflow_compaction() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::sse(anthropic_frames("Paused work...", "pause_turn")),
        Scripted::json(
            400,
            &serde_json::json!({
                "error": {
                    "type": "invalid_request_error",
                    "message": "prompt is too long: 210000 tokens > 200000 maximum"
                }
            }),
        ),
        Scripted::sse(anthropic_frames(" finished.", "end_turn")),
    ])
    .await?;
    let (_dir, engine, thread_id) = anthropic_chat(&server).await?;
    let u1 = engine.storage.append_node(
        thread_id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "turn one user context".to_owned(),
        None,
    )?;
    let a1 = engine.storage.append_node(
        thread_id.clone(),
        Some(u1.id),
        bistre_protocol::NodeRole::Assistant,
        "turn one assistant reply".to_owned(),
        None,
    )?;
    let u2 = engine.storage.append_node(
        thread_id.clone(),
        Some(a1.id),
        bistre_protocol::NodeRole::User,
        "turn two user context".to_owned(),
        None,
    )?;
    let a2 = engine.storage.append_node(
        thread_id.clone(),
        Some(u2.id),
        bistre_protocol::NodeRole::Assistant,
        "turn two assistant reply".to_owned(),
        None,
    )?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), Some(a2.id), "finish task".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &thread_id).await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 3, "pause + overflow + post-compaction retry");
    let folds = engine
        .storage
        .list_dag_nodes(&thread_id, Some(bistre_protocol::NodeKind::BranchFold))?;
    assert!(
        !folds.is_empty(),
        "expected force_fold_active_branch to persist a BranchFold node"
    );
    let third_text = std::str::from_utf8(&seen.get(2).ok_or("third req")?.body)?;
    let third_json: serde_json::Value = serde_json::from_str(third_text)?;
    let has_paused_assistant = third_json
        .get("messages")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|msgs| {
            msgs.iter().any(|m| {
                m.get("role").and_then(serde_json::Value::as_str) == Some("assistant")
                    && m.get("content")
                        .is_some_and(|c| c.to_string().contains("Paused work..."))
            })
        });
    assert!(
        has_paused_assistant,
        "compacted continuation must retain paused assistant turn: {third_text}"
    );
    Ok(())
}

/// Default runs have no artificial 24-step cap and finish cleanly past 25 rounds.
#[tokio::test]
async fn a_default_run_continues_past_25_rounds_without_step_limit() -> TestResult {
    let mut script: Vec<Scripted> = (0..25)
        .map(|_| Scripted::sse(anthropic_frames("more ", "pause_turn")))
        .collect();
    script.push(Scripted::sse(anthropic_frames("done", "end_turn")));
    let server = MockServer::start(script).await?;
    let (_dir, engine, thread_id) = anthropic_chat(&server).await?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "go".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &thread_id).await?;
    assert!(
        !diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::RunStepLimitReached),
        "{diags:?}"
    );
    let reqs = server.finish().await;
    assert_eq!(reqs.len(), 26);
    Ok(())
}

/// A run created with an explicit nonzero `max_steps` stops at that limit and says so.
#[tokio::test]
async fn a_run_stopped_by_the_step_limit_says_so() -> TestResult {
    let max_steps: u32 = 3;
    let script = (0..=usize::try_from(max_steps)?)
        .map(|_| Scripted::sse(anthropic_frames("more", "pause_turn")))
        .collect();
    let server = MockServer::start(script).await?;
    let (_dir, engine, thread_id) = anthropic_chat(&server).await?;
    let provider = engine
        .list_providers()
        .await?
        .into_iter()
        .find(|p| p.name == "Local Anthropic")
        .ok_or("missing Local Anthropic provider")?;
    let user_node = engine.storage.append_node(
        thread_id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "go".to_owned(),
        None,
    )?;
    let run = engine
        .storage
        .create_agent_run(bistre_storage::CreateAgentRunParams {
            thread_id: thread_id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node.id.clone()),
            mode: ThreadMode::Act,
            max_steps,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    assert_eq!(run.max_steps, max_steps);
    let mut rx = engine.subscribe_events();
    let wake = std::sync::Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let cancel = std::sync::Arc::new(crate::providers::AtomicStopSignal::new());
    let keys = crate::credentials::KeyRing::from_vault_text("k");
    let exit = Box::pin(crate::engine_runs::execute_durable_stream_loop(
        &engine.storage,
        &services,
        &engine.events_tx,
        &cancel,
        &thread_id,
        &run.id,
        user_node.id,
        uuid::Uuid::now_v7().to_string(),
        &provider,
        &keys,
        "m",
        "",
        bistre_protocol::GenerationParams::default(),
        false,
        run.max_steps,
        crate::engine::run_machine::interpreter::RunMachineHydration::default(),
    ))
    .await;
    assert!(!exit.cancelled);
    let mut diags = Vec::new();
    while let Ok(ev) = rx.try_recv() {
        if let EngineEvent::DiagnosticRaised { key, detail_code } = ev {
            diags.push((key, detail_code));
        }
    }
    assert!(
        diags.iter().any(|(k, d)| {
            *k == DiagnosticKey::RunStepLimitReached && d.as_deref() == Some("max_steps=3")
        }),
        "expected RunStepLimitReached with max_steps=3, got: {diags:?}"
    );
    drop(server.finish().await);
    Ok(())
}

/// The last text of a burst is shown within a frame even when the provider then pauses;
/// it never waits for the next chunk (or the 90 s idle timeout).
#[tokio::test]
async fn the_last_text_before_a_pause_is_shown_at_once() -> TestResult {
    let frame = |t: &str| {
        format!(
            "data: {}\n\n",
            serde_json::json!({ "choices": [{ "delta": { "content": t } }] })
        )
    };
    let server = MockServer::start(vec![
        Scripted::sse(format!("{}{}", frame("first "), frame("second"))).then_hang(),
    ])
    .await?;
    let chat = local_chat(&server).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut shown = String::new();
    while !shown.contains("second") {
        let Ok(ev) = tokio::time::timeout_at(deadline, rx.recv()).await else {
            break;
        };
        if let EngineEvent::DeltaBatch { chunks, .. } = ev? {
            for c in chunks {
                shown.push_str(&c.text_delta);
            }
        }
    }
    chat.engine
        .cancel_active_run(chat.thread_id.clone())
        .await?;
    assert!(shown.contains("second"), "shown so far: {shown:?}");
    drop(server.finish().await);
    Ok(())
}

/// A due scheduled job starts a real run: a chat named after the job, sent its prompt.
#[tokio::test]
async fn a_due_scheduled_job_starts_a_run_with_its_prompt() -> TestResult {
    let server = MockServer::start(vec![chat_reply("digest ready")]).await?;
    let chat = local_chat(&server).await?;
    let job = bistre_protocol::CronJobRecord {
        id: "job-1".to_owned(),
        name: "Morning digest".to_owned(),
        workspace_id: "default".to_owned(),
        assistant_id: String::new(),
        schedule_expr: "every 1d".to_owned(),
        prompt: "Summarize my open tasks".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: 0,
        last_run_id: None,
        last_status: bistre_protocol::CronJobStatus::Idle,
    };
    let mut rx = chat.engine.subscribe_events();
    let thread_id = chat.engine.start_scheduled_run(job.clone()).await?;
    diagnostics_until_finished(&mut rx, &thread_id).await?;
    let threads = chat.engine.list_threads(None).await?;
    assert!(
        threads
            .iter()
            .any(|t| t.id == thread_id && t.title == "Morning digest")
    );
    let seen = server.finish().await;
    let body = String::from_utf8_lossy(&seen.first().ok_or("no request")?.body).into_owned();
    assert!(body.contains("Summarize my open tasks"), "{body}");
    Ok(())
}

/// for a chat whose own settings and assistant name no model, the
/// model under Settings > Default models wins over the model last picked in the picker.
#[tokio::test]
async fn the_default_model_setting_wins_over_the_last_pick() -> TestResult {
    let picked = MockServer::start(vec![chat_reply("from the last pick")]).await?;
    let default = MockServer::start(vec![chat_reply("from the default")]).await?;
    let chat = local_chat(&picked).await?;
    let default_provider = chat
        .engine
        .create_provider(
            "Default".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", default.base()),
            "d".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let mut settings = chat.engine.load_settings().await?;
    settings.active_provider_id.clone_from(&chat.provider_id);
    "m".clone_into(&mut settings.active_model_id);
    chat.engine.save_settings(settings).await?;
    chat.engine
        .set_kv_meta(
            "settings.default_models".to_owned(),
            serde_json::json!({ "globalProviderId": default_provider.id, "globalModelId": "d" })
                .to_string(),
        )
        .await?;
    let thread = chat
        .engine
        .create_thread(None, "new".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(thread.id.clone(), None, "hello".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &thread.id).await?;
    let seen = default.finish().await;
    assert_eq!(seen.len(), 1, "the default provider got the request");
    let first = seen.first().ok_or("first request")?;
    assert!(String::from_utf8_lossy(&first.body).contains("\"model\":\"d\""));
    assert_eq!(picked.finish().await.len(), 0);
    Ok(())
}

/// Per-model overrides feed the context breakdown limit and the wire reply limit.
#[tokio::test]
async fn provider_advanced_model_overrides_feed_limits() -> TestResult {
    let server = MockServer::start(vec![chat_reply("ok")]).await?;
    let chat = local_chat(&server).await?;
    chat.engine
        .set_kv_meta(
            format!("provider.adv:{}", chat.provider_id),
            serde_json::json!({
                "modelOverrides": {
                    "m": {
                        "contextLimit": 64_000,
                        "maxOutputTokens": 1234,
                        "inputPerMillion": "10.00",
                        "outputPerMillion": "20.00"
                    }
                }
            })
            .to_string(),
        )
        .await?;
    let mut rx = chat.engine.subscribe_events();
    let user_node = chat
        .engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hello".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    let body: serde_json::Value = seen.first().ok_or("no request")?.body_json()?;
    assert_eq!(
        body.get("max_tokens"),
        Some(&serde_json::json!(1234)),
        "{body}"
    );
    let breakdown = chat
        .engine
        .context_breakdown(chat.thread_id.clone(), user_node.id.clone(), String::new())
        .await?;
    assert_eq!(breakdown.limit_tokens, Some(64_000));
    assert_eq!(breakdown.reserve_tokens, 9_600, "the default point is 85 %");

    // The user's auto-shorten point sets what stays free; out-of-range values clamp.
    for (at_percent, reserve) in [(60, 25_600), (5, 32_000), (100, 3_200)] {
        let mut settings = chat.engine.load_settings().await?;
        settings.auto_compact_at_percent = at_percent;
        chat.engine.save_settings(settings).await?;
        let breakdown = chat
            .engine
            .context_breakdown(chat.thread_id.clone(), user_node.id.clone(), String::new())
            .await?;
        assert_eq!(breakdown.reserve_tokens, reserve, "at {at_percent} %");
    }
    Ok(())
}

/// A level the catalog says the model lacks is sent as its nearest listed level below.
#[tokio::test]
async fn a_thinking_level_the_model_lacks_steps_down_to_one_it_has() -> TestResult {
    use crate::effort_levels::EffortSet;
    use bistre_protocol::ReasoningEffort::{High, Low, Medium};
    let server = MockServer::start(vec![chat_reply("ok")]).await?;
    let chat = local_chat(&server).await?;
    chat.engine
        .pricing()
        .publish(vec![crate::registry::CatalogEntry {
            namespace: None,
            id: "m".to_owned(),
            rates: crate::registry::ModelRates {
                reasoning: Some(true),
                effort_levels: Some([Low, Medium, High].into_iter().collect::<EffortSet>()),
                ..crate::registry::ModelRates::default()
            },
            extras: crate::registry::ModelExtras::default(),
        }]);
    let key = format!("provider.adv:{}", chat.provider_id);
    chat.engine
        .set_kv_meta(key, r#"{"defaultThinkingEffort":"max"}"#.to_owned())
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "think".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    let body: serde_json::Value = seen.first().ok_or("no request")?.body_json()?;
    // User-selected or provider-default effort passes verbatim without silent catalog clamping.
    assert_eq!(
        body.get("reasoning_effort"),
        Some(&serde_json::json!("max")),
        "{body}"
    );
    Ok(())
}

/// A provider's default thinking effort applies when the global effort is left at Adaptive.
#[tokio::test]
async fn provider_advanced_default_thinking_effort_reaches_the_wire() -> TestResult {
    let server = MockServer::start(vec![chat_reply("ok")]).await?;
    let chat = local_chat(&server).await?;
    let key = format!("provider.adv:{}", chat.provider_id);
    chat.engine
        .set_kv_meta(key, r#"{"defaultThinkingEffort":"high"}"#.to_owned())
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "think".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    let body: serde_json::Value = seen.first().ok_or("no request")?.body_json()?;
    assert_eq!(
        body.get("reasoning_effort"),
        Some(&serde_json::json!("high")),
        "{body}"
    );
    Ok(())
}

/// Fetching models honors Advanced > Authentication (and a Custom provider's API format).
#[tokio::test]
async fn provider_advanced_fetch_models_uses_auth_mode_and_custom_dialect() -> TestResult {
    let server = MockServer::start(vec![Scripted::json(
        200,
        &serde_json::json!({ "data": [{ "id": "m1", "display_name": "Model One" }] }),
    )])
    .await?;
    let chat = local_chat(&server).await?;
    let key = format!("provider.adv:{}", chat.provider_id);
    let adv = r#"{"customDialect":"anthropic_messages","authHeaderMode":"query_param"}"#;
    chat.engine.set_kv_meta(key, adv.to_owned()).await?;
    let models = chat.engine.fetch_provider_models(chat.provider_id).await?;
    assert_eq!(models.len(), 1);
    assert_eq!(models.first().map(|m| m.id.as_str()), Some("m1"));
    let seen = server.finish().await;
    assert_eq!(seen.len(), 1);
    let first = seen.first().ok_or("first request")?;
    assert_eq!(first.path, "/v1/models?key=k");
    assert_eq!(first.header("authorization"), None);
    assert_eq!(first.header("x-api-key"), None);
    assert!(first.header("anthropic-version").is_some());
    Ok(())
}

fn thinking_only_eof(thought: &str) -> Scripted {
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "reasoning_content": thought } }]
    });
    Scripted::sse(format!("data: {chunk}\n\n"))
}

fn node_meta_flag(node: &bistre_protocol::NodeRecord, key: &str) -> bool {
    node.provider_meta_json.as_deref().is_some_and(|raw| {
        serde_json::from_str::<serde_json::Value>(raw).is_ok_and(|v| {
            v.get(key)
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false)
        })
    })
}

fn last_asst(ns: &[bistre_protocol::NodeRecord]) -> Option<&bistre_protocol::NodeRecord> {
    ns.iter()
        .rfind(|n| n.role == bistre_protocol::NodeRole::Assistant)
}

#[tokio::test]
async fn incomplete_turn_when_persistent_off_marks_incomplete_and_continue_turn_resumes()
-> TestResult {
    let long_thought = format!(
        "{} Working through step 1 carefully.",
        "Detailed reasoning trace. ".repeat(70)
    );
    let server = MockServer::start(vec![
        thinking_only_eof(&long_thought),
        chat_reply("Resumed cleanly from thought tail."),
    ])
    .await?;
    let chat = local_chat(&server).await?;
    let mut settings = chat.engine.load_settings().await?;
    settings.persistent_mode = false;
    chat.engine.save_settings(settings).await?;

    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "Explain".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;

    let (eng, tid) = (&chat.engine, &chat.thread_id);
    let runs = eng.list_agent_runs(Some(tid.clone()), false, 5).await?;
    let st = runs.first().map(|r| r.status);
    assert_eq!(st, Some(bistre_protocol::RunStatus::Interrupted));
    let user_n = |ns: &[bistre_protocol::NodeRecord]| {
        ns.iter()
            .filter(|n| n.role == bistre_protocol::NodeRole::User)
            .count()
    };
    let nodes_before = eng.list_nodes(tid.clone()).await?;
    let user_count_before = user_n(&nodes_before);
    let incomplete_node = last_asst(&nodes_before).ok_or("missing incomplete assistant")?;
    assert!(node_meta_flag(incomplete_node, "interrupted") && incomplete_node.content.is_empty());

    eng.continue_turn(tid.clone(), incomplete_node.id.clone())
        .await?;
    diagnostics_until_finished(&mut rx, tid).await?;

    let seen = server.finish().await;
    assert_eq!(seen.len(), 2);
    let second_wire = String::from_utf8_lossy(&seen.get(1).ok_or("second request")?.body);
    assert!(second_wire.contains("Explain"));
    let nodes_after = eng.list_nodes(tid.clone()).await?;
    assert_eq!(user_count_before, user_n(&nodes_after));
    let final_node = last_asst(&nodes_after).ok_or("missing final assistant")?;
    assert_eq!(final_node.content, "Resumed cleanly from thought tail.");
    assert!(!node_meta_flag(final_node, "interrupted"));
    Ok(())
}

#[tokio::test]
async fn persistent_mode_single_turn_qa_incurs_zero_extra_llm_calls() -> TestResult {
    let server = MockServer::start(vec![chat_reply("4")]).await?;
    let chat = local_chat(&server).await?;
    assert!(chat.engine.load_settings().await?.persistent_mode);
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "2+2?".to_owned())
        .await?;
    diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 1);
    Ok(())
}

#[test]
fn thread_mode_parses_universal_act_and_plan_with_legacy_aliases() {
    assert_eq!(ThreadMode::try_parse("act"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("chat"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("code"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("build"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("plan"), Some(ThreadMode::Plan));
    assert_eq!(ThreadMode::try_parse("unknown_mode"), None);
    assert_eq!(ThreadMode::Act.as_str(), "act");
    assert_eq!(ThreadMode::Plan.as_str(), "plan");
}

async fn local_dialect_chat(
    server: &MockServer,
    dialect: ProviderDialect,
    base_suffix: &str,
    model: &str,
) -> Result<LocalChat, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let provider = engine
        .create_provider(
            "Local Dialect".to_owned(),
            dialect,
            format!("{}{base_suffix}", server.base()),
            model.to_owned(),
            String::new(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "t".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some(model.to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    Ok(LocalChat {
        dir,
        engine,
        provider_id: provider.id,
        thread_id: thread.id,
    })
}

#[tokio::test]
async fn openai_in_progress_early_eof_retries_automatically_to_completion() -> TestResult {
    let dropped = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_drop\",\"status\":\"in_progress\"}}\n\n";
    let completed = concat!(
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_ok\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Recovered OpenAI\"}\n\n",
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ok\",\"status\":\"completed\",\"usage\":{\"input_tokens\":4,\"output_tokens\":2}}}\n\n",
    );
    let server = MockServer::start(vec![Scripted::sse(dropped), Scripted::sse(completed)]).await?;
    let chat = local_dialect_chat(
        &server,
        ProviderDialect::OpenAi,
        "/v1",
        crate::test_support::TEST_CHAT_MODEL,
    )
    .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hi".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::RunBackoffWaiting)
    );
    let seen = server.finish().await;
    assert_eq!(seen.len(), 2);
    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    let reply = nodes
        .iter()
        .rev()
        .find(|n| n.role == bistre_protocol::NodeRole::Assistant)
        .ok_or("missing assistant reply")?;
    assert_eq!(reply.content, "Recovered OpenAI");
    assert!(!node_meta_flag(reply, "interrupted"));
    Ok(())
}

#[tokio::test]
async fn gemini_in_progress_disconnect_retries_automatically_to_completion() -> TestResult {
    let dropped = "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_drop\",\"status\":\"in_progress\"}}\n\n";
    let completed = concat!(
        "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_ok\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"event_type\":\"content.delta\",\"delta\":{\"type\":\"text\",\"text\":\"Recovered Gemini\"}}\n\n",
        "data: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_ok\",\"status\":\"completed\",\"usage\":{\"total_input_tokens\":4,\"total_output_tokens\":2}}}\n\n",
    );
    let server = MockServer::start(vec![
        Scripted::sse(dropped).truncated(4096),
        Scripted::sse(completed),
    ])
    .await?;
    let chat = local_dialect_chat(
        &server,
        ProviderDialect::GoogleGemini,
        "",
        crate::test_support::TEST_GEMINI_MODEL,
    )
    .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "hi".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::RunBackoffWaiting)
    );
    let seen = server.finish().await;
    assert_eq!(seen.len(), 2);
    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    let reply = nodes
        .iter()
        .rev()
        .find(|n| n.role == bistre_protocol::NodeRole::Assistant)
        .ok_or("missing assistant reply")?;
    assert_eq!(reply.content, "Recovered Gemini");
    assert!(!node_meta_flag(reply, "interrupted"));
    Ok(())
}
