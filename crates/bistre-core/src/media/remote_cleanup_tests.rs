use std::sync::Arc;
use std::time::Duration;

use bistre_crypto::{LocalSecretVault, VaultKey};
use bistre_protocol::ProviderDialect;
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

use super::*;
use crate::off_worker::test_util::{
    BlockingPoolGate, assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
};
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn current_thread_drain_pending_remote_deletions_offloads_io() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("drain.sqlite"))?;
        let vault = Arc::new(LocalSecretVault::open(
            dir.path().join("vault.bin"),
            Some(VaultKey::generate()?),
        )?);
        let now_ms = 1_700_000_000_000_i64;

        // Pure-SQLite drain (missing provider row, zero HTTP): must offload onto blocking pool.
        storage.enqueue_pending_remote_deletion(
            "missing-provider".to_owned(),
            "f0".to_owned(),
            now_ms,
        )?;
        let removed_orphan = assert_future_runs_on_blocking_pool(drain_pending_remote_deletions(
            &storage,
            &vault,
            None,
            now_ms + 10,
        ))
        .await??;
        assert_eq!(removed_orphan, 1);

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

        let drained = assert_future_runs_on_blocking_pool(drain_pending_remote_deletions(
            &storage,
            &vault,
            Some(bistre_platform::http_clients::provider_client()?),
            now_ms + 20,
        ))
        .await??;

        let reqs = server.finish().await;
        assert_eq!(drained, 1);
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
    })
}

#[test]
fn spawn_bounded_delete_retry_enqueues_once_offloads_db_writes() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("retry.sqlite"))?;
        let server = MockServer::start(vec![Scripted::status(500)]).await?;
        let client = bistre_platform::http_clients::provider_client()?;

        let gate = BlockingPoolGate::acquire()?;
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
        tokio::task::yield_now().await;
        tokio::task::yield_now().await;
        assert!(
            storage
                .list_due_pending_remote_deletions(i64::MAX, MAX_DELETE_ATTEMPTS, 10)?
                .is_empty(),
            "spawn_bounded_delete_retry must offload enqueue write onto the blocking pool"
        );
        gate.release().await?;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        let mut observed = Vec::new();
        while tokio::time::Instant::now() < deadline {
            let rows =
                storage.list_due_pending_remote_deletions(i64::MAX, MAX_DELETE_ATTEMPTS, 10)?;
            if rows.iter().any(|r| r.attempts >= 1) {
                observed = rows;
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        assert_eq!(observed.len(), 1);
        let row = observed.first().ok_or("missing queued retry row")?;
        assert_eq!(row.provider_id, "prov-retry");
        assert_eq!(row.file_id, "file-retry-1");
        assert_eq!(row.attempts, 1);
        Ok(())
    })
}

#[test]
fn spawn_bounded_delete_retry_persists_once_outside_tokio_runtime() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("sync_retry.sqlite"))?;
    let client = bistre_platform::http_clients::provider_client()?;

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
