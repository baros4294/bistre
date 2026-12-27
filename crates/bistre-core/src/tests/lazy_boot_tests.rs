use crate::{InProcessEngine, VaultKey};
use bistre_protocol::ThreadMode;
use bistre_storage::BOOT_THREADS_PAGE_SIZE;

#[tokio::test]
async fn open_and_boot_snapshot_keep_non_boot_subsystems_uninitialized()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;

    assert!(engine.pricing.get().is_none());
    assert!(engine.live_voice.get().is_none());
    assert!(engine.web.get().is_none());
    assert!(engine.mcp_http.get().is_none());
    assert!(engine.host_actions.get().is_none());

    let snap = engine.boot_snapshot(80).await?;
    assert_eq!(snap.health.thread_count, 0);
    assert!(engine.pricing.get().is_none());
    assert!(engine.live_voice.get().is_none());
    assert!(engine.web.get().is_none());
    assert!(engine.mcp_http.get().is_none());
    assert!(engine.host_actions.get().is_none());

    // First-use access initializes only the requested subsystem.
    let _pricing_snap = engine.pricing().snapshot();
    assert!(engine.pricing.get().is_some());
    assert!(engine.web.get().is_none());
    assert!(engine.live_voice.get().is_none());
    assert!(engine.host_actions.get().is_none());

    let _host = engine.host_actions();
    assert!(engine.host_actions.get().is_some());

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn boot_snapshot_hydrates_single_boot_page_and_list_threads_page_paginates()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    let total = 45_usize;
    for idx in 0..total {
        engine
            .create_thread(None, format!("Thread {idx}"), ThreadMode::Act, None, None)
            .await?;
    }

    let snap = engine.boot_snapshot(24).await?;
    assert_eq!(snap.threads.len(), BOOT_THREADS_PAGE_SIZE);
    assert_eq!(
        snap.health.thread_count,
        u64::try_from(BOOT_THREADS_PAGE_SIZE + 1)?
    );
    let stats = engine.storage_stats().await?;
    assert_eq!(stats.thread_count, u64::try_from(total)?);

    let page2 = engine
        .list_threads_page(None, 20, BOOT_THREADS_PAGE_SIZE)
        .await?;
    assert_eq!(page2.len(), 20);

    let page3 = engine
        .list_threads_page(None, 20, BOOT_THREADS_PAGE_SIZE + 20)
        .await?;
    assert_eq!(page3.len(), total - BOOT_THREADS_PAGE_SIZE - 20);

    let mut seen = std::collections::HashSet::new();
    for thread in snap.threads.iter().chain(page2.iter()).chain(page3.iter()) {
        assert!(seen.insert(thread.id.clone()));
    }
    assert_eq!(seen.len(), total);

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn open_defers_boot_housekeeping_and_completes_before_first_run()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    {
        let storage = bistre_storage::StorageHandle::open(&db_path)?;
        let _res = storage.reserve_wallet_spend_with_chat_cap(
            None,
            "openai".to_owned(),
            "test-chat-model".to_owned(),
            bistre_protocol::MoneyMicros::from_micros(5_000),
            None,
            0,
            None,
            bistre_protocol::SpendPurpose::Chat,
        )?;
        crate::media_jobs::keep(
            &storage,
            crate::media_jobs::VideoJob {
                run_id: "run-stale-video".to_owned(),
                thread_id: "t-video".to_owned(),
                parent_id: "node-video".to_owned(),
                provider_id: "openai".to_owned(),
                model: "test-video-model".to_owned(),
                api: crate::media_wire::VideoApi::Videos,
                job: "job-1".to_owned(),
                booked_micros: 12_000,
                started_ms: crate::turn_context::utc_now_unix_ms(),
                booked: false,
            },
        )?;
        storage.shutdown()?;
    }

    // Open on a plain OS thread (no Tokio runtime) so deferred housekeeping cannot race ahead.
    let dir_path = dir.path().to_path_buf();
    let engine = std::thread::spawn(move || InProcessEngine::open(&dir_path, None))
        .join()
        .map_err(|_| "open thread panicked")??;

    // Wallet reservations are released synchronously on open (zero writer wake on clean boot),
    // while video-job cut-off and remaining housekeeping stay deferred off the boot path.
    assert_eq!(engine.storage().release_all_wallet_reservations()?, 0);
    assert!(!engine.boot_housekeeping.is_done());
    assert!(
        crate::media_jobs::resumable(
            &engine.storage(),
            "node-video",
            "openai",
            "test-video-model",
            crate::turn_context::utc_now_unix_ms(),
        )?
        .is_none()
    );

    // The run/media readiness gate completes housekeeping before the first turn executes.
    engine.await_boot_housekeeping().await;
    assert!(engine.boot_housekeeping.is_done());
    assert!(
        crate::media_jobs::resumable(
            &engine.storage(),
            "node-video",
            "openai",
            "test-video-model",
            crate::turn_context::utc_now_unix_ms(),
        )?
        .is_some()
    );

    engine.shutdown().await?;
    Ok(())
}
