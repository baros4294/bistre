//! Unit and integration tests for cursor-bearing broadcast delivery and batched IPC writes.

use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll};

use bistre_ipc_client::framing::read_ipc_frame_when_ready;
use bistre_protocol::{
    BistreResult, CursorEventRecord, DaemonEventFrame, DiagnosticKey, EngineEvent,
    EventStreamCursor, NodeRole, RunStepStatus, ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::{
    AtomicAssistantCommit, AtomicToolPostDispatch, AtomicToolPreDispatch, AtomicTurnFinalization,
    CreateAgentRunParams, ToolIntentState, ToolStepSettlement,
};
use tokio::io::AsyncWrite;

use super::*;
use bistre_core::InProcessEngine;

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

struct CountingWriter {
    bytes: Vec<u8>,
    write_calls: usize,
    flush_calls: usize,
}

impl CountingWriter {
    fn new() -> Self {
        Self {
            bytes: Vec::new(),
            write_calls: 0,
            flush_calls: 0,
        }
    }

    fn reset_counts(&mut self) {
        self.bytes.clear();
        self.write_calls = 0;
        self.flush_calls = 0;
    }
}

impl AsyncWrite for CountingWriter {
    fn poll_write(
        mut self: Pin<&mut Self>,
        _cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        self.write_calls = self.write_calls.saturating_add(1);
        self.bytes.extend_from_slice(buf);
        Poll::Ready(Ok(buf.len()))
    }

    fn poll_flush(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        self.flush_calls = self.flush_calls.saturating_add(1);
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

struct CountingEventSource<'a> {
    engine: &'a InProcessEngine,
    replay_calls: AtomicUsize,
}

impl<'a> CountingEventSource<'a> {
    fn new(engine: &'a InProcessEngine) -> Self {
        Self {
            engine,
            replay_calls: AtomicUsize::new(0),
        }
    }

    fn replay_calls(&self) -> usize {
        self.replay_calls.load(Ordering::SeqCst)
    }
}

impl EventStreamSource for CountingEventSource<'_> {
    fn latest_event_cursor(&self) -> BoxFuture<'_, BistreResult<EventStreamCursor>> {
        self.engine.latest_event_cursor()
    }

    fn replay_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<CursorEventRecord>>> {
        self.replay_calls.fetch_add(1, Ordering::SeqCst);
        self.engine.replay_events_after(after_cursor, limit)
    }

    fn subscribe_events(&self) -> EngineEventReceiver {
        self.engine.subscribe_events()
    }
}

async fn decode_all_frames(bytes: Vec<u8>, count: usize) -> TestResult<Vec<DaemonEventFrame>> {
    let mut cursor = std::io::Cursor::new(bytes);
    let mut frames = Vec::with_capacity(count);
    for _ in 0..count {
        frames.push(read_ipc_frame_when_ready(&mut cursor).await?);
    }
    assert_eq!(cursor.position(), u64::try_from(cursor.get_ref().len())?);
    Ok(frames)
}

#[test]
fn bcast_ev_stop_bad_cursor_pairing() {
    let delta = EngineEvent::ThinkingDelta {
        thread_id: "t1".to_owned(),
        node_id: "n1".to_owned(),
        delta: "hi".to_owned(),
    };
    assert_eq!(BroadcastEvent::persisted(delta, 7).persisted_cursor(), None);

    let diag = EngineEvent::DiagnosticRaised {
        key: DiagnosticKey::InternalError,
        detail_code: None,
    };
    assert_eq!(
        BroadcastEvent::persisted(diag.clone(), 0).persisted_cursor(),
        None
    );
    assert_eq!(
        BroadcastEvent::persisted(diag, 5).persisted_cursor(),
        Some(5)
    );
}

#[tokio::test]
async fn handle_live_burst_flush_64() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let source = CountingEventSource::new(&engine);
    let (tx, rx_raw) = broadcast::channel::<BroadcastEvent>(128);
    let mut rx = EngineEventReceiver::from_broadcast(rx_raw);
    for i in 1..64_u32 {
        assert!(
            tx.send(BroadcastEvent::live(EngineEvent::ThinkingDelta {
                thread_id: "t1".to_owned(),
                node_id: format!("n{i}"),
                delta: format!("d{i}"),
            }))
            .is_ok()
        );
    }
    let first = EngineEvent::ThinkingDelta {
        thread_id: "t1".to_owned(),
        node_id: "n0".to_owned(),
        delta: "d0".to_owned(),
    };
    let mut ring = StreamingEventRing::new(STREAM_RING_SLOTS, STREAM_RING_BYTES);
    let mut writer = CountingWriter::new();
    let mut state = EventStreamCursor::new(77, 0);
    let mut scratch = Vec::new();

    handle_live_burst(
        &source,
        &mut rx,
        &mut ring,
        &mut writer,
        77,
        &mut state,
        first,
        &mut scratch,
    )
    .await?;

    assert_eq!(writer.write_calls, 1);
    assert_eq!(writer.flush_calls, 1);
    assert_eq!(source.replay_calls(), 0);
    let frames = decode_all_frames(writer.bytes, 64).await?;
    assert_eq!(frames.len(), 64);
    Ok(())
}

#[tokio::test]
async fn replay_flush_200_ev_page_one() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    for i in 1..=200_u32 {
        engine.storage().append_engine_event_log(
            None,
            &EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::ProviderStreamInterrupted,
                detail_code: Some(format!("p{i}")),
            },
        )?;
    }
    let source = CountingEventSource::new(&engine);
    let mut writer = CountingWriter::new();
    let mut scratch = Vec::new();
    let reached = replay(
        &source,
        EventStreamCursor::new(100, 0),
        100,
        &mut writer,
        &mut scratch,
    )
    .await?;

    assert_eq!(reached, EventStreamCursor::new(100, 200));
    assert_eq!(writer.write_calls, 1);
    assert_eq!(writer.flush_calls, 1);
    let frames = decode_all_frames(writer.bytes, 200).await?;
    assert_eq!(frames.first().map(|f| f.cursor), Some(1));
    assert_eq!(frames.last().map(|f| f.cursor), Some(200));
    Ok(())
}

#[tokio::test]
async fn saved_no_gap_paths_deliver() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let thread = engine
        .storage()
        .create_thread(None, "NoGap", ThreadMode::Act, None, None)?;
    let user = engine.storage().append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "prompt".to_owned(),
        None,
    )?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user.id.clone()),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        max_steps: 4,
        worktree_path: None,
    })?;
    let source = CountingEventSource::new(&engine);
    let mut rx = source.subscribe_events();
    let mut state = active_cursor(&source, 500).await?;
    let mut writer = CountingWriter::new();
    let mut scratch = Vec::new();

    // 1. emit_logged
    engine.emit_logged_for_test(
        Some(thread.id.clone()),
        EngineEvent::NodeCommitted { node: user.clone() },
    );
    let env1 = rx.recv_envelope().await?;
    deliver_live_logged_event(&source, &mut writer, 500, &mut state, env1, &mut scratch).await?;
    assert_eq!(state.cursor, 1);

    // 2. commit_assistant_turn_atomic
    let committed = engine
        .storage()
        .commit_assistant_turn_atomic(AtomicAssistantCommit {
            run_id: run.id.clone(),
            thread_id: thread.id.clone(),
            parent_id: Some(user.id.clone()),
            source_node_id: None,
            content: "assistant intact body".to_owned(),
            provider_meta_json: None,
            created_at_ms: 1_000,
            finalization: AtomicTurnFinalization {
                run_completion: None,
                wallet_settlement: None,
                log_events: true,
            },
        })?;
    engine.emit_with_cursor_for_test(
        EngineEvent::NodeCommitted {
            node: committed.node.clone(),
        },
        committed.node_cursor,
    );
    let env2 = rx.recv_envelope().await?;
    deliver_live_logged_event(&source, &mut writer, 500, &mut state, env2, &mut scratch).await?;
    assert_eq!(state.cursor, 2);

    // 3. commit_tool_post_dispatch
    let step = engine
        .storage()
        .commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: run.id.clone(),
            step_index: 1,
            tool_call_id: "c1".to_owned(),
            tool_name: "read_file".to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            idempotency_key: format!("{}:tool:c1", run.id),
            arguments_json: "{}".to_owned(),
            replay_safe: true,
            now_ms: 1_001,
        })?;
    let (tool_node, tool_cursor) =
        engine
            .storage()
            .commit_tool_post_dispatch(AtomicToolPostDispatch {
                run_id: run.id.clone(),
                thread_id: thread.id.clone(),
                parent_id: Some(committed.node.id.clone()),
                tool_call_id: "c1".to_owned(),
                intent_state: Some(ToolIntentState::Completed),
                step: ToolStepSettlement::UpdateExisting {
                    step_id: step.id,
                    status: RunStepStatus::Completed,
                    output_json: r#"{"ok":true}"#.to_owned(),
                    duration_ms: 3,
                },
                node_content: "tool intact output".to_owned(),
                provider_meta_json: None,
                now_ms: 1_004,
            })?;
    engine.emit_with_cursor_for_test(
        EngineEvent::NodeCommitted { node: tool_node },
        Some(tool_cursor),
    );
    let env3 = rx.recv_envelope().await?;
    deliver_live_logged_event(&source, &mut writer, 500, &mut state, env3, &mut scratch).await?;
    assert_eq!(state.cursor, 3);
    assert_eq!(source.replay_calls(), 0);

    let frames = decode_all_frames(writer.bytes, 3).await?;
    assert_eq!(
        frames.iter().map(|f| f.cursor).collect::<Vec<_>>(),
        vec![1, 2, 3]
    );
    assert!(matches!(
        frames.get(1).and_then(|f| f.event.as_ref()),
        Some(EngineEvent::NodeCommitted { node }) if node.content == "assistant intact body"
    ));
    assert!(matches!(
        frames.get(2).and_then(|f| f.event.as_ref()),
        Some(EngineEvent::NodeCommitted { node }) if node.content == "tool intact output"
    ));
    Ok(())
}

#[tokio::test]
async fn cursor_gap_epoch_reset_replay() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let thread = engine
        .storage()
        .create_thread(None, "Gap", ThreadMode::Act, None, None)?;
    let node = engine.storage().append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        "live content survives gap".to_owned(),
        None,
    )?;
    let source = CountingEventSource::new(&engine);
    let mut rx = source.subscribe_events();
    let mut state = active_cursor(&source, 700).await?;
    let mut writer = CountingWriter::new();
    let mut scratch = Vec::new();

    // Persist two missed rows without broadcasting so cursor jumps from 0 -> 3.
    for tag in ["missed_1", "missed_2"] {
        engine.storage().append_engine_event_log(
            Some(thread.id.clone()),
            &EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::ProviderStreamInterrupted,
                detail_code: Some(tag.to_owned()),
            },
        )?;
    }
    engine.emit_logged_for_test(
        Some(thread.id.clone()),
        EngineEvent::NodeCommitted { node: node.clone() },
    );
    let gap_env = rx.recv_envelope().await?;
    deliver_live_logged_event(&source, &mut writer, 700, &mut state, gap_env, &mut scratch).await?;
    assert_eq!(state, EventStreamCursor::new(700, 3));
    assert_eq!(source.replay_calls(), 1);
    assert_eq!(writer.write_calls, 1);
    let gap_frames = decode_all_frames(std::mem::take(&mut writer.bytes), 3).await?;
    assert_eq!(
        gap_frames.iter().map(|f| f.cursor).collect::<Vec<_>>(),
        vec![1, 2, 3]
    );
    assert!(matches!(
        gap_frames.get(2).and_then(|f| f.event.as_ref()),
        Some(EngineEvent::NodeCommitted { node: delivered }) if delivered.content == "live content survives gap"
    ));

    // Simulate an epoch reset (stale subscriber epoch) and deliver cursor 4 with intact content.
    writer.reset_counts();
    state = EventStreamCursor::new(699, 99);
    let node2 = engine.storage().append_node(
        thread.id.clone(),
        Some(node.id),
        NodeRole::Assistant,
        "live content survives epoch reset".to_owned(),
        None,
    )?;
    engine.emit_logged_for_test(Some(thread.id), EngineEvent::NodeCommitted { node: node2 });
    let reset_env = rx.recv_envelope().await?;
    deliver_live_logged_event(
        &source,
        &mut writer,
        700,
        &mut state,
        reset_env,
        &mut scratch,
    )
    .await?;
    assert_eq!(state, EventStreamCursor::new(700, 4));
    assert_eq!(source.replay_calls(), 2);
    assert_eq!(writer.write_calls, 1);
    let reset_frames = decode_all_frames(writer.bytes, 4).await?;
    assert_eq!(
        reset_frames.iter().map(|f| f.cursor).collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
    assert!(matches!(
        reset_frames.get(3).and_then(|f| f.event.as_ref()),
        Some(EngineEvent::NodeCommitted { node: delivered })
            if delivered.content == "live content survives epoch reset"
    ));
    Ok(())
}

#[test]
fn latest_ev_cursor_live_no_gap() -> TestResult {
    use std::future::Future;
    use std::sync::mpsc;
    use std::task::Waker;
    use std::time::Duration;

    struct BlockingPoolGate {
        release_tx: mpsc::Sender<()>,
        blocker: bistre_runtime::task_spawn::ErasedJoinHandle<()>,
    }

    impl BlockingPoolGate {
        fn acquire() -> TestResult<Self> {
            let (started_tx, started_rx) = mpsc::channel::<()>();
            let (release_tx, release_rx) = mpsc::channel::<()>();
            let blocker = bistre_runtime::task_spawn::spawn_blocking_erased(move || {
                assert!(started_tx.send(()).is_ok(), "blocker must signal start");
                assert!(
                    release_rx.recv_timeout(Duration::from_secs(5)).is_ok(),
                    "async side must release blocking pool"
                );
            });
            started_rx.recv_timeout(Duration::from_secs(5))?;
            Ok(Self {
                release_tx,
                blocker,
            })
        }

        async fn release(self) -> TestResult {
            self.release_tx.send(())?;
            self.blocker.await?;
            Ok(())
        }
    }

    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), None)?;
        let thread =
            engine
                .storage()
                .create_thread(None, "InlineCursor", ThreadMode::Act, None, None)?;
        let node = engine.storage().append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "inline fast path".to_owned(),
            None,
        )?;
        let source = CountingEventSource::new(&engine);
        let mut rx = source.subscribe_events();
        let mut state = active_cursor(&source, 900).await?;
        let mut writer = CountingWriter::new();
        let mut scratch = Vec::new();

        engine.emit_logged_for_test(Some(thread.id), EngineEvent::NodeCommitted { node });
        let env = rx.recv_envelope().await?;

        // Occupy the sole blocking thread and quiesce the SQLite read pool so any off_worker hop
        // or SQLite checkout would return Pending or deadlock.
        let gate = BlockingPoolGate::acquire()?;
        let quiesce = engine.storage().quiesce_read_pool();
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);

        let mut cur_fut = engine.latest_event_cursor();
        let cur_poll = Pin::as_mut(&mut cur_fut).poll(&mut cx);
        let cur = match cur_poll {
            Poll::Ready(res) => res?,
            Poll::Pending => {
                drop(quiesce);
                gate.release().await?;
                return Err("latest_event_cursor spawned a blocking job".into());
            }
        };
        assert_eq!(cur.cursor, 1);

        let deliver_poll = {
            let mut deliver_fut = Box::pin(deliver_live_logged_event(
                &source,
                &mut writer,
                900,
                &mut state,
                env,
                &mut scratch,
            ));
            Pin::as_mut(&mut deliver_fut).poll(&mut cx)
        };
        drop(quiesce);
        gate.release().await?;
        match deliver_poll {
            Poll::Ready(res) => res?,
            Poll::Pending => {
                return Err(
                    "deliver_live_logged_event spawned a blocking job on no-gap path".into(),
                );
            }
        }
        assert_eq!(state, EventStreamCursor::new(900, 1));
        assert_eq!(source.replay_calls(), 0);
        assert_eq!(writer.flush_calls, 1);
        let frames = decode_all_frames(writer.bytes, 1).await?;
        assert_eq!(frames.len(), 1);
        Ok(())
    })
}

#[tokio::test]
async fn live_ev_gap_200_paginates_cursor() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let thread = engine
        .storage()
        .create_thread(None, "LargeGap", ThreadMode::Act, None, None)?;
    let node = engine.storage().append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        "after 250 missed events".to_owned(),
        None,
    )?;
    let source = CountingEventSource::new(&engine);
    let mut rx = source.subscribe_events();
    let mut state = active_cursor(&source, 800).await?;
    let mut writer = CountingWriter::new();
    let mut scratch = Vec::new();

    for i in 1..=250_u32 {
        engine.storage().append_engine_event_log(
            Some(thread.id.clone()),
            &EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::ProviderStreamInterrupted,
                detail_code: Some(format!("gap_{i}")),
            },
        )?;
    }
    engine.emit_logged_for_test(Some(thread.id), EngineEvent::NodeCommitted { node });
    let env = rx.recv_envelope().await?;
    deliver_live_logged_event(&source, &mut writer, 800, &mut state, env, &mut scratch).await?;

    assert_eq!(state, EventStreamCursor::new(800, 251));
    assert_eq!(source.replay_calls(), 2);
    let frames = decode_all_frames(writer.bytes, 251).await?;
    assert_eq!(frames.first().map(|f| f.cursor), Some(1));
    assert_eq!(frames.last().map(|f| f.cursor), Some(251));
    assert!(matches!(
        frames.last().and_then(|f| f.event.as_ref()),
        Some(EngineEvent::NodeCommitted { node }) if node.content == "after 250 missed events"
    ));
    Ok(())
}
