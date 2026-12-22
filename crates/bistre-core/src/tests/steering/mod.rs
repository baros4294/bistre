//! End-to-end engine tests for dual-lane steering: tool-boundary `steer` injection,
//! end-of-turn `follow_up` draining, non-destructive `promote_steering`, and race-safe `take_steering_message`.

use std::time::Duration;

use bistre_protocol::{EngineEvent, NodeRole, ProviderDialect, SteeringLane, ThreadMode};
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
    engine.save_settings(settings).await?;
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
) -> tokio::task::JoinHandle<Vec<String>> {
    let mut turn0_tx = Some(turn0_tx);
    let mut queued_rx = Some(queued_rx);
    tokio::spawn(async move {
        let mut req_bodies = Vec::new();
        for turn in 0..3 {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let mut buf = vec![0_u8; 32768];
            let n = socket.read(&mut buf).await.unwrap_or(0);
            req_bodies.push(String::from_utf8_lossy(buf.get(..n).unwrap_or_default()).into_owned());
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
async fn tool_boundary_steer_skips_unstarted_tools_and_preserves_follow_up_until_reply_done()
-> TestResult {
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
        )
        .await?;
    engine
        .enqueue_steering(
            thread_id.clone(),
            "Final summary after reply".to_owned(),
            SteeringLane::FollowUp,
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
async fn promote_steering_and_race_safe_take_work_without_cancelling_run() -> TestResult {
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
