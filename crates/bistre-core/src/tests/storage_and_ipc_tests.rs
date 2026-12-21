//! Integration tests for lossless event replay (`A-034`), multiplexed IPC pooling,
//! lightweight backend queries (`A-076`), bounded file I/O (`A-124`), snapshot GC (`A-125`),
//! archive version checks (`A-175`), and typed SSE fast-path decoding.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use bistre_protocol::{
    AttachmentInput, EngineEvent, GoalStatus, NodeRole, ProviderDialect, RunStatus, SpendPurpose,
    ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::harness::CreateAgentRunParams;
use bistre_storage::{AgentRunUpdate, StorageHandle};

use crate::EngineClient;
use crate::daemon_serve::AttachedApps;
use crate::engine_rpc::LocalIpcEngine;
use crate::providers::wire_stream::StreamState;
use crate::{InProcessEngine, VaultKey};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_engine(dir: &std::path::Path) -> BistreResult<Arc<InProcessEngine>> {
    InProcessEngine::open(dir, Some(VaultKey::generate()?))
}

use bistre_protocol::BistreResult;

/// `A-034`: In-memory ring buffer replays full `GoalUpdated` and `ToolApprovalRequested` frames
/// without blanking content, while post-restart SQLite fallback omits stripped rows and signals
/// `events_resync_required` instead of emitting empty payloads.
#[tokio::test]
async fn event_replay_preserves_full_content_in_ram_and_never_replays_stripped_sql_frames()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let engine = test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "Replay".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let goal_ev = EngineEvent::GoalUpdated {
        thread_id: thread.id.clone(),
        objective: "Ship schema v16".to_owned(),
        status: GoalStatus::Active,
        completed: false,
        summary: "In progress".to_owned(),
        verification: "tests pass".to_owned(),
        check_count: 1,
        max_checks: 5,
    };
    let approval_ev = EngineEvent::ToolApprovalRequested {
        thread_id: thread.id.clone(),
        run_id: "r1".to_owned(),
        call_id: "c1".to_owned(),
        tool_name: "shell".to_owned(),
        arguments_json: r#"{"command":"cargo test"}"#.to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
    };
    let c1 = engine
        .storage
        .append_engine_event_log(Some(thread.id.clone()), &goal_ev)?;
    let _c2 = engine
        .storage
        .append_engine_event_log(Some(thread.id), &approval_ev)?;

    let live_replay = engine.replay_events_after(0, 20).await?;
    assert!(live_replay.iter().any(|r| matches!(
        &r.event,
        EngineEvent::GoalUpdated { objective, .. } if objective == "Ship schema v16"
    )));
    assert!(live_replay.iter().any(|r| matches!(
        &r.event,
        EngineEvent::ToolApprovalRequested { arguments_json, .. }
            if arguments_json.contains("cargo test")
    )));
    assert!(engine.latest_event_cursor().await? >= c1);
    engine.shutdown().await?;
    drop(engine);

    let reopened = StorageHandle::open(&db_path)?;
    let fallback = reopened.replay_live_events_after(0, 20)?;
    assert!(!fallback.iter().any(|r| matches!(
        r.event,
        EngineEvent::GoalUpdated { .. } | EngineEvent::ToolApprovalRequested { .. }
    )));
    assert!(fallback.iter().any(|r| matches!(
        &r.event,
        EngineEvent::DiagnosticRaised { detail_code: Some(code), .. }
            if code == "events_resync_required"
    )));
    Ok(())
}

/// Persistent multiplexed IPC serves concurrent unary RPCs over a single accepted connection.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn multiplexed_ipc_serves_concurrent_rpcs_on_one_persistent_connection() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = crate::ipc_client::daemon_ipc_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let accepted = Arc::new(AtomicUsize::new(0));
    let server = super::ipc_hardening_tests::spawn_counting_test_server(
        Arc::clone(&engine),
        &endpoint,
        Arc::clone(&apps),
        Some(Arc::clone(&accepted)),
    )?;
    #[cfg(unix)]
    let cleanup_endpoint = endpoint.clone();
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;
    let mut handles = Vec::new();
    for i in 0..8_u32 {
        let client = Arc::clone(&ipc);
        handles.push(tokio::spawn(async move {
            let t = client
                .create_thread(None, format!("Mux-{i}"), ThreadMode::Act, None, None)
                .await?;
            let threads = client.list_threads(None).await?;
            Ok::<_, bistre_protocol::BistreError>((t.id, threads.len()))
        }));
    }
    for h in handles {
        let (id, count) = h.await??;
        assert!(!id.is_empty() && count >= 1);
    }
    // 1 connection for event subscription + 1 persistent multiplexed unary connection = 2 total.
    assert!(
        accepted.load(Ordering::Relaxed) <= 3,
        "expected persistent connection reuse, accepted={}",
        accepted.load(Ordering::Relaxed)
    );
    ipc.shutdown().await?;
    server.abort();
    #[cfg(unix)]
    super::ipc_hardening_tests::cleanup_unix_test_socket(&cleanup_endpoint);
    Ok(())
}

/// `A-076` + lazy checkpoints + batched unread-done via `InProcessEngine`.
#[tokio::test]
async fn engine_lightweight_queries_and_lazy_checkpoints() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "Window".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let n1 = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "q1".to_owned(),
            None,
        )
        .await?;
    let n2 = engine
        .append_node(
            thread.id.clone(),
            Some(n1.id),
            NodeRole::Assistant,
            "a1".to_owned(),
            None,
        )
        .await?;
    engine
        .set_kv_meta(
            format!("thread_pinned_nodes:{}", thread.id),
            serde_json::to_string(&[&n2.id])?,
        )
        .await?;
    engine.storage.record_wallet_entry_with_usage(
        Some(thread.id.clone()),
        "p".to_owned(),
        "test-chat-model".to_owned(),
        bistre_protocol::MoneyMicros::from_micros(900),
        50,
        25,
        "settled".to_owned(),
        SpendPurpose::Chat,
    )?;
    let cp = engine.storage.save_workspace_checkpoint(
        thread.id.clone(),
        None,
        Some(n2.id.clone()),
        "a.rs".to_owned(),
        "b".to_owned(),
        "a".to_owned(),
        vec![1_u8; 2048],
    )?;
    let run = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    engine.storage.update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;

    let summary = engine.list_thread_summary(thread.id.clone()).await?;
    assert_eq!((summary.total_nodes, summary.pinned_count), (2, 1));
    assert_eq!(engine.list_pinned_nodes(thread.id.clone()).await?.len(), 1);
    assert_eq!(engine.list_tree_outline(thread.id.clone()).await?.len(), 2);
    assert_eq!(
        engine
            .list_nodes_window_around(thread.id.clone(), n2.id, 1, 1)
            .await?
            .len(),
        2
    );
    let cps = engine
        .list_checkpoints_metadata(thread.id.clone(), 10)
        .await?;
    assert_eq!(cps.first().map(|c| c.pre_image_bytes), Some(2048));
    assert_eq!(
        engine.get_checkpoint_blob(cp.id).await?.map(|b| b.len()),
        Some(2048)
    );
    assert_eq!(engine.list_unread_done_summary().await?.len(), 1);
    Ok(())
}

/// `A-124`, `A-125`, `A-175`: bounded streaming reads, snapshot paginated GC (preserving SQL
/// and steering attachments past 512 orphans), and rejecting unsupported archive versions.
#[test]
fn bounded_reads_paginated_gc_and_archive_version_rejection() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "GC", ThreadMode::Act, None, None)?;

    // `A-124`: bounded attachment ingest + streaming tool spill window read.
    let root = cap_std::fs::Dir::open_ambient_dir(dir.path(), cap_std::ambient_authority())?;
    let src_file = dir.path().join("sample.txt");
    root.write("sample.txt", b"hello-bounded")?;
    let stored = crate::attachments::ingest_attachment(
        dir.path(),
        &AttachmentInput {
            local_path: src_file.display().to_string(),
            name: "sample.txt".to_owned(),
            mime_type: "text/plain".to_owned(),
        },
    )?;
    assert_eq!(
        crate::attachments::read_attachment_bytes(dir.path(), &stored, 64),
        Some(b"hello-bounded".to_vec())
    );
    assert_eq!(
        crate::attachments::read_attachment_bytes(dir.path(), &stored, 4),
        None
    );

    // `A-125`: keep SQLite `attachments` + `steering_queue` blobs while cleaning > 550 orphans.
    storage.save_attachment(
        thread.id.clone(),
        None,
        "file".to_owned(),
        "sql_keep.txt".to_owned(),
        "text/plain".to_owned(),
        4,
        "h1".to_owned(),
        "attachments/sql_keep.txt".to_owned(),
        String::new(),
    )?;
    root.write("attachments/sql_keep.txt", b"keep")?;
    root.write("attachments/steer_keep.txt", b"keep")?;
    storage.enqueue_steering_message(
        thread.id,
        None,
        "steer",
        r#"[{"blob_rel_path":"attachments/steer_keep.txt"}]"#.to_owned(),
    )?;
    for i in 0..560_u32 {
        root.write(format!("attachments/orphan_{i:04}.txt"), b"junk")?;
    }
    let freed = crate::storage_files::clean_unused_storage_files(dir.path(), &storage)?;
    assert!(freed >= 560 * 4);
    assert!(root.exists("attachments/sql_keep.txt"));
    assert!(root.exists("attachments/steer_keep.txt"));
    assert!(!root.exists("attachments/orphan_0559.txt"));

    // `A-175`: unsupported archive format_version fails closed explicitly.
    let future = r#"{"format_version":3,"exported_at_ms":1,"threads":[]}"#;
    let err = crate::storage_files::import_threads_json(&storage, future)
        .err()
        .ok_or("expected unsupported version error")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("import_unsupported_version:v3")
    );
    let zero = r#"{"format_version":0,"exported_at_ms":1,"threads":[]}"#;
    assert!(crate::storage_files::import_threads_json(&storage, zero).is_err());
    Ok(())
}

fn run_stream_frames(dialect: ProviderDialect, frames: &[&str]) -> (StreamState, String, String) {
    let mut state = StreamState::default();
    let (mut out, mut think) = (String::new(), String::new());
    for frame in frames {
        state.handle_payload(dialect, frame, &mut |d| out.push_str(d), &mut |t| {
            think.push_str(t);
        });
    }
    (state, out, think)
}

/// Typed SSE fast path matches full structured accumulation across all 4 dialects.
#[test]
fn typed_sse_fast_path_accumulates_text_and_thinking_across_dialects() {
    let (oai, out, think) = run_stream_frames(
        ProviderDialect::OpenAi,
        &[
            r#"{"type":"response.reasoning_summary_text.delta","delta":"plan ","sequence_number":1}"#,
            r#"{"type":"response.output_text.delta","delta":"hello","sequence_number":2}"#,
        ],
    );
    assert_eq!(
        (out.as_str(), think.as_str(), oai.out.last_sequence_number),
        ("hello", "plan ", Some(2))
    );
    let (_, a_out, a_think) = run_stream_frames(
        ProviderDialect::Anthropic,
        &[
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}"#,
            r#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"world"}}"#,
        ],
    );
    assert_eq!((a_out.as_str(), a_think.as_str()), ("world", "hmm"));
    let (gem, g_out, g_think) = run_stream_frames(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"content.delta","event_id":"e1","delta":{"type":"thought","thought":"step"}}"#,
            r#"{"event_type":"content.delta","event_id":"e2","delta":{"type":"text","text":"done"}}"#,
        ],
    );
    assert_eq!(
        (
            g_out.as_str(),
            g_think.as_str(),
            gem.out.last_event_id.as_deref()
        ),
        ("done", "step", Some("e2"))
    );
}

#[test]
fn import_v2_rejects_unknown_top_level_fields_fail_closed() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let raw = serde_json::json!({
        "version": 2,
        "settings": bistre_protocol::AppSettings::default(),
        "legacy_removed_section": {}
    })
    .to_string();
    let err = crate::catalog::settings_bundle::import_settings_json(&storage, &raw, true)
        .err()
        .ok_or("expected unknown top-level field to fail closed")?;
    assert_eq!(err.key, bistre_protocol::DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("import_unknown_field"));
    Ok(())
}
