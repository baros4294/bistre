use std::io::Write as _;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Barrier};
use std::time::{Duration, SystemTime};

use base64::Engine as _;
use bistre_protocol::{AttachmentInput, DiagnosticKey, ThreadMode, atomic_write_bytes};
use bistre_storage::StorageHandle;

use crate::InProcessEngine;
use crate::platform::storage_gc::{GC_MTIME_GRACE_WINDOW, clean_unused_storage_files_at};
use crate::storage_files::{clean_unused_storage_files, delete_storage_file, list_storage_files};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn open_test_engine(dir: &Path) -> Result<Arc<InProcessEngine>, Box<dyn std::error::Error>> {
    Ok(InProcessEngine::open(
        dir,
        Some(bistre_crypto::VaultKey::generate()?),
    )?)
}

const TINY_PNG: &[u8] =
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde";

fn path_exists(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok()
}

fn write_with_mtime(path: &Path, bytes: &[u8], modified: SystemTime) -> TestResult {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = std::fs::File::create(path)?;
    file.write_all(bytes)?;
    file.set_modified(modified)?;
    Ok(())
}

#[tokio::test]
async fn gc_rejects_when_active_runs_nonzero() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let orphan = dir.path().join("attachments/aged_orphan.bin");
    let stale = SystemTime::now() - Duration::from_secs(700);
    write_with_mtime(&orphan, b"aged-payload", stale)?;

    engine.active_runs.store(1, Ordering::SeqCst);
    let err = engine
        .clean_unused_storage_files()
        .await
        .err()
        .ok_or("expected busy error while active_runs > 0")?;
    assert_eq!(err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(err.detail_code.as_deref(), Some("storage_gc_active_runs"));
    assert!(path_exists(&orphan));

    engine.active_runs.store(0, Ordering::SeqCst);
    let freed = engine.clean_unused_storage_files().await?;
    assert_eq!(freed, 12);
    assert!(!path_exists(&orphan));
    Ok(())
}

#[tokio::test]
async fn gc_rejects_when_maintenance_lock_held() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let orphan = dir.path().join("attachments/locked_orphan.bin");
    let stale = SystemTime::now() - Duration::from_secs(700);
    write_with_mtime(&orphan, b"locked-bytes", stale)?;

    let guard = engine.maintenance_lock.lock().await;
    let err = engine
        .clean_unused_storage_files()
        .await
        .err()
        .ok_or("expected busy error while maintenance lock is held")?;
    assert_eq!(err.key, DiagnosticKey::RuntimeAlreadyRunning);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("storage_gc_maintenance_busy")
    );
    assert!(path_exists(&orphan));

    drop(guard);
    let freed = engine.clean_unused_storage_files().await?;
    assert_eq!(freed, 12);
    assert!(!path_exists(&orphan));
    Ok(())
}

#[test]
fn gc_grace_window_boundary_behavior() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let now = SystemTime::now();
    let recent = now - GC_MTIME_GRACE_WINDOW.saturating_sub(Duration::from_secs(1));
    let exact = now - GC_MTIME_GRACE_WINDOW;
    let stale = now - (GC_MTIME_GRACE_WINDOW + Duration::from_mins(1));
    let future = now + Duration::from_mins(1);

    let keep_paths = [
        ("attachments/recent.bin", recent),
        ("attachments/future.bin", future),
        ("recent.tmp", recent),
        ("sub/.tmp-recent", recent),
        ("ota_staging/999.0.0/payload.bin.partial", recent),
        ("ota_staging/0.0.1/active.bin.partial", recent),
        ("ota_staging/999.0.0/payload.bin", stale),
    ];
    let remove_paths = [
        ("attachments/exact.bin", exact),
        ("attachments/stale.bin", stale),
        ("stale.tmp", stale),
        ("sub/.tmp-stale", stale),
        ("ota_staging/999.0.0/old.bin.partial", stale),
        ("ota_staging/0.0.1/payload.bin", recent),
    ];

    for (rel, mtime) in keep_paths.iter().chain(remove_paths.iter()) {
        write_with_mtime(&dir.path().join(rel), b"1234", *mtime)?;
    }

    let freed = clean_unused_storage_files_at(dir.path(), &storage, now, GC_MTIME_GRACE_WINDOW)?;
    assert_eq!(freed, (remove_paths.len() as u64) * 4);
    for (rel, _) in keep_paths {
        assert!(path_exists(&dir.path().join(rel)), "{rel} must survive");
    }
    for (rel, _) in remove_paths {
        assert!(!path_exists(&dir.path().join(rel)), "{rel} must be removed");
    }
    Ok(())
}

#[test]
fn leading_dot_db_vault_siblings_protected() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let ancient = SystemTime::now() - Duration::from_hours(1);
    let protected = [
        ".bistre.sqlite.1234.0.tmp",
        ".bistre.db.1234.1.tmp",
        ".vault.bin.1234.2.tmp",
        ".bistre_vault.dat.1234.3.tmp",
        "keys/.vault.key.1234.4.tmp",
    ];
    for rel in protected {
        write_with_mtime(&dir.path().join(rel), b"critical-tmp", ancient)?;
    }

    let listed = list_storage_files(dir.path());
    for rel in protected {
        let entry = listed
            .iter()
            .find(|f| f.rel_path == rel)
            .ok_or("missing protected sibling entry")?;
        assert!(!entry.deletable, "{rel} must be non-deletable");
        assert_eq!(
            entry.category,
            bistre_protocol::StorageFileCategory::Database
        );
        assert!(delete_storage_file(dir.path(), rel).is_err());
    }

    let freed =
        clean_unused_storage_files_at(dir.path(), &storage, SystemTime::now(), Duration::ZERO)?;
    assert_eq!(freed, 0);
    for rel in protected {
        assert!(path_exists(&dir.path().join(rel)), "{rel} must survive GC");
    }
    Ok(())
}

#[test]
fn concurrent_attachment_writers_survive_gc() -> TestResult {
    let dir = tempfile::tempdir()?;
    let ws = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let src_txt = ws.path().join("note.txt");
    let src_png = ws.path().join("shot.png");
    atomic_write_bytes(&src_txt, b"user-attachment")?;
    atomic_write_bytes(&src_png, TINY_PNG)?;

    let barrier = Arc::new(Barrier::new(2));
    let gc_dir = dir.path().to_path_buf();
    let gc_storage = Arc::clone(&storage);
    let gc_barrier = Arc::clone(&barrier);
    let gc_thread = std::thread::spawn(move || -> usize {
        gc_barrier.wait();
        let mut ran = 0_usize;
        for _ in 0..8 {
            if clean_unused_storage_files(&gc_dir, &gc_storage).is_ok() {
                ran += 1;
            }
        }
        ran
    });

    barrier.wait();
    let ingested = crate::attachments::ingest_attachment(
        dir.path(),
        &AttachmentInput {
            local_path: src_txt.display().to_string(),
            name: "note.txt".to_owned(),
            mime_type: "text/plain".to_owned(),
        },
    )?;
    let read_out =
        crate::tool_read_with_media(ws.path(), "shot.png", None, None, Some(dir.path()))?;
    let mcp_payload = serde_json::value::RawValue::from_string(
        serde_json::json!({
            "content": [{
                "type": "image",
                "mimeType": "image/png",
                "data": base64::engine::general_purpose::STANDARD.encode(TINY_PNG),
            }]
        })
        .to_string(),
    )?;
    let mcp_out = crate::mcp::sanitize::parse_mcp_call_result_raw(&mcp_payload, Some(dir.path()))?;
    let generated = crate::media_gen::store_generated(
        dir.path(),
        vec![crate::media_wire::GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: TINY_PNG.to_vec(),
        }],
    )?;

    let gc_runs = gc_thread.join().map_err(|_| "gc thread panicked")?;
    assert_eq!(gc_runs, 8);
    assert!(path_exists(&dir.path().join(&ingested.blob_rel_path)));
    let read_att = read_out
        .media_attachments
        .first()
        .ok_or("missing read attachment")?;
    assert!(path_exists(&dir.path().join(&read_att.blob_rel_path)));
    let mcp_att = mcp_out
        .media_attachments
        .first()
        .ok_or("missing mcp attachment")?;
    assert!(path_exists(&dir.path().join(&mcp_att.blob_rel_path)));
    let gen_att = generated.first().ok_or("missing generated attachment")?;
    assert!(path_exists(&dir.path().join(&gen_att.blob_rel_path)));
    Ok(())
}

#[test]
fn concurrent_maintenance_ops_survive_gc() -> TestResult {
    let dir = tempfile::tempdir()?;
    let backup_dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "Sync", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id,
        None,
        bistre_protocol::NodeRole::User,
        "hello".to_owned(),
        None,
    )?;

    let barrier = Arc::new(Barrier::new(2));
    let gc_dir = dir.path().to_path_buf();
    let gc_storage = Arc::clone(&storage);
    let gc_barrier = Arc::clone(&barrier);
    let gc_thread = std::thread::spawn(move || -> usize {
        gc_barrier.wait();
        let mut ran = 0_usize;
        for _ in 0..10 {
            if clean_unused_storage_files(&gc_dir, &gc_storage).is_ok() {
                ran += 1;
            }
        }
        ran
    });

    barrier.wait();
    for i in 0..5_u32 {
        let dest = dir.path().join(format!("atomic_{i}.json"));
        atomic_write_bytes(&dest, br#"{"ok":true}"#)?;
        assert!(path_exists(&dest));
    }
    let backup_path = backup_dir.path().join("snap.sqlite3");
    storage.backup_database(&backup_path)?;
    assert!(path_exists(&backup_path));

    let restore_res = storage.restore_database(&backup_path)?;
    assert_eq!(restore_res.thread_count, 1);

    let gc_runs = gc_thread.join().map_err(|_| "gc thread panicked")?;
    assert_eq!(gc_runs, 10);
    Ok(())
}

#[tokio::test]
async fn backup_gc_serialize_on_engine() -> TestResult {
    let dir = tempfile::tempdir()?;
    let backup_dir = tempfile::tempdir()?;
    let engine: Arc<InProcessEngine> = open_test_engine(dir.path())?;
    let backup_path = backup_dir.path().join("engine_backup.sqlite3");
    engine
        .backup_database(backup_path.display().to_string())
        .await?;
    assert!(path_exists(&backup_path));
    let restored = engine
        .restore_database(backup_path.display().to_string())
        .await?;
    assert_eq!(restored.thread_count, 0);
    let freed = engine.clean_unused_storage_files().await?;
    assert_eq!(freed, 0);
    Ok(())
}

#[tokio::test]
async fn live_restore_database_reconciles_runs_intents_tasks_crons() -> TestResult {
    use bistre_protocol::{
        BackgroundTaskRecord, BackgroundTaskStatus, CronJobRecord, ThreadMode, UnattendedPolicy,
    };
    use bistre_storage::{CreateAgentRunParams, ToolExecutionIntent, ToolIntentState};

    let dir = tempfile::tempdir()?;
    let backup_dir = tempfile::tempdir()?;
    let engine: Arc<InProcessEngine> = open_test_engine(dir.path())?;
    let thread =
        engine
            .storage
            .create_thread(None, "restore-reconcile", ThreadMode::Act, None, None)?;
    let run = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let now_ms = crate::turn_context::utc_now_unix_ms();
    engine
        .storage
        .upsert_tool_execution_intent(ToolExecutionIntent {
            run_id: run.id.clone(),
            tool_call_id: "call-restore-1".to_owned(),
            idempotency_key: format!("{}:tool:call-restore-1", run.id),
            replay_safe: false,
            state: ToolIntentState::Executing,
            updated_at_ms: now_ms,
        })?;
    assert!(
        engine
            .storage
            .upsert_background_task(BackgroundTaskRecord {
                id: "bg-restore-1".to_owned(),
                thread_id: thread.id.clone(),
                run_id: Some(run.id.clone()),
                label: "long build".to_owned(),
                command: "cargo build".to_owned(),
                status: BackgroundTaskStatus::Running,
                is_daemon: false,
                exit_code: None,
                output_tail: String::new(),
                output_overflow_path: None,
                started_at_ms: now_ms,
                finished_at_ms: None,
            })?
    );
    let cron = engine.storage.upsert_cron_job(CronJobRecord {
        id: "cron-restore-1".to_owned(),
        name: "nightly".to_owned(),
        workspace_id: String::new(),
        assistant_id: String::new(),
        schedule_expr: "0 * * * *".to_owned(),
        prompt: "check".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: now_ms + 60_000,
        last_run_id: Some(run.id.clone()),
        last_status: bistre_protocol::CronJobStatus::Started,
    })?;

    let backup_path = backup_dir.path().join("active_state.sqlite3");
    engine
        .backup_database(backup_path.display().to_string())
        .await?;
    let _restored = engine
        .restore_database(backup_path.display().to_string())
        .await?;

    let active_runs = engine.storage.list_agent_runs(None, true, 10)?;
    assert_eq!(
        active_runs.len(),
        1,
        "restored run with non-idempotent executing intent must halt for resolution"
    );
    assert_eq!(
        active_runs.first().map(|r| (&r.id, r.status)),
        Some((&run.id, bistre_protocol::RunStatus::IndeterminateHalt))
    );

    let intents = engine.storage.list_tool_execution_intents(&run.id)?;
    assert_eq!(
        intents.first().map(|i| i.state),
        Some(ToolIntentState::Indeterminate)
    );

    let bg = engine
        .storage
        .get_background_task("bg-restore-1")?
        .ok_or("missing restored background task")?;
    assert_eq!(bg.status, BackgroundTaskStatus::Interrupted);

    let crons = engine.storage.list_cron_jobs()?;
    let restored_cron = crons
        .iter()
        .find(|c| c.id == cron.id)
        .ok_or("missing restored cron job")?;
    assert_eq!(
        restored_cron.last_status,
        bistre_protocol::CronJobStatus::Interrupted(None)
    );
    Ok(())
}
