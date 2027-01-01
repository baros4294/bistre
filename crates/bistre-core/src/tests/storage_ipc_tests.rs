//! Integration tests for lossless event replay, multiplexed IPC pooling,
//! lightweight backend queries, bounded file I/O, snapshot GC,
//! archive version checks, and typed SSE fast-path decoding.

use std::sync::Arc;

use bistre_protocol::{
    AttachmentInput, EngineEvent, GoalStatus, NodeRole, ProviderDialect, RunStatus, SpendPurpose,
    ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::harness::CreateAgentRunParams;
use bistre_storage::{AgentRunUpdate, StorageHandle};

use crate::providers::wire_stream::StreamState;
use crate::{InProcessEngine, VaultKey};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_engine(dir: &std::path::Path) -> BistreResult<Arc<InProcessEngine>> {
    InProcessEngine::open(dir, Some(VaultKey::generate()?))
}

use bistre_protocol::BistreResult;

/// In-memory ring buffer replays full `GoalUpdated` and `ToolApprovalRequested` frames
/// without blanking content, while post-restart SQLite fallback omits stripped rows and signals
/// `events_resync_required` instead of emitting empty payloads.
#[tokio::test]
async fn event_replay_preserves_full_content_ram_never_replays() -> TestResult {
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
        allowlist_prefix: Some("cargo test".to_owned()),
    };
    let c1 = engine
        .storage
        .append_engine_event_log(Some(thread.id.clone()), &goal_ev)?;
    let _c2 = engine
        .storage
        .append_engine_event_log(Some(thread.id), &approval_ev)?;

    let live_replay: Vec<EngineEvent> = engine
        .replay_events_after(0, 20)
        .await?
        .iter()
        .map(|r| serde_json::from_str::<EngineEvent>(r.event.get()))
        .collect::<Result<_, _>>()?;
    assert!(live_replay.iter().any(|ev| matches!(
        ev,
        EngineEvent::GoalUpdated { objective, .. } if objective == "Ship schema v16"
    )));
    assert!(live_replay.iter().any(|ev| matches!(
        ev,
        EngineEvent::ToolApprovalRequested { arguments_json, .. }
            if arguments_json.contains("cargo test")
    )));
    assert!(engine.latest_event_cursor().await?.cursor >= c1);
    engine.shutdown().await?;
    drop(engine);

    let reopened = StorageHandle::open(&db_path)?;
    let fallback: Vec<EngineEvent> = reopened
        .replay_live_events_after(0, 20)?
        .iter()
        .map(|r| serde_json::from_str::<EngineEvent>(r.event.get()))
        .collect::<Result<_, _>>()?;
    assert!(!fallback.iter().any(|ev| matches!(
        ev,
        EngineEvent::GoalUpdated { .. } | EngineEvent::ToolApprovalRequested { .. }
    )));
    assert!(fallback.iter().any(|ev| matches!(
        ev,
        EngineEvent::DiagnosticRaised { detail_code: Some(code), .. }
            if code == "events_resync_required"
    )));
    Ok(())
}

// + lazy checkpoints + batched unread-done via `InProcessEngine`.
#[tokio::test]
async fn engine_lightweight_queries_lazy_checkpoints() -> TestResult {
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
        bistre_protocol::WalletLedgerStatus::Settled,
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
    assert_eq!(engine.list_unread_done_summary().await?, Vec::new());
    engine.storage.set_kv_meta(
        format!("thread.last_viewed_rev:{}", thread.id),
        "0".to_owned(),
    )?;
    assert_eq!(engine.list_unread_done_summary().await?.len(), 1);
    Ok(())
}

/// bounded streaming reads, snapshot paginated GC (preserving SQL
/// and steering attachments past 512 orphans), and rejecting unsupported archive versions.
#[test]
fn bounded_reads_paginated_gc_archive_version_rejection() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "GC", ThreadMode::Act, None, None)?;

    // bounded attachment ingest + streaming tool spill window read.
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

    // keep node-referenced + `steering_queue` blobs while cleaning > 550 orphans.
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "keep attachment".to_owned(),
        Some(r#"{"attachments":[{"id":"a1","name":"sql_keep.txt","mime_type":"text/plain","size_bytes":4,"blake3_hex":"h1","blob_rel_path":"attachments/sql_keep.txt","extracted_text":null,"inline_text":false}]}"#.to_owned()),
    )?;
    root.write("attachments/sql_keep.txt", b"keep")?;
    root.write("attachments/steer_keep.txt", b"keep")?;
    storage.enqueue_steering_message(
        thread.id,
        None,
        "steer",
        r#"[{"blob_rel_path":"attachments/steer_keep.txt"}]"#.to_owned(),
        bistre_protocol::SteeringLane::Steer,
    )?;
    for i in 0..560_u32 {
        root.write(format!("attachments/orphan_{i:04}.txt"), b"junk")?;
    }
    let freed = crate::platform::storage_gc::clean_unused_storage_files_at(
        dir.path(),
        &storage,
        std::time::SystemTime::now(),
        std::time::Duration::ZERO,
    )?;
    assert!(freed >= 560 * 4);
    assert!(root.exists("attachments/sql_keep.txt"));
    assert!(root.exists("attachments/steer_keep.txt"));
    assert!(!root.exists("attachments/orphan_0559.txt"));

    // unsupported archive format_version fails closed explicitly.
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

#[tokio::test]
async fn targeted_node_lookups_reject_missing_wrong_thread_wrong_role() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    engine
        .set_provider_api_key("openai".to_owned(), "sk-test-1234567890abcd".to_owned())
        .await?;
    engine
        .update_provider(
            "openai".to_owned(),
            bistre_protocol::ProviderPatch {
                default_model: Some("test-chat-model".to_owned()),
                ..bistre_protocol::ProviderPatch::default()
            },
        )
        .await?;
    let storage = engine.storage();
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;
    let u1 = storage.append_node(t1.id.clone(), None, NodeRole::User, "hi".to_owned(), None)?;
    let u2 = storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "other".to_owned(),
        None,
    )?;

    let regen_err = engine
        .regenerate_reply_guided(t1.id.clone(), u2.id.clone(), String::new(), None, None)
        .await
        .err()
        .ok_or("expected wrong-thread regenerate error")?;
    assert_eq!(
        regen_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );

    let cont_err = engine
        .continue_turn(t1.id.clone(), u1.id.clone())
        .await
        .err()
        .ok_or("expected wrong-role continue_turn error")?;
    assert_eq!(
        cont_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );

    let edit_err = engine
        .edit_user_node_and_stream(t1.id.clone(), u2.id, "edited".to_owned())
        .await
        .err()
        .ok_or("expected wrong-thread edit error")?;
    assert_eq!(
        edit_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );
    Ok(())
}

#[test]
fn forensic_thread_delete_preserves_shared_attachments_purges() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("forensic.sqlite"))?;
    let t1 = storage.create_thread(None, "Delete Me", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Keep Me", ThreadMode::Act, None, None)?;

    let shared_hex = "aabbccdd00112233";
    let unique_hex = "9988776655443322";
    let shared_meta = format!(
        r#"{{"attachments":[{{"id":"s1","name":"shared.pdf","mime_type":"application/pdf","size_bytes":12,"blake3_hex":"{shared_hex}","blob_rel_path":"attachments/{shared_hex}.pdf","extracted_text":null,"inline_text":false}}]}}"#
    );
    let unique_meta = format!(
        r#"{{"attachments":[{{"id":"u1","name":"unique.pdf","mime_type":"application/pdf","size_bytes":12,"blake3_hex":"{unique_hex}","blob_rel_path":"attachments/{unique_hex}.pdf","extracted_text":null,"inline_text":false}}]}}"#
    );

    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "shared + unique".to_owned(),
        Some(shared_meta.clone()),
    )?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "unique".to_owned(),
        Some(unique_meta),
    )?;
    storage.append_node(
        t2.id,
        None,
        NodeRole::User,
        "still references shared".to_owned(),
        Some(shared_meta),
    )?;

    let att_dir = dir.path().join("attachments");
    let shared_fb = att_dir.join(format!("fallback_{shared_hex}"));
    let unique_fb = att_dir.join(format!("fallback_{unique_hex}"));
    std::fs::create_dir_all(&shared_fb)?;
    std::fs::create_dir_all(&unique_fb)?;
    std::io::Write::write_all(
        &mut std::fs::File::create(shared_fb.join("page1.png"))?,
        b"png",
    )?;
    std::io::Write::write_all(
        &mut std::fs::File::create(unique_fb.join("page1.png"))?,
        b"png",
    )?;

    let plan = crate::forensic_cleanup::collect_thread_artifacts(&storage, &t1.id);
    storage.delete_thread(t1.id)?;
    crate::forensic_cleanup::purge_thread_batch_artifacts(dir.path(), &storage, &[plan]);

    assert!(
        std::fs::metadata(&shared_fb).is_ok(),
        "shared fallback dir must be preserved"
    );
    assert!(
        matches!(
            std::fs::metadata(&unique_fb),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ),
        "unreferenced fallback dir must be purged"
    );
    Ok(())
}

#[test]
fn mask_deduplicates_ids_rejects_wrong_thread_nodes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("mask_dedup.sqlite"))?;
    let t1 = storage.create_thread(None, "Main", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Other", ThreadMode::Act, None, None)?;
    let tool = storage.append_node(t1.id.clone(), None, NodeRole::Tool, "out".to_owned(), None)?;
    let non_tool = storage.append_node(
        t1.id.clone(),
        Some(tool.id.clone()),
        NodeRole::System,
        "system note".to_owned(),
        None,
    )?;
    let other_tool = storage.append_node(t2.id, None, NodeRole::Tool, "other".to_owned(), None)?;

    let out = crate::context_prune::dispatch(
        &storage,
        &t1.id,
        &serde_json::json!({
            "action": "mask",
            "node_ids": [tool.id, tool.id, other_tool.id, non_tool.id, ""]
        }),
    )?;
    assert!(out.ok);
    let payload: serde_json::Value = serde_json::from_str(&out.output_text)?;
    assert_eq!(
        payload.get("masked_ids"),
        Some(&serde_json::json!([tool.id]))
    );
    let rejected = payload
        .get("rejected")
        .and_then(serde_json::Value::as_array)
        .ok_or("missing rejected")?;
    assert_eq!(rejected.len(), 3);
    assert!(rejected.iter().any(|r| {
        r.get("id") == Some(&serde_json::json!(other_tool.id))
            && r.get("reason") == Some(&serde_json::json!("not_found"))
    }));
    assert!(rejected.iter().any(|r| {
        r.get("id") == Some(&serde_json::json!(non_tool.id))
            && r.get("reason") == Some(&serde_json::json!("unsupported_role"))
    }));
    assert!(rejected.iter().any(|r| {
        r.get("id") == Some(&serde_json::json!(""))
            && r.get("reason") == Some(&serde_json::json!("invalid_node_id"))
    }));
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
fn typed_sse_fast_path_accumulates_text_thinking_across_dialects() {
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
fn import_v2_ignores_unknown_top_level_fields_while_guarding()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let expected = bistre_protocol::AppSettings::default();
    let raw = serde_json::json!({
        "version": 2,
        "settings": &expected,
        "future_optional_section": { "enabled": true }
    })
    .to_string();
    let imported = crate::catalog::settings_bundle::import_settings_json(&storage, &raw, true)?;
    assert_eq!(imported.theme, expected.theme);
    assert_eq!(imported.trust_preset, expected.trust_preset);

    let bad_version = serde_json::json!({
        "version": 99,
        "settings": &expected,
        "future_optional_section": {}
    })
    .to_string();
    let err = crate::catalog::settings_bundle::import_settings_json(&storage, &bad_version, true)
        .err()
        .ok_or("expected unsupported v2 bundle version to fail closed")?;
    assert_eq!(err.key, bistre_protocol::DiagnosticKey::InvalidInput);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("import_unsupported_version")
    );
    Ok(())
}

/// Req #5 & `D3-05`: Out-of-root imported `attachments` paths are rejected fail-closed and roll
/// back the entire atomic archive import.
#[test]
fn out_of_root_imported_attachments_paths_are_rejected_atomically() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let initial_threads = storage.list_threads(None)?.len();

    for evil_path in [
        "attachments/../vault.bin",
        "/etc/passwd",
        "attachments/sub/nested.png",
        r"\\server\share\leak.png",
    ] {
        let archive = serde_json::json!({
            "format_version": 2,
            "exported_at_ms": 1,
            "threads": [
                {
                    "title": "Clean first thread",
                    "mode": "act",
                    "topic": "general",
                    "is_pinned": false,
                    "nodes": [{ "id": "n1", "parent_id": null, "role": "user", "content": "hi" }]
                },
                {
                    "title": "Malicious second thread",
                    "mode": "act",
                    "topic": "general",
                    "is_pinned": false,
                    "nodes": [{
                        "id": "n2",
                        "parent_id": null,
                        "role": "user",
                        "content": "look",
                        "provider_meta_json": serde_json::json!({
                            "attachments": [{
                                "id": "a1",
                                "name": "evil.bin",
                                "mime_type": "application/octet-stream",
                                "blob_rel_path": evil_path,
                                "size_bytes": 4,
                                "blake3_hex": "00"
                            }]
                        }).to_string()
                    }]
                }
            ]
        })
        .to_string();
        let err = crate::storage_files::import_threads_json(&storage, &archive)
            .err()
            .ok_or("expected attachment path denial")?;
        assert_eq!(err.key, bistre_protocol::DiagnosticKey::ToolPathDenied);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("import_attachment_path_denied")
        );
        // Atomic rollback: even the valid first thread must not have been committed.
        assert_eq!(storage.list_threads(None)?.len(), initial_threads);
    }
    Ok(())
}
