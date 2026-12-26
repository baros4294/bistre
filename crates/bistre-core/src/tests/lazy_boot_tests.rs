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

    let snap = engine.boot_snapshot(80).await?;
    assert_eq!(snap.threads.len(), BOOT_THREADS_PAGE_SIZE);
    assert_eq!(snap.health.thread_count, u64::try_from(total)?);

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
