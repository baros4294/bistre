//! `current_thread` proof tests verifying that `engine_impl.rs` RPCs and
//! `create_isolated_cron_worktree` execute SQLite/Vault I/O on Tokio's blocking pool
//! rather than starving or deadlocking the async worker.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    NodeRole, ProviderDialect, ProviderPatch, ThreadMode, ThreadPatch, ToolRiskTier,
    lock_or_recover,
};
use serde_json::json;

use super::off_worker_rpc_tests::assert_runs_on_blocking_pool;
use crate::tests::test_support::TEST_CHAT_MODEL;
use crate::{InProcessEngine, VaultKey};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn open_test_engine(
    dir: &std::path::Path,
) -> Result<Arc<InProcessEngine>, bistre_protocol::BistreError> {
    InProcessEngine::open(dir, Some(VaultKey::generate()?))
}

async fn run_while_read_pool_quiesced<T, Fut>(
    engine: &InProcessEngine,
    fut: Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = bistre_protocol::BistreResult<T>>,
{
    let quiesce = engine.storage().quiesce_read_pool();
    let release = async move {
        tokio::task::yield_now().await;
        tokio::task::yield_now().await;
        drop(quiesce);
    };
    let (res, ()) =
        tokio::time::timeout(
            Duration::from_secs(5),
            async move { tokio::join!(fut, release) },
        )
        .await?;
    Ok(res?)
}

#[tokio::test(flavor = "current_thread")]
async fn engine_impl_read_rpcs_offload_when_read_pool_is_quiesced() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "QuiesceRead".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .save_draft(thread.id.clone(), "saved draft".to_owned())
        .await?;

    let settings = run_while_read_pool_quiesced(&engine, engine.load_settings()).await?;
    assert_ne!(settings.locale, "");

    let assistants = run_while_read_pool_quiesced(&engine, engine.list_assistants()).await?;
    assert_ne!(assistants.len(), 0);

    let providers = run_while_read_pool_quiesced(&engine, engine.list_providers()).await?;
    assert_ne!(providers.len(), 0);

    let nodes = run_while_read_pool_quiesced(&engine, engine.list_nodes(thread.id.clone())).await?;
    assert_eq!(nodes.len(), 0);

    let daily = run_while_read_pool_quiesced(&engine, engine.wallet_daily_spend_micros()).await?;
    let t_spend =
        run_while_read_pool_quiesced(&engine, engine.thread_spend_micros(thread.id.clone()))
            .await?;
    assert_eq!((daily.0, t_spend.0), (0, 0));

    let woke = run_while_read_pool_quiesced(&engine, engine.retry_run_now(thread.id)).await?;
    assert!(!woke);

    engine.shutdown().await?;
    Ok(())
}

#[test]
fn engine_impl_write_rpcs_side_effects_run_off_worker() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let args = json!({"path": "README.md"});

    let settings = assert_runs_on_blocking_pool(|| engine.load_settings())??;
    let next_keep_awake = !settings.keep_awake_while_running;
    let saved = assert_runs_on_blocking_pool(|| {
        engine.apply_setting_mutation(bistre_protocol::SettingMutation {
            id: bistre_protocol::SettingId::KeepAwakeWhileRunning,
            value: bistre_protocol::SettingValue::Bool(next_keep_awake),
        })
    })??;
    assert_eq!(saved.settings.keep_awake_while_running, next_keep_awake);
    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "grant_reset_settings");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }
    let _reset = assert_runs_on_blocking_pool(|| {
        engine.apply_setting_mutation(bistre_protocol::SettingMutation {
            id: bistre_protocol::SettingId::ResetUserSettings,
            value: bistre_protocol::SettingValue::Action,
        })
    })??;
    assert!(
        !lock_or_recover(&engine.thread_auto_approvals, "check_reset_settings").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "reset_user_settings mutation must revoke approvals"
    );

    let assistant = assert_runs_on_blocking_pool(|| {
        engine.create_assistant(
            "Reviewer".to_owned(),
            "Code review".to_owned(),
            "Be concise".to_owned(),
            ThreadMode::Act,
            "RV".to_owned(),
        )
    })??;
    assert_eq!(assistant.name, "Reviewer");

    let thread = assert_runs_on_blocking_pool(|| {
        engine.create_thread(
            None,
            "OffWorkerWrite".to_owned(),
            ThreadMode::Act,
            None,
            Some(assistant.id.clone()),
        )
    })??;
    let draft =
        assert_runs_on_blocking_pool(|| engine.save_draft(thread.id.clone(), "hello".to_owned()))??;
    assert_eq!(draft.text, "hello");

    let node = assert_runs_on_blocking_pool(|| {
        engine.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "ping".to_owned(),
            None,
        )
    })??;
    assert_eq!(node.content, "ping");

    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "grant_update_thread");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }
    let updated = assert_runs_on_blocking_pool(|| {
        engine.update_thread(
            thread.id.clone(),
            ThreadPatch {
                mode: Some(ThreadMode::Plan),
                ..ThreadPatch::default()
            },
        )
    })??;
    assert_eq!(updated.mode, ThreadMode::Plan);
    assert!(
        !lock_or_recover(&engine.thread_auto_approvals, "check_update_thread").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "update_thread mode change must revoke approvals"
    );

    assert_runs_on_blocking_pool(|| engine.delete_node(thread.id.clone(), node.id))??;
    assert_runs_on_blocking_pool(|| engine.delete_assistant(assistant.id))??;
    Ok(())
}

#[test]
fn engine_impl_provider_mutations_offload_to_blocking_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;

    let created = assert_runs_on_blocking_pool(|| {
        engine.create_provider(
            "OffWorkerProv".to_owned(),
            ProviderDialect::CustomOpenAi,
            "http://127.0.0.1:9/v1".to_owned(),
            TEST_CHAT_MODEL.to_owned(),
            "openai".to_owned(),
            String::new(),
            None,
        )
    })??;
    assert!(!created.has_api_key);

    let with_key = assert_runs_on_blocking_pool(|| {
        engine.set_provider_api_key(created.id.clone(), "sk-test-offworker-key".to_owned())
    })??;
    assert!(with_key.has_api_key);

    let updated = assert_runs_on_blocking_pool(|| {
        engine.update_provider(
            created.id.clone(),
            ProviderPatch {
                name: Some("RenamedProv".to_owned()),
                ..ProviderPatch::default()
            },
        )
    })??;
    assert_eq!(updated.name, "RenamedProv");
    assert!(updated.has_api_key);

    let cleared =
        assert_runs_on_blocking_pool(|| engine.clear_provider_api_key(created.id.clone()))??;
    assert!(!cleared.has_api_key);

    let listed = assert_runs_on_blocking_pool(|| engine.list_providers())??;
    assert!(
        listed
            .iter()
            .any(|p| p.id == created.id && p.name == "RenamedProv" && !p.has_api_key)
    );
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[tokio::test(flavor = "current_thread")]
async fn create_isolated_cron_worktree_registers_off_worker() -> TestResult {
    use crate::cron::{
        CRON_WORKTREE_DIR_PREFIX, create_isolated_cron_worktree, cron_worktrees_root,
        load_registered_cron_worktrees,
    };

    let data = tempfile::tempdir()?;
    let src = tempfile::tempdir()?;
    bistre_protocol::atomic_write_bytes(&src.path().join("file.txt"), b"hello")?;
    let storage = bistre_storage::StorageHandle::open(data.path().join("cron.sqlite"))?;

    let quiesce = storage.quiesce_read_pool();
    let cron_root = cron_worktrees_root(data.path());
    let create_fut =
        create_isolated_cron_worktree(&storage, data.path(), src.path(), "job-off", "thread-off");
    let release_fut = async move {
        // Wait until overlay copy has created the worktree dir, then yield so
        // `register_cron_worktree` hits the quiesced SQLite read pool before release.
        loop {
            let ready = std::fs::read_dir(&cron_root).is_ok_and(|entries| {
                entries.flatten().any(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.starts_with(CRON_WORKTREE_DIR_PREFIX))
                        && std::fs::symlink_metadata(e.path().join("file.txt")).is_ok()
                })
            });
            if ready {
                break;
            }
            tokio::task::yield_now().await;
        }
        tokio::task::yield_now().await;
        drop(quiesce);
    };

    let (wt_res, ()) = tokio::time::timeout(Duration::from_secs(5), async move {
        tokio::join!(create_fut, release_fut)
    })
    .await?;
    let wt = wt_res?;
    assert!(std::fs::symlink_metadata(wt.join("file.txt")).is_ok());

    let registered = load_registered_cron_worktrees(&storage)?;
    assert_eq!(registered.len(), 1);
    assert_eq!(
        registered.first().map(|e| e.job_id.as_str()),
        Some("job-off")
    );
    Ok(())
}

#[test]
fn engine_extras_voice_shutdown_offload_to_blocking_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let provider = assert_runs_on_blocking_pool(|| {
        engine.create_provider(
            "KeyRevealProv".to_owned(),
            ProviderDialect::CustomOpenAi,
            "http://127.0.0.1:9/v1".to_owned(),
            TEST_CHAT_MODEL.to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-reveal-1\nsk-reveal-2".to_owned()),
        )
    })??;

    let keys = assert_runs_on_blocking_pool(|| engine.get_provider_api_keys(provider.id.clone()))??;
    assert_eq!(
        keys,
        vec!["sk-reveal-1".to_owned(), "sk-reveal-2".to_owned()]
    );

    let thread = assert_runs_on_blocking_pool(|| {
        engine.create_thread(None, "SteerOffload".to_owned(), ThreadMode::Act, None, None)
    })??;
    let steered = assert_runs_on_blocking_pool(|| {
        engine.enqueue_steering(
            thread.id.clone(),
            "steer off-worker".to_owned(),
            bistre_protocol::SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
    })??;
    assert_eq!(steered.content, "steer off-worker");

    let tts_err = assert_runs_on_blocking_pool(|| {
        engine.synthesize_speech(
            "missing-provider".to_owned(),
            TEST_CHAT_MODEL.to_owned(),
            "hello".to_owned(),
            None,
        )
    })?;
    assert!(tts_err.is_err());

    let live_err = assert_runs_on_blocking_pool(|| {
        engine.start_live_voice_session(
            "missing-provider".to_owned(),
            TEST_CHAT_MODEL.to_owned(),
            "alloy".to_owned(),
            "sys".to_owned(),
        )
    })?;
    assert!(live_err.is_err());

    assert_runs_on_blocking_pool(|| engine.shutdown())??;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn power_resume_send_offload_when_read_pool_is_quiesced() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "PowerResume".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let user_node = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "resume me".to_owned(),
            None,
        )
        .await?;
    let run = engine
        .storage()
        .create_agent_run(bistre_storage::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node.id),
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::default(),
            worktree_path: None,
        })?;
    engine.storage().update_agent_run(
        run.id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::SleepPaused),
            ..crate::AgentRunUpdate::default()
        },
    )?;

    // Resuming while the read pool is quiesced proves notify_power_event_inner,
    // resume_auto_resumed_run_async, and its failure transition all run off-worker.
    let resumed = run_while_read_pool_quiesced(
        &engine,
        engine.notify_power_event(bistre_protocol::SystemPowerEvent::DidResume),
    )
    .await?;
    assert_eq!(resumed, 1);

    // Sending without a configured provider hits prepare_thread_turn off-worker and returns Err.
    let send_res = run_while_read_pool_quiesced(
        &engine,
        engine.send_with_attachments_and_context_inner(
            thread.id,
            None,
            "hello".to_owned(),
            Vec::new(),
            Vec::new(),
        ),
    )
    .await;
    assert!(send_res.is_err());

    engine.shutdown().await?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[tokio::test(flavor = "current_thread")]
async fn cron_start_scheduled_run_offloads_when_read_pool_is_quiesced() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let job = engine
        .upsert_cron_job(bistre_protocol::CronJobRecord {
            id: "job-offload-check".to_owned(),
            name: "Cron Offload".to_owned(),
            schedule_expr: "every:60".to_owned(),
            prompt: "ping".to_owned(),
            mode: ThreadMode::Act,
            assistant_id: String::new(),
            unattended_policy: bistre_protocol::UnattendedPolicy::default(),
            use_worktree: true,
            enabled: true,
            next_run_ms: 1,
            last_run_id: None,
            last_status: bistre_protocol::CronJobStatus::Started,
            workspace_id: String::new(),
        })
        .await?;

    // Missing workspace root forces prepare_cron_worktree (workspace_roots_for) and
    // start_scheduled_run's failure persist_cron_run_state_async to run while read pool is quiesced.
    let res = run_while_read_pool_quiesced(&engine, engine.start_scheduled_run(job)).await;
    assert!(res.is_err());

    let jobs = engine.list_cron_jobs().await?;
    let saved = jobs
        .iter()
        .find(|j| j.id == "job-offload-check")
        .ok_or("missing cron job")?;
    assert!(matches!(
        saved.last_status,
        bistre_protocol::CronJobStatus::Failed(Some(_))
    ));

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn newly_offloaded_agent_vault_rpcs_do_not_block_current_thread() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "OffloadRPCs".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let health = run_while_read_pool_quiesced(&engine, engine.health()).await?;
    assert!(health.wal_mode_active);

    let cursor = run_while_read_pool_quiesced(&engine, engine.latest_event_cursor()).await?;
    assert_eq!(cursor.cursor, 0);

    engine
        .set_kv_meta("offload.test.key".to_owned(), "ok".to_owned())
        .await?;
    let kv =
        run_while_read_pool_quiesced(&engine, engine.get_kv_meta("offload.test.key".to_owned()))
            .await?;
    assert_eq!(kv.as_deref(), Some("ok"));

    let rev =
        run_while_read_pool_quiesced(&engine, engine.thread_history_rev(thread.id.clone())).await?;
    assert_eq!(rev, 0);

    let steering =
        run_while_read_pool_quiesced(&engine, engine.list_pending_steering(thread.id.clone()))
            .await?;
    assert_eq!(steering.len(), 0);

    let runs = run_while_read_pool_quiesced(
        &engine,
        engine.list_agent_runs(Some(thread.id.clone()), false, 10),
    )
    .await?;
    assert_eq!(runs.len(), 0);

    let tasks = run_while_read_pool_quiesced(
        &engine,
        engine.list_background_tasks(Some(thread.id.clone()), 10),
    )
    .await?;
    assert_eq!(tasks.len(), 0);

    let crons = run_while_read_pool_quiesced(&engine, engine.list_cron_jobs()).await?;
    assert_eq!(crons.len(), 0);

    let memories = run_while_read_pool_quiesced(&engine, engine.list_memory_entries(None)).await?;
    assert_eq!(memories.len(), 0);

    let cps = run_while_read_pool_quiesced(
        &engine,
        engine.list_checkpoints_metadata(thread.id.clone(), 10),
    )
    .await?;
    assert_eq!(cps.len(), 0);

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn spend_reservation_drop_releases_without_blocking_current_thread() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let storage = engine.storage();
    let reservation = crate::wallet::SpendReservation::reserve(
        &storage,
        None,
        "prov".to_owned(),
        TEST_CHAT_MODEL.to_owned(),
        bistre_protocol::MoneyMicros::from_micros(500),
        None,
        0,
    )?;
    assert_eq!(
        engine.storage().sum_wallet_spend_since_micros(0)?,
        bistre_protocol::MoneyMicros::from_micros(500)
    );
    drop(reservation);
    for _ in 0..200 {
        if engine.storage().sum_wallet_spend_since_micros(0)? == bistre_protocol::MoneyMicros::ZERO
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(
        engine.storage().sum_wallet_spend_since_micros(0)?,
        bistre_protocol::MoneyMicros::ZERO
    );
    engine.shutdown().await?;
    Ok(())
}
