//! Regression tests for read-only clean-boot pre-checks and on-demand dirty-boot recovery.

use bistre_core::InProcessEngine;
use bistre_crypto::VaultKey;
use bistre_protocol::{
    CronJobRecord, MoneyMicros, RunStatus, SpendPurpose, ThreadMode, UnattendedPolicy,
};
use bistre_storage::{
    CreateAgentRunParams, DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, StorageHandle,
    ToolExecutionIntent, ToolIntentState, WriterLifecycleState,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Opening `InProcessEngine` on a cleanly shut down database must keep `StorageHandle` in
/// `WriterLifecycle::Pending` with zero writer thread spawned and zero write commits.
#[test]
fn clean_boot_keeps_writer_pending_without_spawning_writer_thread() -> TestResult {
    let dir = tempfile::tempdir()?;
    let raw_key = [7_u8; 32];
    {
        let engine = InProcessEngine::open(dir.path(), Some(VaultKey::from_slice(&raw_key)?))?;
        engine
            .storage()
            .create_thread(None, "CleanBoot", ThreadMode::Act, None, None)?;
        engine.storage().shutdown()?;
    }

    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::from_slice(&raw_key)?))?;
    let storage = engine.storage();
    assert!(storage.boot_integrity_skipped());
    assert_eq!(
        storage.writer_lifecycle_state(),
        WriterLifecycleState::Pending { conn_open: false }
    );
    assert_eq!(storage.write_commit_count(), 0);
    assert_eq!(storage.list_threads(None)?.len(), 1);

    let stats = storage.shutdown()?;
    assert_eq!(stats.log_frames, 0);
    assert_eq!(stats.checkpointed_frames, 0);
    Ok(())
}

/// Seeding dirty rows across all four recovery tables (wallet reservation, active agent run,
/// executing tool intent, and started cron job) must wake the lazy writer on demand and
/// recover every row even when a `.clean` shutdown sentinel is present.
#[test]
fn dirty_boot_recovers_reservation_run_tool_intent_cron_job() -> TestResult {
    let dir = tempfile::tempdir()?;
    let key = VaultKey::generate()?;
    let db_path = dir.path().join("bistre.sqlite");

    let (run_id, cron_id) = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "DirtyBoot", ThreadMode::Act, None, None)?;
        let _res_id = storage.reserve_wallet_spend_with_chat_cap(
            Some(thread.id.clone()),
            "test-provider".to_owned(),
            "test-chat-model".to_owned(),
            MoneyMicros::from_micros(250_000),
            None,
            0,
            None,
            SpendPurpose::Chat,
        )?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id,
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 12,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        storage.upsert_tool_execution_intent(ToolExecutionIntent {
            run_id: run.id.clone(),
            tool_call_id: "call-dirty-1".to_owned(),
            idempotency_key: "idem-dirty-1".to_owned(),
            replay_safe: false,
            state: ToolIntentState::Executing,
            updated_at_ms: 1_000,
        })?;
        let cron = storage.upsert_cron_job(CronJobRecord {
            id: String::new(),
            name: "dirty-cron".to_owned(),
            workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
            assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
            schedule_expr: "every:60m".to_owned(),
            prompt: "check".to_owned(),
            mode: ThreadMode::Act,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            use_worktree: false,
            enabled: true,
            next_run_ms: 9_999_999,
            last_run_id: Some(run.id.clone()),
            last_status: bistre_protocol::CronJobStatus::Started,
        })?;
        // Write a clean shutdown sentinel too, proving recovery never relies only on `.clean`.
        storage.shutdown()?;
        (run.id, cron.id)
    };

    let engine = InProcessEngine::open(dir.path(), Some(key))?;
    let storage = engine.storage();
    assert_eq!(
        storage.writer_lifecycle_state(),
        WriterLifecycleState::Running {
            deferred_open: false
        }
    );
    assert!(storage.write_commit_count() >= 2);
    assert_eq!(storage.sum_wallet_spend_micros()?, MoneyMicros::ZERO);

    let recovered_run = storage
        .get_agent_run(&run_id)?
        .ok_or("seeded agent run missing after recovery")?;
    assert_eq!(recovered_run.status, RunStatus::IndeterminateHalt);

    let intents = storage.list_tool_execution_intents(&run_id)?;
    assert_eq!(intents.len(), 1);
    assert_eq!(
        intents.first().map(|intent| intent.state),
        Some(ToolIntentState::Indeterminate)
    );

    let crons = storage.list_cron_jobs()?;
    let recovered_cron = crons
        .iter()
        .find(|job| job.id == cron_id)
        .ok_or("seeded cron job missing after recovery")?;
    assert_eq!(
        recovered_cron.last_status,
        bistre_protocol::CronJobStatus::Interrupted(None)
    );

    storage.shutdown()?;
    Ok(())
}
