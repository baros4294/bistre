//! End-to-end engine tests for dual-lane steering: tool-boundary `steer` injection,
//! end-of-turn `follow_up` draining, non-destructive `promote_steering`, and race-safe `take_steering_message`.

use std::time::Duration;

use bistre_protocol::{
    AttachmentInput, ContextMentionKind, EngineEvent, NodeRole, ProviderDialect,
    ResolvedContextItem, SteeringLane, ThreadMode,
};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use crate::{InProcessEngine, http_clients};

type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn setup_loopback_engine(
    addr: std::net::SocketAddr,
) -> Result<(tempfile::TempDir, std::sync::Arc<InProcessEngine>, String), Box<dyn std::error::Error>>
{
    let dir = tempdir()?;
    let ws = dir.path().join("workspace");
    std::fs::create_dir_all(&ws)?;
    for idx in 1..=2 {
        bistre_protocol::atomic_write_bytes(
            &ws.join(format!("note_{idx}.txt")),
            format!("contents of note {idx}\n").as_bytes(),
        )?;
    }
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        ws.to_string_lossy().into_owned(),
    )?;
    let provider = engine
        .create_provider(
            "Dual-Lane Loopback".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "test-chat-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = provider.id;
    settings.active_model_id = "test-chat-model".to_owned();
    engine.storage().save_settings(settings)?;
    let thread = engine
        .create_thread(
            None,
            "Dual-Lane Steering".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    Ok((dir, engine, thread.id))
}

async fn write_sse(socket: &mut tokio::net::TcpStream, body: &str) {
    let resp = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    assert!(socket.write_all(resp.as_bytes()).await.is_ok());
}

fn spawn_steering_sse_server(
    listener: TcpListener,
    turn0_tx: tokio::sync::oneshot::Sender<()>,
    queued_rx: tokio::sync::oneshot::Receiver<()>,
) -> crate::task_spawn::ErasedJoinHandle<Vec<String>> {
    let mut turn0_tx = Some(turn0_tx);
    let mut queued_rx = Some(queued_rx);
    crate::task_spawn::spawn_erased_value(async move {
        let mut req_bodies = Vec::new();
        for turn in 0..3 {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let mut req_buf = Vec::with_capacity(8192);
            let mut chunk = [0_u8; 8192];
            let mut header_end: Option<usize> = None;
            let mut declared_len: usize = 0;
            while let Ok(n) = socket.read(&mut chunk).await {
                if n == 0 {
                    break;
                }
                req_buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
                if header_end.is_none()
                    && let Some(pos) = req_buf.windows(4).position(|w| w == b"\r\n\r\n")
                {
                    header_end = Some(pos + 4);
                    let head = String::from_utf8_lossy(req_buf.get(..pos).unwrap_or_default());
                    declared_len = head
                        .lines()
                        .filter_map(|l| l.split_once(':'))
                        .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
                        .and_then(|(_, v)| match v.trim().parse::<usize>() {
                            Ok(len) => Some(len),
                            Err(_) => None,
                        })
                        .unwrap_or(0);
                }
                if let Some(body_start) = header_end
                    && req_buf.len().saturating_sub(body_start) >= declared_len
                {
                    break;
                }
            }
            req_bodies.push(String::from_utf8_lossy(&req_buf).into_owned());
            if turn == 0 {
                if let Some(tx) = turn0_tx.take() {
                    assert!(tx.send(()).is_ok());
                }
                if let Some(rx) = queued_rx.take() {
                    assert!(
                        tokio::time::timeout(Duration::from_secs(5), rx)
                            .await
                            .is_ok()
                    );
                }
                let body = concat!(
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[",
                    "{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note_1.txt\\\"}\"}},",
                    "{\"index\":1,\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note_2.txt\\\"}\"}}",
                    "]}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n",
                    "data: [DONE]\n\n"
                );
                write_sse(&mut socket, body).await;
            } else {
                let body = format!(
                    "data: {{\"choices\":[{{\"delta\":{{\"content\":\"Reply {turn}\"}}}}]}}\n\n\
                     data: [DONE]\n\n"
                );
                write_sse(&mut socket, &body).await;
            }
        }
        req_bodies
    })
}

#[tokio::test]
async fn tool_boundary_steer_skips_remaining_tools() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (_dir, engine, thread_id) = setup_loopback_engine(addr).await?;
    let (turn0_tx, turn0_rx) = tokio::sync::oneshot::channel::<()>();
    let (queued_tx, queued_rx) = tokio::sync::oneshot::channel::<()>();
    let server = spawn_steering_sse_server(listener, turn0_tx, queued_rx);

    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "Inspect both notes".to_owned())
        .await?;
    assert!(
        tokio::time::timeout(Duration::from_secs(5), turn0_rx)
            .await
            .is_ok()
    );

    // Queue BOTH a steer message (tool-boundary) and a follow_up message (end-of-turn).
    engine
        .enqueue_steering(
            thread_id.clone(),
            "Skip note 2 and pivot now".to_owned(),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    engine
        .enqueue_steering(
            thread_id.clone(),
            "Final summary after reply".to_owned(),
            SteeringLane::FollowUp,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    assert!(queued_tx.send(()).is_ok());

    let mut finished_cancelled = None;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Ok(EngineEvent::RunFinished {
            thread_id: tid,
            cancelled,
            ..
        })) = tokio::time::timeout(Duration::from_millis(250), rx.recv()).await
            && tid == thread_id
        {
            finished_cancelled = Some(cancelled);
            break;
        }
    }
    assert_eq!(finished_cancelled, Some(false));
    let reqs = server.await?;
    assert_eq!(reqs.len(), 3);
    // Turn 1 request receives tool 1 result + tool 2 skipped + steer message, NOT follow_up yet.
    assert!(
        reqs.get(1)
            .is_some_and(|r| r.contains("Skip note 2 and pivot now"))
    );
    assert!(
        reqs.get(1)
            .is_some_and(|r| !r.contains("Final summary after reply"))
    );
    // Turn 2 request receives the follow_up message after Reply 1 completed.
    assert!(
        reqs.get(2)
            .is_some_and(|r| r.contains("Final summary after reply"))
    );

    let nodes = engine.list_nodes(thread_id.clone()).await?;
    let tool_nodes: Vec<_> = nodes.iter().filter(|n| n.role == NodeRole::Tool).collect();
    assert_eq!(tool_nodes.len(), 2);
    assert!(
        tool_nodes
            .first()
            .is_some_and(|n| n.content.contains("contents of note 1"))
    );
    assert!(
        tool_nodes
            .get(1)
            .is_some_and(|n| n.content.contains("Skipped"))
    );
    assert_eq!(engine.list_pending_steering(thread_id).await?, []);
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}

#[tokio::test]
async fn promote_steering_take_preserves_run() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let thread = engine
        .create_thread(
            None,
            "Promote & Take".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let item = engine
        .enqueue_steering(
            thread.id.clone(),
            "Queued follow-up".to_owned(),
            SteeringLane::FollowUp,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    assert_eq!(item.lane, SteeringLane::FollowUp);

    let promoted = engine.promote_steering(item.id.clone()).await?;
    assert_eq!(promoted.as_ref().map(|m| m.lane), Some(SteeringLane::Steer));

    let pulled = engine
        .take_steering_message(thread.id.clone(), Some(item.id.clone()))
        .await?;
    assert_eq!(
        pulled.as_ref().map(|m| m.content.as_str()),
        Some("Queued follow-up")
    );
    // Second take after already removed returns None cleanly.
    let race = engine
        .take_steering_message(thread.id.clone(), Some(item.id))
        .await?;
    assert_eq!(race, None);
    assert_eq!(engine.list_pending_steering(thread.id).await?, []);
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}

#[tokio::test]
async fn steering_preserves_attachments_context() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (dir, engine, thread_id) = setup_loopback_engine(addr).await?;
    let att_path = dir.path().join("trace.log");
    bistre_protocol::atomic_write_bytes(&att_path, b"panic at line 42\n")?;
    let att_input = AttachmentInput {
        name: "trace.log".to_owned(),
        mime_type: "text/plain".to_owned(),
        local_path: att_path.to_string_lossy().into_owned(),
    };
    let ctx_item = ResolvedContextItem {
        kind: ContextMentionKind::File,
        target: "note_1.txt".to_owned(),
        label: "note_1.txt".to_owned(),
        content: "contents of note 1".to_owned(),
        truncated: false,
        ok: true,
        error_detail: None,
    };

    // Attachment-only item persists and round-trips through take_steering_message.
    let pulled_att = engine
        .enqueue_steering(
            thread_id.clone(),
            String::new(),
            SteeringLane::FollowUp,
            vec![att_input.clone()],
            Vec::new(),
        )
        .await?;
    assert_eq!(pulled_att.content, "");
    assert!(pulled_att.attachments_json.contains("trace.log"));
    let taken = engine
        .take_steering_message(thread_id.clone(), Some(pulled_att.id))
        .await?;
    assert!(taken.is_some_and(|m| m.attachments_json.contains("trace.log")));

    // Mid-run injection: attachment-only steer + text-with-context follow_up.
    let (turn0_tx, turn0_rx) = tokio::sync::oneshot::channel::<()>();
    let (queued_tx, queued_rx) = tokio::sync::oneshot::channel::<()>();
    let server = spawn_steering_sse_server(listener, turn0_tx, queued_rx);
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "Start".to_owned())
        .await?;
    assert!(
        tokio::time::timeout(Duration::from_secs(5), turn0_rx)
            .await
            .is_ok()
    );
    engine
        .enqueue_steering(
            thread_id.clone(),
            String::new(),
            SteeringLane::Steer,
            vec![att_input],
            Vec::new(),
        )
        .await?;
    engine
        .enqueue_steering(
            thread_id.clone(),
            "Check @note_1.txt".to_owned(),
            SteeringLane::FollowUp,
            Vec::new(),
            vec![ctx_item],
        )
        .await?;
    assert!(queued_tx.send(()).is_ok());

    let mut finished = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Ok(EngineEvent::RunFinished {
            thread_id: tid,
            cancelled: false,
            ..
        })) = tokio::time::timeout(Duration::from_millis(250), rx.recv()).await
            && tid == thread_id
        {
            finished = true;
            break;
        }
    }
    assert!(finished);
    let reqs = server.await?;
    assert!(
        reqs.get(1)
            .is_some_and(|r| r.contains("panic at line 42") || r.contains("trace.log"))
    );
    assert!(
        reqs.get(2)
            .is_some_and(|r| r.contains("contents of note 1") && r.contains("Check @note_1.txt"))
    );
    let nodes = engine.list_nodes(thread_id).await?;
    let user_nodes: Vec<_> = nodes.iter().filter(|n| n.role == NodeRole::User).collect();
    assert!(user_nodes.iter().any(|n| {
        n.content.contains("[Attachment: trace.log")
            && n.provider_meta_json
                .as_deref()
                .is_some_and(|m| m.contains("\"attachments\"") && m.contains("trace.log"))
    }));
    assert!(user_nodes.iter().any(|n| {
        n.content == "Check @note_1.txt"
            && n.provider_meta_json
                .as_deref()
                .is_some_and(|m| m.contains("\"context_attachments\"") && m.contains("note_1.txt"))
    }));
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}
