//! `current_thread` proof tests verifying that `engine_impl.rs` RPCs and
//! `create_isolated_cron_worktree` execute SQLite/Vault I/O on Tokio's blocking pool
//! rather than starving or deadlocking the async worker.

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bistre_protocol::{
    NodeRole, ProviderDialect, ProviderPatch, ThreadMode, ThreadPatch, ToolRiskTier,
    lock_or_recover,
};
use serde_json::json;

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

async fn run_with_yield_proof<T, Fut>(fut: Fut) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = bistre_protocol::BistreResult<T>>,
{
    let done = Arc::new(AtomicBool::new(false));
    let ticks = Arc::new(AtomicUsize::new(0));
    let (done_bg, ticks_bg) = (Arc::clone(&done), Arc::clone(&ticks));
    let ticker = tokio::spawn(async move {
        while !done_bg.load(Ordering::Relaxed) {
            ticks_bg.fetch_add(1, Ordering::Relaxed);
            tokio::task::yield_now().await;
        }
    });
    let res = fut.await;
    done.store(true, Ordering::Relaxed);
    ticker.await?;
    assert!(
        ticks.load(Ordering::Relaxed) >= 1,
        "RPC completed inline on current_thread worker instead of offloading to blocking pool"
    );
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

    let draft = run_while_read_pool_quiesced(&engine, engine.load_draft(thread.id.clone())).await?;
    assert_eq!(draft.map(|d| d.text), Some("saved draft".to_owned()));

    let total = run_while_read_pool_quiesced(&engine, engine.wallet_spend_micros()).await?;
    let daily = run_while_read_pool_quiesced(&engine, engine.wallet_daily_spend_micros()).await?;
    let t_spend =
        run_while_read_pool_quiesced(&engine, engine.thread_spend_micros(thread.id.clone()))
            .await?;
    assert_eq!((total.0, daily.0, t_spend.0), (0, 0, 0));

    let woke = run_while_read_pool_quiesced(&engine, engine.retry_run_now(thread.id)).await?;
    assert!(!woke);

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn engine_impl_write_rpcs_and_side_effects_run_off_worker() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let args = json!({"path": "README.md"});

    let mut settings = engine.load_settings().await?;
    settings.keep_awake_while_running = !settings.keep_awake_while_running;
    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "grant_save_settings");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }
    let saved = run_with_yield_proof(engine.save_settings(settings.clone())).await?;
    assert_eq!(
        saved.keep_awake_while_running,
        settings.keep_awake_while_running
    );
    assert!(
        !lock_or_recover(&engine.thread_auto_approvals, "check_save_settings").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "save_settings must revoke approvals"
    );

    let assistant = run_with_yield_proof(engine.create_assistant(
        "Reviewer".to_owned(),
        "Code review".to_owned(),
        "Be concise".to_owned(),
        ThreadMode::Act,
        "RV".to_owned(),
    ))
    .await?;
    assert_eq!(assistant.name, "Reviewer");

    let thread = run_with_yield_proof(engine.create_thread(
        None,
        "OffWorkerWrite".to_owned(),
        ThreadMode::Act,
        None,
        Some(assistant.id.clone()),
    ))
    .await?;
    let draft =
        run_with_yield_proof(engine.save_draft(thread.id.clone(), "hello".to_owned())).await?;
    assert_eq!(draft.text, "hello");

    let node = run_with_yield_proof(engine.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "ping".to_owned(),
        None,
    ))
    .await?;
    assert_eq!(node.content, "ping");

    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "grant_update_thread");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }
    let updated = run_with_yield_proof(engine.update_thread(
        thread.id.clone(),
        ThreadPatch {
            mode: Some(ThreadMode::Plan),
            ..ThreadPatch::default()
        },
    ))
    .await?;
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

    run_with_yield_proof(engine.delete_node(thread.id.clone(), node.id)).await?;
    run_with_yield_proof(engine.delete_assistant(assistant.id)).await?;
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn engine_impl_provider_mutations_offload_to_blocking_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;

    let created = run_with_yield_proof(engine.create_provider(
        "OffWorkerProv".to_owned(),
        ProviderDialect::CustomOpenAi,
        "http://127.0.0.1:9/v1".to_owned(),
        TEST_CHAT_MODEL.to_owned(),
        "openai".to_owned(),
        String::new(),
        None,
    ))
    .await?;
    assert!(!created.has_api_key);

    let with_key = run_with_yield_proof(
        engine.set_provider_api_key(created.id.clone(), "sk-test-offworker-key".to_owned()),
    )
    .await?;
    assert!(with_key.has_api_key);

    let updated = run_with_yield_proof(engine.update_provider(
        created.id.clone(),
        ProviderPatch {
            name: Some("RenamedProv".to_owned()),
            ..ProviderPatch::default()
        },
    ))
    .await?;
    assert_eq!(updated.name, "RenamedProv");
    assert!(updated.has_api_key);

    let cleared = run_with_yield_proof(engine.clear_provider_api_key(created.id.clone())).await?;
    assert!(!cleared.has_api_key);

    let listed = run_while_read_pool_quiesced(&engine, engine.list_providers()).await?;
    assert!(
        listed
            .iter()
            .any(|p| p.id == created.id && p.name == "RenamedProv" && !p.has_api_key)
    );

    engine.shutdown().await?;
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
