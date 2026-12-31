//! Deterministic failpoint tests for unified atomic turn commits, manual-continue commits,
//! and streaming WAL backpressure recovery.

use bistre_protocol::{
    MoneyMicros, NodeRole, RunStatus, SpendPurpose, ThreadMode, UnattendedPolicy,
};
use bistre_storage::failpoints::{FailAction, FailpointScope, check_bail, check_hit};
use bistre_storage::wal_maintenance::{
    ChunkKind, StagedChunkWrite, StreamingWalCheckpointer, WAL_FLUSH_BYTES_HARD,
};
use bistre_storage::{
    AgentRunUpdate, AtomicAssistantCommit, AtomicRunCompletion, AtomicTurnFinalization,
    AtomicWalletSettlement, CreateAgentRunParams, StorageHandle,
};
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_run_with_reservation(
    storage: &StorageHandle,
) -> Result<(String, String, String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Crash Test", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Explain atomicity".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "streamed-partial".to_owned(),
    }])?;
    let res_id = storage.reserve_wallet_spend_with_chat_cap(
        Some(thread.id.clone()),
        "openai".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(5_000),
        Some(MoneyMicros::from_micros(100_000)),
        0,
        None,
        SpendPurpose::Chat,
    )?;
    Ok((thread.id, user.id, run.id, res_id))
}

#[test]
fn failpoint_before_turn_commit_rolls_back() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("before_commit.sqlite"))?;
    let (thread_id, user_id, run_id, res_id) = seed_run_with_reservation(&storage)?;

    {
        let mut fp = FailpointScope::new();
        fp.arm_once("turn_commit_before_commit", FailAction::Error, 0);
        let res = storage.commit_assistant_turn_atomic(AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id.clone()),
            source_node_id: None,
            content: "full assistant reply".to_owned(),
            provider_meta_json: Some(r#"{"request_id":"req-1"}"#.to_owned()),
            created_at_ms: 1_000,
            finalization: AtomicTurnFinalization {
                run_completion: Some(AtomicRunCompletion {
                    status: RunStatus::Completed,
                    step_index: 1,
                    cost_micros: MoneyMicros::from_micros(1_200),
                    error_key: None,
                }),
                wallet_settlement: Some(AtomicWalletSettlement::SettleReservation {
                    reservation_id: res_id,
                    request_id: Some("req-1".to_owned()),
                    cost: MoneyMicros::from_micros(1_200),
                    input_tokens: 100,
                    output_tokens: 50,
                    status: bistre_protocol::WalletLedgerStatus::Settled,
                }),
                log_events: true,
            },
        });
        assert!(res.is_err());
    }

    // Nothing committed: active head is still the user node, run is still Running with WAL chunks.
    let thread = storage.get_thread(&thread_id)?.ok_or("missing thread")?;
    assert_eq!(
        thread.active_head_node_id.as_deref(),
        Some(user_id.as_str())
    );
    let branch = storage.list_branch(&thread_id, &user_id)?;
    assert_eq!(branch.len(), 1);

    // Boot recovery keeps the replay-safe run Running (AutoResume) with hydrated WAL text and releases the unsettled reservation.
    let batch = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.recovered_runs.len(), 1);
    let rec = batch
        .recovered_runs
        .first()
        .ok_or("missing recovered run")?;
    assert_eq!(rec.status, RunStatus::Running);
    assert_eq!(rec.partial_text_buffer, "streamed-partial");
    assert_eq!(storage.release_all_wallet_reservations()?, 1);
    assert_eq!(storage.sum_wallet_spend_micros()?, MoneyMicros::ZERO);
    let _stats = storage.shutdown()?;
    Ok(())
}

#[test]
fn failpoint_after_turn_commit_consistent_run() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("after_commit.sqlite"))?;
    let (thread_id, user_id, run_id, res_id) = seed_run_with_reservation(&storage)?;
    storage.update_agent_run(
        run_id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some("stale-buffer".to_owned()),
            error_key: Some(Some("stale_error".to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;

    {
        let mut fp = FailpointScope::new();
        fp.arm_once("turn_commit_after_commit", FailAction::Error, 0);
        let res = storage.commit_assistant_turn_atomic(AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id.clone()),
            source_node_id: None,
            content: "committed assistant reply".to_owned(),
            provider_meta_json: Some(r#"{"request_id":"req-2"}"#.to_owned()),
            created_at_ms: 2_000,
            finalization: AtomicTurnFinalization {
                run_completion: Some(AtomicRunCompletion {
                    status: RunStatus::Completed,
                    step_index: 1,
                    cost_micros: MoneyMicros::from_micros(2_500),
                    error_key: None,
                }),
                wallet_settlement: Some(AtomicWalletSettlement::SettleReservation {
                    reservation_id: res_id,
                    request_id: Some("req-2".to_owned()),
                    cost: MoneyMicros::from_micros(2_500),
                    input_tokens: 120,
                    output_tokens: 80,
                    status: bistre_protocol::WalletLedgerStatus::Settled,
                }),
                log_events: true,
            },
        });
        assert!(res.is_err());
    }

    // Boot recovery sees the run is ALREADY Completed and the wallet is ALREADY settled.
    let batch = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.recovered_runs.len(), 0);
    assert_eq!(storage.release_all_wallet_reservations()?, 0);

    let run = storage.get_agent_run(&run_id)?.ok_or("missing run")?;
    assert_eq!(run.status, RunStatus::Completed);
    assert_eq!(run.step_index, 1);
    assert_eq!(run.partial_text_buffer, "");
    assert_eq!(run.error_key, None);
    assert_eq!(run.cost_micros, MoneyMicros::from_micros(2_500));
    assert_eq!(
        storage.thread_spend_micros(&thread_id)?,
        MoneyMicros::from_micros(2_500)
    );
    let head = storage
        .get_thread(&thread_id)?
        .and_then(|t| t.active_head_node_id)
        .ok_or("missing head")?;
    assert_ne!(head, user_id);
    let events = storage.read_engine_events_after(0, 20)?;
    assert!(events.len() >= 2);
    let _stats = storage.shutdown()?;
    Ok(())
}

#[test]
fn manual_continue_commit_unifies_run_wallet() -> TestResult {
    let _fp = FailpointScope::new();
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("manual_continue.sqlite"))?;
    let (thread_id, user_id, run_id, res_id) = seed_run_with_reservation(&storage)?;
    let initial = storage.append_node(
        thread_id.clone(),
        Some(user_id.clone()),
        NodeRole::Assistant,
        "part 1".to_owned(),
        None,
    )?;

    let committed = storage.commit_assistant_turn_atomic(AtomicAssistantCommit {
        run_id: run_id.clone(),
        thread_id: thread_id.clone(),
        parent_id: Some(user_id),
        source_node_id: Some(initial.id.clone()),
        content: "part 1 + part 2".to_owned(),
        provider_meta_json: Some(r#"{"request_id":"req-mc"}"#.to_owned()),
        created_at_ms: 3_000,
        finalization: AtomicTurnFinalization {
            run_completion: Some(AtomicRunCompletion {
                status: RunStatus::Completed,
                step_index: 2,
                cost_micros: MoneyMicros::from_micros(900),
                error_key: None,
            }),
            wallet_settlement: Some(AtomicWalletSettlement::SettleReservation {
                reservation_id: res_id,
                request_id: Some("req-mc".to_owned()),
                cost: MoneyMicros::from_micros(900),
                input_tokens: 40,
                output_tokens: 30,
                status: bistre_protocol::WalletLedgerStatus::Settled,
            }),
            log_events: true,
        },
    })?;
    assert_ne!(committed.node.id, initial.id);
    assert_eq!(committed.node.content, "part 1 + part 2");
    assert_eq!(
        storage.get_dag_ref(&thread_id, "main")?.map(|r| r
            .head_node_id
            .to_hex()
            .as_str()
            .to_owned()),
        Some(committed.node.id.clone())
    );
    let dag = storage.load_thread_dag(&thread_id)?;
    assert_eq!(
        dag.get_ref(&thread_id, "main")
            .map(|r| r.head_node_id.to_hex().as_str().to_owned()),
        Some(committed.node.id)
    );
    assert_eq!(
        committed.run.as_ref().map(|r| r.status),
        Some(RunStatus::Completed)
    );
    assert_eq!(committed.run.as_ref().map(|r| r.step_index), Some(2));
    assert_eq!(
        storage
            .reconcile_cold_boot_atomic(2_000)?
            .recovered_runs
            .len(),
        0
    );
    assert_eq!(
        storage.thread_spend_micros(&thread_id)?,
        MoneyMicros::from_micros(900)
    );
    let _stats = storage.shutdown()?;
    Ok(())
}

#[test]
fn wal_backpressure_restages_without_gaps() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("wal_backpressure.sqlite"))?;
    let thread = storage.create_thread(None, "WAL Backpressure", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;

    let mut ck = StreamingWalCheckpointer::default();
    let mut expected = String::new();
    let mut fp = FailpointScope::new();
    // Saturate the queued writer for the first 3 flush attempts.
    fp.arm("wal_queue_full", FailAction::Hit, 0, Some(3));

    for i in 0_u32..40 {
        let piece = format!("[chunk-{i:02}:{}]", "a".repeat(2_000));
        expected.push_str(&piece);
        let ts = f64::from(i) * 300.0;
        let (_, batch) = ck.on_chunk(&run.id, ChunkKind::Text, &piece, ts);
        if !batch.is_empty()
            && let Some(unsent) = storage.append_agent_run_chunks_queued(batch)?
        {
            ck.restage_batch(unsent, ts);
            if ck.total_unsaved_bytes() >= WAL_FLUSH_BYTES_HARD {
                let hard = ck.drain_all(ts);
                storage.append_agent_run_chunks(hard)?;
            }
        }
    }
    let (_, tail) = ck.finish(&run.id, ChunkKind::Text, 20_000.0);
    if !tail.is_empty() {
        storage.append_agent_run_chunks(tail)?;
    }
    assert_eq!(fp.hit_count("wal_queue_full"), 3);
    drop(fp);

    let batch = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.recovered_runs.len(), 1);
    let rec = batch.recovered_runs.first().ok_or("missing run")?;
    assert_eq!(rec.partial_text_buffer, expected);

    // Verify contiguous 0..N sequence numbers with zero gaps in SQLite.
    let conn = rusqlite::Connection::open(storage.db_path())?;
    let mut stmt = conn.prepare(
        "SELECT seq FROM agent_run_chunks WHERE run_id = ?1 AND kind = 'text' ORDER BY seq ASC",
    )?;
    let seqs: Vec<i64> = stmt
        .query_map([&run.id], |r| r.get(0))?
        .collect::<Result<Vec<_>, _>>()?;
    assert_ne!(seqs.len(), 0);
    for (idx, seq) in seqs.iter().enumerate() {
        assert_eq!(*seq, i64::try_from(idx)?);
    }
    let _stats = storage.shutdown()?;
    Ok(())
}

#[test]
fn failpoint_scope_skip_count_drop_cleanup() {
    {
        let mut fp = FailpointScope::new();
        fp.arm_once("fp_skip", FailAction::Hit, 1);
        assert!(!check_hit("fp_skip"));
        assert!(check_hit("fp_skip"));
        assert!(!check_hit("fp_skip"));
        assert_eq!(fp.hit_count("fp_skip"), 1);

        fp.arm("fp_drop", FailAction::Hit, 0, None);
        assert!(check_hit("fp_drop"));
    }
    assert!(!check_hit("fp_drop"));
    assert!(check_bail("fp_drop").is_ok());
}

#[test]
fn wal_checkpointer_unsaved_bytes_drain_all() {
    let mut ck = StreamingWalCheckpointer::default();
    assert_eq!(ck.total_unsaved_bytes(), 0);

    let (_, b1) = ck.on_chunk("r1", ChunkKind::Text, "hello", 0.0);
    assert_eq!(b1.len(), 0);
    assert_eq!(ck.total_unsaved_bytes(), 5);

    let (_, b2) = ck.on_chunk("r1", ChunkKind::Text, "-world", 10.0);
    assert_eq!(b2.len(), 0);
    assert_eq!(ck.total_unsaved_bytes(), 11);

    let drained = ck.drain_all(20.0);
    assert_eq!(
        drained,
        vec![StagedChunkWrite {
            run_id: "r1".to_owned(),
            kind: ChunkKind::Text,
            seq: 0,
            payload: "hello-world".to_owned(),
        }]
    );
    assert_eq!(ck.total_unsaved_bytes(), 0);
    assert_eq!(ck.drain_all(30.0).len(), 0);
}

#[test]
fn waiting_for_tasks_is_active_recovered_on_boot() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("waiting_tasks_recovery.sqlite"))?;
    let thread = storage.create_thread(None, "Waiting Tasks", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Run background job".to_owned(),
        None,
    )?;
    let primary = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    let subagent = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: Some(primary.id.clone()),
        root_node_id: Some(user.id),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.update_agent_run(
        primary.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;
    storage.update_agent_run(
        subagent.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            worktree_owner: Some(Some("subagent".to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;

    let active = storage.list_agent_runs(None, true, 50)?;
    assert_eq!(active.len(), 2);
    assert!(
        active
            .iter()
            .all(|r| r.status == RunStatus::WaitingForTasks)
    );

    let batch = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.recovered_runs.len(), 2);
    let primary_after = storage
        .get_agent_run(&primary.id)?
        .ok_or("missing primary run")?;
    let subagent_after = storage
        .get_agent_run(&subagent.id)?
        .ok_or("missing subagent run")?;
    assert_eq!(primary_after.status, RunStatus::Running);
    assert_eq!(subagent_after.status, RunStatus::Interrupted);
    assert_eq!(
        subagent_after.stop_reason.as_deref(),
        Some("daemon_restart")
    );
    assert_eq!(storage.list_agent_runs(None, true, 50)?.len(), 1);
    let _stats = storage.shutdown()?;
    Ok(())
}
