//! Deterministic concurrency tests for the engine `RwLock` maintenance barrier
//! coordinating agent runs, storage GC, database restore, and two-phase sync pulls.

use std::path::Path;
use std::sync::{Arc, atomic::Ordering};

use bistre_crypto::VaultKey;
use bistre_protocol::{
    DiagnosticKey, NodeRole, ProviderDialect, ThreadMode, atomic_write_bytes_private,
    ensure_private_dir, lock_or_recover,
};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::Notify;

use crate::InProcessEngine;
use crate::sync::tests::{
    MockRemoteStore, seed_device_with_attachment_and_provider, setup_webdav_device,
    start_mock_http_storage,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn start_blocking_llm_server(
    hit: Arc<Notify>,
    release: Arc<Notify>,
) -> Result<(String, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = tokio::spawn(async move {
        let Ok((mut stream, _)) = listener.accept().await else {
            return;
        };
        let mut buf = [0_u8; 4096];
        let Ok(_) = stream.read(&mut buf).await else {
            return;
        };
        hit.notify_one();
        release.notified().await;
        let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{sse}",
            sse.len()
        );
        let Ok(()) = stream.write_all(resp.as_bytes()).await else {
            return;
        };
    });
    Ok((format!("http://127.0.0.1:{}/v1", addr.port()), handle))
}

fn configure_local_provider(
    engine: &InProcessEngine,
    base_url: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let prov = engine.storage.create_provider(
        "Local Test Provider",
        ProviderDialect::CustomOpenAi,
        base_url,
        "test-chat-model",
        "",
        "",
    )?;
    engine
        .vault
        .put(&InProcessEngine::vault_key(&prov.id), b"sk-local-keep")?;
    let mut settings = engine.storage.load_settings()?;
    settings.active_provider_id = prov.id.clone();
    settings.active_model_id = "test-chat-model".to_owned();
    engine.storage.save_settings(settings)?;
    Ok(prov.id)
}

fn staging_leftovers(dir: &Path) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let mut leftovers = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let name = entry?.file_name().to_string_lossy().into_owned();
        if name.starts_with("sync-pull.sqlite3")
            || name.starts_with("sync-att-stage")
            || name.contains(".restore-stage-")
        {
            leftovers.push(name);
        }
    }
    Ok(leftovers)
}

#[tokio::test]
async fn pull_rejects_commit_during_active_run() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (dav_url, dav_server) = start_mock_http_storage(Arc::clone(&store)).await?;
    let (dir_a, dir_b) = (tempfile::tempdir()?, tempfile::tempdir()?);
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    seed_device_with_attachment_and_provider(dir_a.path(), &engine_a)?;
    setup_webdav_device(&engine_a, &dav_url).await?;
    let pass = Some("barrier-pass".to_owned());
    assert_eq!(
        engine_a
            .push_sync_snapshot(pass.clone(), false)
            .await?
            .status,
        "pushed"
    );

    let (llm_hit, llm_release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let (llm_url, llm_server) =
        start_blocking_llm_server(Arc::clone(&llm_hit), Arc::clone(&llm_release)).await?;
    let engine_b =
        InProcessEngine::open_for_test(dir_b.path(), crate::http_clients::provider_client()?)?;
    setup_webdav_device(&engine_b, &dav_url).await?;
    let local_prov_id = configure_local_provider(&engine_b, &llm_url)?;
    let local_thread =
        engine_b
            .storage
            .create_thread(None, "Local Active Chat", ThreadMode::Act, None, None)?;
    ensure_private_dir(&dir_b.path().join("attachments"))?;
    atomic_write_bytes_private(
        &dir_b.path().join("attachments/note.txt"),
        b"local-attachment-unchanged",
    )?;

    let (dl_entered, dl_release) = store.arm_manifest_pause();
    let pull_task = tokio::spawn({
        let eng = Arc::clone(&engine_b);
        let p = pass.clone();
        async move { eng.pull_sync_snapshot(p).await }
    });
    dl_entered.wait().await;

    // A chat run must start normally while the remote snapshot is still downloading.
    let llm_reached = llm_hit.notified();
    tokio::pin!(llm_reached);
    llm_reached.as_mut().enable();
    engine_b
        .send_and_stream_reply(
            local_thread.id.clone(),
            None,
            "Hello during download".to_owned(),
        )
        .await?;
    tokio::time::timeout(std::time::Duration::from_secs(3), llm_reached).await?;

    // Release the download; Phase 2 commit must fail fast without mutating any live store.
    dl_release.wait().await;
    let err = pull_task
        .await?
        .err()
        .ok_or("pull must fail fast while run holds read permit")?;
    assert_eq!(err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(err.detail_code.as_deref(), Some("sync_pull_active_runs"));

    let titles: Vec<_> = engine_b
        .storage
        .list_threads(None)?
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, vec!["Local Active Chat"]);
    assert_eq!(
        std::fs::read(dir_b.path().join("attachments/note.txt"))?,
        b"local-attachment-unchanged"
    );
    assert_eq!(
        engine_b
            .vault
            .get(&InProcessEngine::vault_key(&local_prov_id))?
            .as_deref()
            .map(Vec::as_slice),
        Some(b"sk-local-keep".as_slice())
    );
    assert_eq!(staging_leftovers(dir_b.path())?, Vec::<String>::new());

    llm_release.notify_one();
    engine_b.shutdown().await?;
    llm_server.abort();
    dav_server.abort();
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn concurrent_pulls_serialize_phase_two_commits() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (dav_url, dav_server) = start_mock_http_storage(Arc::clone(&store)).await?;
    let (dir_a, dir_b) = (tempfile::tempdir()?, tempfile::tempdir()?);
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    seed_device_with_attachment_and_provider(dir_a.path(), &engine_a)?;
    setup_webdav_device(&engine_a, &dav_url).await?;
    let pass = || Some("concurrent-pull-pass".to_owned());
    assert_eq!(
        engine_a.push_sync_snapshot(pass(), false).await?.status,
        "pushed"
    );

    let engine_b = InProcessEngine::open(dir_b.path(), Some(VaultKey::generate()?))?;
    setup_webdav_device(&engine_b, &dav_url).await?;
    store.arm_manifest_barrier(2);
    let (res_one, res_two) = tokio::join!(
        engine_b.pull_sync_snapshot(pass()),
        engine_b.pull_sync_snapshot(pass()),
    );
    let mut successes = 0_u32;
    for res in [res_one, res_two] {
        match res {
            Ok(pulled) => {
                assert_eq!(pulled.manifest.revision, 1);
                successes += 1;
            }
            Err(err) => {
                assert_eq!(err.key, DiagnosticKey::RuntimeAlreadyRunning);
                assert_eq!(err.detail_code.as_deref(), Some("sync_pull_active_runs"));
            }
        }
    }
    assert!(successes >= 1);
    assert_eq!(
        std::fs::read(dir_b.path().join("attachments/note.txt"))?,
        b"Confidential attachment bytes"
    );
    assert_eq!(staging_leftovers(dir_b.path())?, Vec::<String>::new());

    // Deterministically verify pull-vs-swap contention cleans up staged files on busy error.
    let swap_guard = engine_b
        .maintenance_barrier
        .try_write()
        .map_err(|_| "expected free barrier")?;
    let busy = engine_b
        .pull_sync_snapshot(pass())
        .await
        .err()
        .ok_or("pull must fail fast while write barrier is held")?;
    assert_eq!(busy.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(busy.detail_code.as_deref(), Some("sync_pull_active_runs"));
    drop(swap_guard);
    assert_eq!(staging_leftovers(dir_b.path())?, Vec::<String>::new());

    engine_b.shutdown().await?;
    dav_server.abort();
    Ok(())
}

#[tokio::test]
async fn exclusive_barrier_blocks_run_restore_gc() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    configure_local_provider(&engine, "http://127.0.0.1:1/v1")?;
    let thread =
        engine
            .storage
            .create_thread(None, "Blocked Thread", ThreadMode::Act, None, None)?;
    let user_node = engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Blocked prompt".to_owned(),
        None,
    )?;
    let backup_path = dir.path().join("backup.sqlite3");
    engine.storage.backup_database(&backup_path)?;

    let swap_guard = engine
        .maintenance_barrier
        .try_write()
        .map_err(|_| "expected free maintenance barrier")?;

    let turn_for_stream = engine.prepare_thread_turn(&thread.id, (None, None))?;
    let stream_err = engine
        .spawn_prepared_stream(
            turn_for_stream,
            user_node.id.clone(),
            crate::agent::RunApprovalPolicy::INTERACTIVE,
            None,
        )
        .err()
        .ok_or("spawn_prepared_stream must reject while swap barrier is held")?;
    assert_eq!(stream_err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(
        engine
            .storage
            .list_agent_runs(Some(&thread.id), false, 10)?
            .len(),
        0
    );

    let durable_run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node.id.clone()),
            mode: ThreadMode::Act,
            max_steps: crate::engine_runs::UNLIMITED_RUN_STEPS,
            unattended_policy: crate::agent::RunApprovalPolicy::INTERACTIVE.policy,
            worktree_path: None,
        })?;
    let turn_for_worker = engine.prepare_thread_turn(&thread.id, (None, None))?;
    let worker_err = engine
        .spawn_durable_run_worker(turn_for_worker, durable_run, user_node.id, None)
        .err()
        .ok_or("spawn_durable_run_worker must reject while swap barrier is held")?;
    assert_eq!(worker_err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(engine.active_runs.load(Ordering::SeqCst), 0);
    assert!(lock_or_recover(&engine.cancellations, "cancellations").is_empty());
    assert!(lock_or_recover(&engine.wakers, "wakers").is_empty());

    let restore_err = engine
        .restore_database(backup_path.to_string_lossy().into_owned())
        .await
        .err()
        .ok_or("restore_database must reject while swap barrier is held")?;
    assert_eq!(restore_err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(
        restore_err.detail_code.as_deref(),
        Some("restore_active_runs")
    );

    let gc_err = engine
        .clean_unused_storage_files()
        .await
        .err()
        .ok_or("clean_unused_storage_files must reject while swap barrier is held")?;
    assert_eq!(gc_err.key, DiagnosticKey::RuntimeAlreadyRunning);

    drop(swap_guard);
    assert_eq!(engine.clean_unused_storage_files().await?, 0);
    engine.shutdown().await?;
    Ok(())
}
