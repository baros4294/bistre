use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bistre_crypto::{LocalSecretVault, VaultKey};
use bistre_protocol::ProviderDialect;
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

use super::*;
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn spawn_yield_ticker(done: Arc<AtomicBool>) -> (Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
    let ticks = Arc::new(AtomicUsize::new(0));
    let t_ticks = Arc::clone(&ticks);
    let handle = tokio::spawn(async move {
        while !done.load(Ordering::Relaxed) {
            tokio::task::yield_now().await;
            t_ticks.fetch_add(1, Ordering::Relaxed);
        }
    });
    (ticks, handle)
}

#[tokio::test(flavor = "current_thread")]
async fn current_thread_drain_pending_remote_deletions_offloads_io_without_starving_worker()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("drain.sqlite"))?;
    let vault = Arc::new(LocalSecretVault::open(
        dir.path().join("vault.bin"),
        Some(VaultKey::generate()?),
    )?);
    let now_ms = 1_700_000_000_000_i64;

    // Pure-SQLite drain (missing provider row, zero HTTP): ticker can only advance if offloaded.
    storage.enqueue_pending_remote_deletion(
        "missing-provider".to_owned(),
        "f0".to_owned(),
        now_ms,
    )?;
    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
    let removed_orphan =
        drain_pending_remote_deletions(&storage, &vault, None, now_ms + 10).await?;
    done.store(true, Ordering::Relaxed);
    ticker.await?;
    assert_eq!(removed_orphan, 1);
    assert!(ticks.load(Ordering::Relaxed) >= 1);

    // Full drain exercising SQLite + LocalSecretVault::get + HTTP DELETE.
    let server = MockServer::start(vec![Scripted::status(200)]).await?;
    let provider = storage.create_provider(
        "Local OpenAI",
        ProviderDialect::OpenAi,
        &format!("{}/v1", server.base()),
        "test-chat-model",
        "",
        "",
    )?;
    vault.put(
        &crate::InProcessEngine::vault_key(&provider.id),
        b"test-key",
    )?;
    storage.enqueue_pending_remote_deletion(
        provider.id.clone(),
        "file-drain-1".to_owned(),
        now_ms,
    )?;

    let done2 = Arc::new(AtomicBool::new(false));
    let (ticks2, ticker2) = spawn_yield_ticker(Arc::clone(&done2));
    let drained = drain_pending_remote_deletions(
        &storage,
        &vault,
        Some(crate::http_clients::provider_client()?),
        now_ms + 20,
    )
    .await?;
    done2.store(true, Ordering::Relaxed);
    ticker2.await?;

    let reqs = server.finish().await;
    assert_eq!(drained, 1);
    assert!(ticks2.load(Ordering::Relaxed) >= 1);
    assert_eq!(reqs.len(), 1);
    assert_eq!(
        reqs.first().map(|r| r.path.as_str()),
        Some("/v1/files/file-drain-1")
    );
    assert_eq!(
        storage
            .list_due_pending_remote_deletions(
                now_ms + MAX_RETRY_BACKOFF_MS,
                MAX_DELETE_ATTEMPTS,
                10,
            )?
            .len(),
        0
    );
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn spawn_bounded_delete_retry_enqueues_once_and_offloads_db_writes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("retry.sqlite"))?;
    let server = MockServer::start(vec![Scripted::status(500)]).await?;
    let client = crate::http_clients::provider_client()?;

    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
    spawn_bounded_delete_retry(DetachedDeleteTask {
        client,
        storage: Some(Arc::clone(&storage)),
        provider_id: "prov-retry".to_owned(),
        dialect: ProviderDialect::OpenAi,
        base_url: format!("{}/v1", server.base()),
        api_key: Zeroizing::new("test-key".to_owned()),
        file_id: "file-retry-1".to_owned(),
        allow_insecure_http: true,
    });

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut observed = Vec::new();
    while tokio::time::Instant::now() < deadline {
        let rows = storage.list_due_pending_remote_deletions(i64::MAX, MAX_DELETE_ATTEMPTS, 10)?;
        if rows.iter().any(|r| r.attempts >= 1) {
            observed = rows;
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert_eq!(observed.len(), 1);
    let row = observed.first().ok_or("missing queued retry row")?;
    assert_eq!(row.provider_id, "prov-retry");
    assert_eq!(row.file_id, "file-retry-1");
    assert_eq!(row.attempts, 1);
    assert!(ticks.load(Ordering::Relaxed) >= 1);
    Ok(())
}

#[test]
fn spawn_bounded_delete_retry_persists_once_outside_tokio_runtime() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("sync_retry.sqlite"))?;
    let client = crate::http_clients::provider_client()?;

    spawn_bounded_delete_retry(DetachedDeleteTask {
        client,
        storage: Some(Arc::clone(&storage)),
        provider_id: "prov-sync".to_owned(),
        dialect: ProviderDialect::OpenAi,
        base_url: "http://127.0.0.1:1/v1".to_owned(),
        api_key: Zeroizing::new("test-key".to_owned()),
        file_id: "file-sync-1".to_owned(),
        allow_insecure_http: true,
    });

    let rows = storage.list_due_pending_remote_deletions(i64::MAX, MAX_DELETE_ATTEMPTS, 10)?;
    assert_eq!(rows.len(), 1);
    let row = rows.first().ok_or("missing sync fallback row")?;
    assert_eq!(row.provider_id, "prov-sync");
    assert_eq!(row.file_id, "file-sync-1");
    assert_eq!(row.attempts, 0);
    Ok(())
}
